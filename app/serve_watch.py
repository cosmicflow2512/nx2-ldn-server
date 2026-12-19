#!/usr/bin/env python3
"""Supervisor for MODE=serve / MODE=probe (container add-on, not part of upstream).

Runs nx2_ldn_server.py (serve) or nx2_probe.py (probe) as a child process,
passes its output through unchanged, forwards SIGTERM/SIGINT, returns the
child's exit code, and adds neutral diagnostic blocks:
  * package content at start (what is in the package, nothing about consoles)
  * configured carrier game and the documented waiting times
  * a block when the Switch 2 requests a meta that is not in the package
  * elapsed time since the Switch 2 connected and since its last activity
"""
from __future__ import annotations

import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

MISSING_RE = re.compile(r"Meta not found: title_id=0x([0-9a-fA-F]{16}) ver=0x([0-9a-fA-F]{8})")
ACTIVITY_RE = re.compile(r"nim client connected|Sent\[\d+\]|Meta\[\d+\]|UpdateProgress|PROBE: Meta")
TID_084E = 0x040000000000084E
KNOWN_CARRIERS = {
    0x0100152000022000: "Mario Kart 8 Deluxe",
    0x0100C3601518C000: "Sid Meier's Civilization VII",
}
BAR = "=" * 78


def banner(lines: list[str]) -> None:
    print(BAR, flush=True)
    for line in lines:
        print(f"[watch] {line}", flush=True)
    print(BAR, flush=True)


def arg_value(args: list[str], name: str) -> str | None:
    if name in args:
        i = args.index(name)
        if i + 1 < len(args):
            return args[i + 1]
    return None


def package_info(fw_dir: str | None) -> list[str]:
    if not fw_dir:
        return ["Firmware-Paket: kein Ordner uebergeben."]
    try:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from nx2_pc_server import load_firmware_catalog

        cat = load_firmware_catalog(Path(fw_dir), verify_sha256=False, exfat_only=False)
        tids = {k[0] for k in cat.metas_by_key}
        ver = cat.sysupdate_meta.version if cat.sysupdate_meta else None
        lines = [
            f"FIRMWARE-PAKET: {fw_dir}",
            f"{len(cat.metas_by_key)} Metas, {len(cat.files_by_id)} NCAs"
            + ("" if ver is None else f", SystemUpdate v0x{ver:08x}"),
            f"0x040000000000084e im Paket: {'ja' if TID_084E in tids else 'nein'}.",
        ]
        if TID_084E not in tids:
            lines += [
                "Auch Konsolen mit gemeldeter Variation 12 koennen mit diesem Paket kompatibel sein (GBAtemp-Beitrag 10964376).",
                "Fordert eine Konsole zusaetzliche Pakete an, wird ein Paket benoetigt, das sie enthaelt.",
                "MODE=probe zeigt, welche Metas die Konsole tatsaechlich anfordert.",
            ]
        return lines
    except Exception as exc:  # noqa: BLE001
        return [f"Firmware-Paket konnte nicht gelesen werden: {exc}"]


def carrier_line(args: list[str]) -> tuple[str, str]:
    raw = arg_value(args, "--carrier-tid")
    tid = int(raw, 16) if raw else 0x0100152000022000
    name = KNOWN_CARRIERS.get(tid, f"Spiel mit Title ID 0x{tid:016x}")
    ver = arg_value(args, "--carrier-ver") or ("3.0.4" if raw is None else "?")
    return name, f"Carrier: {name} (0x{tid:016x}, Anzeige-Version {ver})"


def main() -> int:
    args = sys.argv[1:]
    probe = "--probe" in args
    if probe:
        args = [a for a in args if a != "--probe"]
    fw_dir = arg_value(args, "--fw-dir")
    carrier_name, carrier = carrier_line(args)

    banner(package_info(fw_dir))
    steps = (f"Auf der Switch 2: '{carrier_name}' markieren -> + -> Software-Update -> "
             "Version mit lokalen Benutzern abgleichen -> beitreten -> Popup bestaetigen.")
    if probe:
        banner([
            "PRUEFMODUS (MODE=probe): Es wird KEINE Firmware-Datei uebertragen.",
            "Die Switch 2 bekommt nur Metadaten (.cnmt.nca, wenige KB). Vor der ersten Firmware-Datei wird gestoppt.",
            carrier, steps,
            "Danach zeigt die Switch 2 einen Fehler. Das ist im Pruefmodus gewollt.",
            "Ergebnis: Block 'ERGEBNIS PRUEFMODUS', /data/probe_report.json und der Exit-Code des Containers.",
        ])
    else:
        banner([
            "UPDATE-MODUS (MODE=serve).",
            carrier, steps,
            "Erfahrungswerte des Autors (keine Garantie): Phase 1 etwa 65-70 s bei 0 %, Phase 2 etwa 4-6 min bis zum Neustart.",
            "Bei 0 % nicht abbrechen, solange im Log noch Aktivitaet auftaucht. Der Watcher meldet die Zeit seit der letzten Aktivitaet.",
        ])

    script = "nx2_probe.py" if probe else "nx2_ldn_server.py"
    child = subprocess.Popen(
        [sys.executable, "-u", str(Path(__file__).resolve().parent / script), *args],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
    )

    def forward(signum, _frame):
        if child.poll() is None:
            child.send_signal(signum)

    signal.signal(signal.SIGTERM, forward)
    signal.signal(signal.SIGINT, forward)

    state: dict = {"connected": None, "last": None}

    def ticker() -> None:
        while child.poll() is None:
            time.sleep(30)
            c, last = state["connected"], state["last"]
            if c is not None and child.poll() is None:
                now = time.monotonic()
                print(f"[watch] Laufzeit seit Verbindung: {int(now - c)} s | letzte Aktivitaet vor {int(now - last)} s", flush=True)

    threading.Thread(target=ticker, daemon=True).start()

    results: list[str] = []
    missing: dict[int, str] = {}
    assert child.stdout is not None
    for line in child.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        if ACTIVITY_RE.search(line):
            now = time.monotonic()
            if state["connected"] is None:
                state["connected"] = now
            state["last"] = now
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
        msg = [
            "FEHLENDE METADATEN",
            f"Angeforderte Title-ID: 0x{tid:016x} (v0x{m.group(2)})",
            "Diese Meta ist im aktuellen Firmware-Paket nicht vorhanden.",
        ]
        if tid == TID_084E:
            msg.append("Im GBAtemp-Thread wurde dieser Fall in Verbindung mit zusaetzlichen Sprachausgabe-Paketen "
                       "(Variation 12) und Fehler 2211-0516 beobachtet.")
        msg += [
            "Ein Paket, das diese Meta enthaelt, wird benoetigt.",
            "Container stoppen (Unraid Stop / docker stop nx2-ldn-server). Ob die Konsole dabei etwas gespeichert hat, ist nicht bekannt.",
            f"Bisher fehlend: {', '.join(f'0x{t:016x}' for t in sorted(missing))}",
        ]
        banner(msg)

    rc = child.wait()
    if rc < 0:                      # Popen: -N = durch Signal N beendet -> Shell-Konvention 128+N
        rc = 128 - rc
    if probe:
        banner(["ERGEBNIS PRUEFMODUS:"] + (results or ["Keine Aussage: keine Sitzung mit der Switch 2 (Popup nicht bestaetigt?)."])
               + [f"Exit-Code: {rc}"])
    if missing:
        banner([f"Server beendet. Fehlende Metas in diesem Lauf: {', '.join(f'0x{t:016x}' for t in sorted(missing))}"])
    return rc


if __name__ == "__main__":
    sys.exit(main())
