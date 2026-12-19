#!/usr/bin/env python3
"""Supervisor for MODE=serve (container add-on, not part of upstream).

Runs nx2_ldn_server.py as a child process, passes its output through
unchanged, forwards SIGTERM/SIGINT, and prints a clear banner when the
Switch 2 asks for metas that are not in the firmware package (for example
the Variation 12 text-to-speech packages starting at 0x040000000000084e).
"""
from __future__ import annotations

import re
import signal
import subprocess
import sys
from pathlib import Path

MISSING_RE = re.compile(r"Meta not found: title_id=0x([0-9a-fA-F]{16}) ver=0x([0-9a-fA-F]{8})")
VAR12_TTS_FIRST = 0x040000000000084E
BAR = "=" * 78


def catalog_has(fw_dir: str | None, tid: int) -> bool | None:
    if not fw_dir:
        return None
    try:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from nx2_pc_server import load_firmware_catalog

        cat = load_firmware_catalog(Path(fw_dir), verify_sha256=False, exfat_only=False)
        return any(k[0] == tid for k in cat.metas_by_key)
    except Exception:  # noqa: BLE001
        return None


def banner(lines: list[str]) -> None:
    print(BAR, flush=True)
    for line in lines:
        print(f"[watch] {line}", flush=True)
    print(BAR, flush=True)


def main() -> int:
    args = sys.argv[1:]
    probe = "--probe" in args
    if probe:
        args = [a for a in args if a != "--probe"]
    fw_dir = None
    if "--fw-dir" in args:
        i = args.index("--fw-dir")
        if i + 1 < len(args):
            fw_dir = args[i + 1]

    has_var12 = catalog_has(fw_dir, VAR12_TTS_FIRST)
    if has_var12 is False:
        banner([
            "Firmware-Paket = Variation 11 (ohne 0x040000000000084e).",
            "Konsolen mit Variation 11 werden normal aktualisiert.",
            "Konsolen mit Variation 12 lehnen es ab: im Log erscheint 'Meta not found ... 084e',",
            "danach bricht die Switch 2 mit 2211-0516 ab und installiert nichts.",
        ])
    elif has_var12 is True:
        banner(["Firmware-Paket enthaelt 0x040000000000084e (Variation-12-Pakete vorhanden)."])

    child = subprocess.Popen(
        [sys.executable, "-u", str(Path(__file__).resolve().parent / ("nx2_probe.py" if probe else "nx2_ldn_server.py")), *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )

    def forward(signum, _frame):
        if child.poll() is None:
            child.send_signal(signum)

    signal.signal(signal.SIGTERM, forward)
    signal.signal(signal.SIGINT, forward)

    if probe:
        banner([
            "PRUEFMODUS (MODE=probe): Es wird KEIN Update ausgefuehrt.",
            "Die Switch 2 bekommt nur Metadaten (.cnmt.nca, wenige KB). Vor der ersten echten Firmware-Datei wird gestoppt.",
            "Auf der Switch 2: MK8D markieren -> + -> Software-Update -> Version mit lokalen Benutzern abgleichen -> PCUpdater -> Popup bestaetigen.",
            "Danach meldet die Switch 2 einen Fehler. Das ist im Pruefmodus gewollt.",
        ])
    results: list[str] = []
    missing: dict[int, str] = {}
    assert child.stdout is not None
    for line in child.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        if "PROBE-ERGEBNIS:" in line:
            results.append(line.split("PROBE-ERGEBNIS:", 1)[1].strip())
            continue
        m = MISSING_RE.search(line)
        if not m:
            continue
        tid = int(m.group(1), 16)
        if tid in missing:
            continue
        missing[tid] = m.group(2)
        msg = [f"Switch 2 verlangt ein Meta, das NICHT im Firmware-Paket ist: 0x{tid:016x} v0x{m.group(2)}"]
        if tid == VAR12_TTS_FIRST or 0x0400000000000840 <= tid <= 0x040000000000085F:
            msg += [
                "-> Das ist ein Variation-12-Sprachausgabe-Paket. Diese Konsole ist VARIATION 12.",
                "-> Mit der Variation-11-Firmware geht das Update nicht. Es wird nichts installiert (2211-0516).",
                "-> Noetig ist ein 23.0.1-Paket in Variation 12 mit diesen Metas.",
                "-> Container stoppen (Unraid Stop / docker stop nx2-ldn-server) und offline bleiben.",
            ]
        else:
            msg += ["-> Firmware-Paket unvollstaendig oder passt nicht zu dieser Konsole."]
        msg.append(f"Bisher fehlend: {', '.join(f'0x{t:016x}' for t in sorted(missing))}")
        banner(msg)

    rc = child.wait()
    if probe:
        banner(["ERGEBNIS PRUEFMODUS:"] + (results or ["Keine Aussage: die Switch 2 hat keine Metas abgefragt (Popup nicht bestaetigt?)."]))
    if missing:
        banner([f"Server beendet. Fehlende Metas in diesem Lauf: {', '.join(f'0x{t:016x}' for t in sorted(missing))}"])
    return rc


if __name__ == "__main__":
    sys.exit(main())
