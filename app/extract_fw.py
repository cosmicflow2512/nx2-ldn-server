#!/usr/bin/env python3
"""Transactional extraction of a Switch 2 firmware ZIP (container add-on).

1. Extract only *.cnmt / *.nca (flattened) into a hidden temporary folder.
   Reading every member completely makes zipfile verify its CRC-32.
2. Validate: no duplicate names, .cnmt count == .cnmt.nca count, content
   NCAs present, upstream catalog loads with SHA-256 verification and has a
   SystemUpdate meta.
3. Write a .complete marker (zip name/size/mtime + counts) and rename the
   temporary folder to the target atomically.
Any error removes the temporary folder and exits 1; the target is untouched.

Usage: extract_fw.py <zip> <target-dir>
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

MARKER = ".complete"


def zip_id(src: Path) -> dict:
    h = hashlib.sha256()
    with src.open("rb") as f:
        while buf := f.read(1 << 20):
            h.update(buf)
    return {"zip": src.name, "size": src.stat().st_size, "sha256": h.hexdigest()}


def is_complete(target: Path, src: Path | None) -> bool:
    m = target / MARKER
    if not m.is_file():
        return False
    if src is None:
        return True
    try:
        data = json.loads(m.read_text())
    except (OSError, ValueError):
        return False
    return all(data.get(k) == v for k, v in zip_id(src).items())


def swap_in(tmp: Path, target: Path) -> None:
    """Replace target with tmp; on failure the old target is restored."""
    old = target.parent / f".{target.name}.old-{os.getpid()}"
    had_old = target.exists()
    if had_old:
        log(f"alter Ordner {target.name} ist unvollstaendig oder veraltet -> wird ersetzt")
        os.rename(target, old)
    try:
        os.rename(tmp, target)
    except OSError:
        if had_old:
            os.rename(old, target)
        raise
    if had_old:
        shutil.rmtree(old, ignore_errors=True)


def log(msg: str) -> None:
    print(f"[extract] {msg}", flush=True)


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == "--is-complete":
        return 0 if is_complete(Path(sys.argv[2]), None) else 1
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    src, target = Path(sys.argv[1]), Path(sys.argv[2])
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() and is_complete(target, src):
        log(f"{target.name} ist vollstaendig und passt zu {src.name} -> nichts zu tun")
        return 0

    tmp = target.parent / f".{target.name}.tmp-{os.getpid()}"
    shutil.rmtree(tmp, ignore_errors=True)
    tmp.mkdir()
    try:
        names: set[str] = set()
        with zipfile.ZipFile(src) as zf:
            for info in zf.infolist():
                if info.is_dir():
                    continue
                name = os.path.basename(info.filename)
                if not (name.endswith(".nca") or name.endswith(".cnmt")):
                    continue
                if name in names:
                    raise ValueError(f"Dateiname doppelt im ZIP: {name}")
                names.add(name)
                with zf.open(info) as fi, open(tmp / name, "wb") as fo:
                    shutil.copyfileobj(fi, fo, 1 << 20)  # full read -> CRC-32 checked by zipfile
                if (tmp / name).stat().st_size != info.file_size:
                    raise ValueError(f"Groesse passt nicht: {name}")

        cnmt = sum(1 for n in names if n.endswith(".cnmt"))
        cnmt_nca = sum(1 for n in names if n.endswith(".cnmt.nca"))
        nca = sum(1 for n in names if n.endswith(".nca") and not n.endswith(".cnmt.nca"))
        log(f"entpackt: {cnmt} .cnmt, {cnmt_nca} .cnmt.nca, {nca} .nca")
        if cnmt == 0 or nca == 0:
            raise ValueError("ZIP enthaelt keine vollstaendige Switch-2-Firmware (.cnmt oder .nca fehlen)")
        if cnmt != cnmt_nca:
            raise ValueError(f"Anzahl .cnmt ({cnmt}) != .cnmt.nca ({cnmt_nca}) -> unvollstaendig")

        from nx2_pc_server import load_firmware_catalog
        from validate_fw import validate

        cat = load_firmware_catalog(tmp, verify_sha256=True, exfat_only=False)
        if cat.sysupdate_meta is None:
            raise ValueError("SystemUpdate-Meta fehlt")
        log(f"SHA-256 (Upstream) OK: {len(cat.files_by_id)} NCAs, {len(cat.metas_by_key)} Metas, "
            f"SystemUpdate v0x{cat.sysupdate_meta.version:08x}")
        res = validate(tmp, verify_sha256=True)
        for e in res.errors[:10]:
            log(f"Vollstaendigkeit: {e}")
        if not res.ok:
            raise ValueError(f"Firmware unvollstaendig ({len(res.errors)} Fehler)")
        log(f"Vollstaendigkeit OK: {res.content_present}/{res.content_refs} referenzierte Content-NCAs vorhanden, Groesse + SHA-256 passend")

        info = zip_id(src) | {"cnmt": cnmt, "cnmt_nca": cnmt_nca, "nca": nca}
        (tmp / MARKER).write_text(json.dumps(info))
        swap_in(tmp, target)
        log(f"fertig -> {target}")
        return 0
    except Exception as exc:  # noqa: BLE001
        log(f"FEHLER: {exc} -> Entpacken verworfen, {target.name} unveraendert")
        shutil.rmtree(tmp, ignore_errors=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
