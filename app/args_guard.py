#!/usr/bin/env python3
"""Consistency guard for the server arguments (container add-on).

The entrypoint checks and firewalls one interface, validates one firmware
folder, etc. EXTRA_ARGS must not be able to change any of these afterwards.
The upstream argparse parser accepts repeated options (last one wins),
`--opt=value` and unambiguous abbreviations (`--if wlan1`), so a simple string
search is not enough. This guard uses the REAL upstream parser:

1. It captures the upstream ArgumentParser, replaces every default with a
   sentinel and parses EXTRA_ARGS alone. Every option that is *present* in
   EXTRA_ARGS (in any spelling) is detected, even if its value equals the
   default. Managed options -> error.
2. It parses the full final argv and checks that the effective values equal
   what the entrypoint checked (iface, fw_dir, prod_keys, nx1_fw, channel,
   mode, carrier, ...).

Usage: args_guard.py --extra-count N [--expect key=value ...] -- <final argv ...>
The final argv is exactly the list the server will get (entrypoint args + EXTRA_ARGS,
split ONCE by the entrypoint); its last N tokens are the EXTRA_ARGS part.
With --extra-count N and no --expect: only step 1 (used by MODE=selftest: N must be 0).
Exit 0 = consistent, 2 = configuration error (reason on stdout).
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

# Options that the entrypoint manages or that change the mode / weaken integrity.
MANAGED = {
    "iface": "IFACE", "channel": "CHANNEL", "mode": "LDN_MODE", "fw_dir": "FW_DIR",
    "prod_keys": "(automatisch aus /data)", "nx1_fw": "(automatisch aus /data)",
    "carrier_tid": "CARRIER_TID", "carrier_ver": "CARRIER_VER", "has_exfat": "HAS_EXFAT",
    "dry_run": "DRY_RUN", "verbose": "VERBOSE", "log_file": "(fest: /data/nx2_ldn_server.log)",
    "no_log_file": "(nicht erlaubt)", "no_hash_verify": "(nicht erlaubt: Integritaetspruefung)",
    "list_ifaces": "MODE=list", "detect_iface": "(intern)", "self_test": "MODE=selftest",
    "manual": "(nicht moeglich: der Container hat keine interaktive Eingabe, input() endet sofort mit EOF)",
}
_SENTINEL = object()


def _capture_parser():
    import nx2_ldn_server

    captured: dict = {}
    orig = argparse.ArgumentParser.parse_args

    def grab(self, args=None, namespace=None):  # noqa: ANN001
        captured["p"] = self
        return orig(self, [], namespace)

    argparse.ArgumentParser.parse_args = grab
    try:
        nx2_ldn_server.parse_args([])
    finally:
        argparse.ArgumentParser.parse_args = orig
    return captured["p"], nx2_ldn_server.parse_args


def check(expect: dict[str, str], final_argv: list[str], extra: list[str]) -> list[str]:
    errors: list[str] = []
    parser, parse_args = _capture_parser()

    # 1) which options are present in EXTRA_ARGS (any spelling)?
    parser.set_defaults(**{a.dest: _SENTINEL for a in parser._actions if a.dest != "help"})  # noqa: SLF001
    parser.exit_on_error = False
    try:
        ns, unknown = parser.parse_known_args(extra)
    except (argparse.ArgumentError, SystemExit) as exc:
        return [f"EXTRA_ARGS nicht auswertbar: {exc}"]
    if unknown:
        errors.append(f"EXTRA_ARGS enthaelt unbekannte Argumente: {' '.join(unknown)}")
    for dest, var in MANAGED.items():
        if getattr(ns, dest, _SENTINEL) is not _SENTINEL:
            errors.append(f"EXTRA_ARGS setzt '{dest.replace('_', '-')}' -> nicht erlaubt, wird ueber {var} verwaltet")

    # 2) effective values of the final argv must match what the entrypoint checked
    try:
        eff = parse_args(final_argv)
    except SystemExit:
        return errors + ["finale Argumentliste nicht auswertbar"]
    for key, want in expect.items():
        have = getattr(eff, key, None)
        if key == "carrier_tid":
            ok = have == int(want, 0)
        elif key in ("channel", "has_exfat"):
            ok = have == int(want)
        elif key in ("dry_run", "verbose"):
            ok = bool(have) == (want == "1")
        else:
            ok = str(have) == want
        if not ok:
            errors.append(f"effektiver Wert {key}={have!r} weicht vom geprueften Wert {want!r} ab")
    return errors


def main() -> int:
    argv = sys.argv[1:]
    try:
        sep = argv.index("--")
        head = argv[:sep]
        n = int(head[head.index("--extra-count") + 1])
    except (ValueError, IndexError):
        print(__doc__)
        return 2
    expect = dict(kv.split("=", 1) for kv in head if "=" in kv)
    final_argv = argv[sep + 1:]
    extra = final_argv[len(final_argv) - n:] if n else []
    errs = check(expect, final_argv, extra)
    for e in errs:
        print(f"[args] FEHLER: {e}")
    if errs:
        return 2
    print("[args] Konfiguration konsistent (Interface, Firmware, Keys, Kanal, Modus, Carrier)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
