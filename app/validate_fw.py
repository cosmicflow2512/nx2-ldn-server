#!/usr/bin/env python3
"""Full completeness check of a Switch 2 firmware folder (container add-on).

The upstream catalog loader (nx2_pc_server.load_firmware_catalog) checks every
NCA that is present against its content ID, but in the normal (non-exFAT) mode
it does not check that every content referenced by a .cnmt is actually present.
This module closes that gap without touching upstream code:

  * every *.cnmt must have its *.cnmt.nca (same content ID)
  * every content record of every *.cnmt must exist as *.nca with the
    expected size (40-bit LE) and full SHA-256
  * no orphan content NCAs (present but not referenced by any .cnmt) -> WARN
  * exactly one SystemUpdate meta (type 3)
  * sub-metas listed by the SystemUpdate meta (if any) that are not in the
    folder are reported neutrally: which of them a console needs depends on
    the console, so they are NOT an error

Exit code (CLI): 0 = complete, 1 = incomplete/invalid.
"""
from __future__ import annotations

import hashlib
import json
import struct
import sys
from dataclasses import dataclass, field
from pathlib import Path

CNMT_HDR = struct.Struct("<QIBBHHHBB")      # tid, ver, type, res, ext_size, content_count, meta_count, attr, storage
CONTENT_REC = 56                            # sha256[32] cid[16] size[5..6] attr type
META_REC = struct.Struct("<QIBB2x")         # tid, ver, type, attr
META_TYPE_SYSTEM_UPDATE = 3
CHUNK = 1 << 20


def _hex32(s: str) -> bool:
    if len(s) != 32:
        return False
    try:
        bytes.fromhex(s)
        return True
    except ValueError:
        return False


def _sha256(p: Path) -> tuple[bytes, int]:
    h = hashlib.sha256()
    n = 0
    with p.open("rb") as f:
        while buf := f.read(CHUNK):
            h.update(buf)
            n += len(buf)
    return h.digest(), n


@dataclass
class Result:
    ok: bool = True
    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)
    metas: list[tuple[int, int, int]] = field(default_factory=list)      # (tid, ver, type) present
    content_refs: int = 0
    content_present: int = 0
    sysupdate: tuple[int, int] | None = None                            # (tid, ver)
    submetas_listed: list[tuple[int, int, int]] = field(default_factory=list)
    submetas_absent: list[tuple[int, int, int]] = field(default_factory=list)

    def err(self, msg: str) -> None:
        self.ok = False
        self.errors.append(msg)

    def as_dict(self) -> dict:
        h = lambda t: f"0x{t:016x}"  # noqa: E731
        return {
            "ok": self.ok,
            "errors": self.errors,
            "warnings": self.warnings,
            "metas": len(self.metas),
            "content_refs": self.content_refs,
            "content_present": self.content_present,
            "sysupdate": None if self.sysupdate is None else {"title_id": h(self.sysupdate[0]), "version": f"0x{self.sysupdate[1]:08x}"},
            "submetas_listed": len(self.submetas_listed),
            "submetas_absent": [h(t) for t, _v, _ty in self.submetas_absent],
            "title_ids": sorted({h(t) for t, _v, _ty in self.metas}),
        }


