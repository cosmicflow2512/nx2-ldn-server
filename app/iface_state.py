#!/usr/bin/env python3
"""Fail-safe "is the Wi-Fi interface free?" check (container add-on).

Used by preflight.py (MODE=check) and by entrypoint.sh right before the AP is
started in MODE=probe / MODE=serve. Only an interface that is *positively*
recognised as free is accepted:

  * `iw dev <if> info` must succeed and report exactly `type managed`
  * `iw dev <if> link` must succeed and report "Not connected"
  * `ip -j addr show dev <if>` (structured JSON) must succeed and be parseable;
    every address is evaluated on its own: any IPv4 outside 169.254.0.0/16 and
    any IPv6 that is not link-local (fe80::/10) counts as a host address -> busy.
    An empty address list is fine; unreadable output = unknown -> busy
Any command failure or unparseable output is treated as "state unknown" -> busy.

CLI: iface_state.py <ifname>   exit 0 = free, 1 = busy/unknown (reasons on stdout)
"""
from __future__ import annotations

import ipaddress
import re
import subprocess
import sys


def run(*args: str) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(list(args), capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return subprocess.CompletedProcess(list(args), 127, "", str(exc))


def _addr_reasons(out: str) -> list[str]:
    """Structured iproute2 JSON. Empty address list = fine; anything unreadable = unknown."""
    import json

    if not out.strip():
        return ["'ip -j addr' lieferte keine Ausgabe -> Zustand unbekannt"]
    try:
        data = json.loads(out)
    except ValueError as exc:
        return [f"Adressausgabe nicht auswertbar ({exc.__class__.__name__}) -> Zustand unbekannt"]
    if not isinstance(data, list):
        return ["Adressausgabe: oberste Ebene ist keine Liste -> Zustand unbekannt"]
    infos = []
    for link in data:
        if not isinstance(link, dict) or not isinstance(link.get("addr_info"), list):
            return [f"Adressausgabe: Interface-Eintrag ohne gueltige addr_info-Liste {link!r} -> Zustand unbekannt"]
        infos.extend(link["addr_info"])
    reasons = []
    for ai in infos:
        local = ai.get("local") if isinstance(ai, dict) else None
        if not local:
            reasons.append(f"Adresseintrag ohne Adresse {ai!r} -> Zustand unbekannt")
            continue
        try:
            ip = ipaddress.ip_address(local)
        except ValueError:
            reasons.append(f"Adresse nicht auswertbar: {local!r} -> Zustand unbekannt")
            continue
        if ip.version == 4 and ip not in ipaddress.ip_network("169.254.0.0/16"):
            reasons.append(f"Host-IPv4 {local} (vom Host verwaltet, z. B. Unraid-Netzwerkeinstellungen)")
        elif ip.version == 6 and not ip.is_link_local:
            reasons.append(f"Host-IPv6 {local} (vom Host verwaltet)")
    return reasons


def busy_reasons(ifname: str, runner=run) -> tuple[list[str], str]:
    """Returns (reasons, itype). Empty reasons = interface positively free."""
    reasons: list[str] = []
    info = runner("iw", "dev", ifname, "info")
    m = re.search(r"^\s*type (\S+)", info.stdout or "", re.M) if info.returncode == 0 else None
    itype = m.group(1) if m else "?"
    if info.returncode != 0:
        reasons.append(f"'iw dev {ifname} info' fehlgeschlagen (rc={info.returncode}) -> Zustand unbekannt")
    elif itype != "managed":
        reasons.append(f"Typ '{itype}' statt managed" + (" (nicht erkennbar)" if itype == "?" else " (laeuft ein anderer AP/Server?)"))

    link = runner("iw", "dev", ifname, "link")
    out = link.stdout or ""
    if link.returncode != 0:
        reasons.append(f"'iw dev {ifname} link' fehlgeschlagen (rc={link.returncode}) -> Zustand unbekannt")
    elif "Connected to" in out:
        reasons.append("mit einem WLAN verbunden")
    elif "Not connected" not in out:
        reasons.append("Verbindungszustand nicht erkennbar")

    addr = runner("ip", "-j", "addr", "show", "dev", ifname)
    if addr.returncode != 0:
        reasons.append(f"'ip -j addr show dev {ifname}' fehlgeschlagen (rc={addr.returncode}) -> Zustand unbekannt")
    else:
        reasons.extend(_addr_reasons(addr.stdout or ""))
    return reasons, itype


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    reasons, itype = busy_reasons(sys.argv[1])
    if reasons:
        for r in reasons:
            print(f"[iface] BELEGT/UNKLAR: {r}")
        return 1
    print(f"[iface] {sys.argv[1]} frei (managed, nicht verbunden, keine Host-IP)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