def validate(fw_dir: Path, verify_sha256: bool = True) -> Result:
    r = Result()
    if not fw_dir.is_dir():
        r.err(f"Ordner fehlt: {fw_dir}")
        return r
    files = {p.name: p for p in fw_dir.iterdir() if p.is_file() and not p.name.startswith(".")}
    cnmts = {n[:-5]: p for n, p in files.items() if n.endswith(".cnmt") and _hex32(n[:-5])}
    meta_ncas = {n[:-9] for n in files if n.endswith(".cnmt.nca") and _hex32(n[:-9])}
    content_ncas = {n[:-4]: p for n, p in files.items()
                    if n.endswith(".nca") and not n.endswith(".cnmt.nca") and _hex32(n[:-4])}
    if not cnmts:
        r.err("keine .cnmt-Dateien")
        return r

    referenced: set[str] = set()
    sysups: list[tuple[int, int, bytes, int, int, int]] = []
    for cid, cpath in sorted(cnmts.items()):
        if cid not in meta_ncas:
            r.err(f"{cpath.name}: passende {cid}.cnmt.nca fehlt")
        raw = cpath.read_bytes()
        if len(raw) < 0x20:
            r.err(f"{cpath.name}: CNMT zu kurz")
            continue
        tid, ver, mtype, _res, ext_sz, cnt, meta_cnt, _attr, _st = CNMT_HDR.unpack_from(raw, 0)
        r.metas.append((tid, ver, mtype))
        off = 0x20 + ext_sz
        if off + cnt * CONTENT_REC > len(raw):
            r.err(f"{cpath.name}: Content-Tabelle abgeschnitten")
            continue
        for i in range(cnt):
            rec = raw[off + i * CONTENT_REC: off + (i + 1) * CONTENT_REC]
            exp_sha, ccid = rec[0:32], rec[32:48].hex()
            exp_sz = int.from_bytes(rec[48:53], "little")
            referenced.add(ccid)
            r.content_refs += 1
            p = content_ncas.get(ccid)
            if p is None:
                r.err(f"{cpath.name} (0x{tid:016x}) referenziert {ccid}.nca -> FEHLT")
                continue
            if verify_sha256:
                digest, size = _sha256(p)
                if size != exp_sz:
                    r.err(f"{p.name}: Groesse {size} != erwartet {exp_sz}")
                    continue
                if digest != exp_sha:
                    r.err(f"{p.name}: SHA-256 passt nicht zur CNMT")
                    continue
            elif p.stat().st_size != exp_sz:
                r.err(f"{p.name}: Groesse {p.stat().st_size} != erwartet {exp_sz}")
                continue
            r.content_present += 1
        if mtype == META_TYPE_SYSTEM_UPDATE:
            sysups.append((tid, ver, raw, off + cnt * CONTENT_REC, meta_cnt, ext_sz))

    orphans = sorted(set(content_ncas) - referenced)
    if orphans:
        r.warnings.append(f"{len(orphans)} Content-NCA(s) von keiner CNMT referenziert: {', '.join(orphans[:5])}")

    if len(sysups) != 1:
        r.err(f"{len(sysups)} SystemUpdate-Metas gefunden (erwartet genau 1)")
    else:
        tid, ver, raw, moff, meta_cnt, _ext = sysups[0]
        r.sysupdate = (tid, ver)
        if meta_cnt and moff + meta_cnt * META_REC.size > len(raw):
            r.err(f"SystemUpdate-CNMT: Meta-Tabelle abgeschnitten ({meta_cnt} Eintraege deklariert, "
                  f"Platz fuer {max(0, (len(raw) - moff) // META_REC.size)})")
        elif meta_cnt:
            present = {(t, ty) for t, _v, ty in r.metas}
            for i in range(meta_cnt):
                st, sv, sty, _sa = META_REC.unpack_from(raw, moff + i * META_REC.size)
                r.submetas_listed.append((st, sv, sty))
                if (st, sty) not in present:
                    r.submetas_absent.append((st, sv, sty))
    return r


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    res = validate(Path(sys.argv[1]), verify_sha256="--fast" not in sys.argv)
    if "--json" in sys.argv:
        print(json.dumps(res.as_dict(), indent=2))
    else:
        for e in res.errors[:20]:
            print(f"[validate] FEHLER: {e}")
        if len(res.errors) > 20:
            print(f"[validate] ... {len(res.errors) - 20} weitere Fehler")
        for w in res.warnings:
            print(f"[validate] WARN: {w}")
        print(f"[validate] {len(res.metas)} Metas, {res.content_present}/{res.content_refs} referenzierte Content-NCAs vorhanden und geprueft"
              + ("" if res.sysupdate is None else f", SystemUpdate v0x{res.sysupdate[1]:08x}"))
        if res.submetas_absent:
            print(f"[validate] INFO: {len(res.submetas_absent)} vom SystemUpdate gelistete Metas nicht im Paket "
                  f"(ob eine Konsole sie anfordert, haengt von der Konsole ab): "
                  + ", ".join(f"0x{t:016x}" for t, _v, _ty in res.submetas_absent[:10]))
        print("[validate] VOLLSTAENDIG" if res.ok else "[validate] UNVOLLSTAENDIG")
    return 0 if res.ok else 1


if __name__ == "__main__":
    sys.exit(main())
