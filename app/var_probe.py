#!/usr/bin/env python3
"""Read-only probe: liest Variation, Firmware und exFAT-Status einer Switch 2 aus, OHNE Update.

Eigene Datei dieses Containers (nicht Upstream). Nutzt die unveraenderten Upstream-Module.

Ablauf: LDN-AP + LCS-Lobby wie MODE=serve. Sobald die Switch 2 der Gruppe beitritt, schickt sie
im JOIN ihre eigene NsSystemDeliveryInfo mit. Diese wird geloggt, danach wird die Verbindung
beendet, BEVOR der Host START_COMM (0x0A) oder den SystemUpdate-Trigger (0x10) sendet.

Drei unabhaengige Sicherungen gegen ein Update:
  1. Stop direkt nach dem JOIN (LcsHostServer prueft stop_event vor START_COMM).
  2. Kein nim-Server auf TCP 55556: es gibt nichts, von dem die Switch 2 Firmware laden koennte.
  3. Die DeliveryInfo des Hosts ist 256 Null-Bytes (keine gueltige HMAC-Signatur).
"""

from __future__ import annotations

import argparse
import logging
import os
import random
import signal
import struct
import sys
import threading
from pathlib import Path

from lcs_host import LCS_CTRL_PORT, LcsHostServer, build_lcs_advertise_data
from ldn_nl80211 import LdnAccessPoint
from nx1_keys import extract_all_nx1_secrets
from nx2_ldn_server import _resolve_nx1_fw, _resolve_prod_keys, select_default_iface
from nx2_pc_server import DELIVERY_BODY_STRUCT

LOG = logging.getLogger("var_probe")


def decode_client_info(info: bytes) -> dict:
    """NsSystemDeliveryInfo-Body (Layout wie nx2_pc_server.DELIVERY_BODY_STRUCT)."""
    (sys_proto, app_proto, has_exfat, version, old_sysup_id,
     variation, group, region, platform, sysup_flag, sysup_id) = DELIVERY_BODY_STRUCT.unpack(info[:DELIVERY_BODY_STRUCT.size])
    return {
        "variation": variation,
        "firmware_group": group,
        "region": region,
        "platform": platform,
        "has_exfat": has_exfat,
        "version": version,
        "system_update_id": sysup_id,
        "old_system_update_id": old_sysup_id,
        "protocol": (sys_proto, app_proto, sysup_flag),
    }


def fmt_version(v: int) -> str:
    # Nintendo-Versionsschema: major<<26 | minor<<20 | micro<<16 | relstep
    return f"{(v >> 26) & 0x3F}.{(v >> 20) & 0x3F}.{(v >> 16) & 0xF}"


def report(d: dict) -> list[str]:
    lines = [
        "=" * 64,
        "SWITCH 2 (aus ihrem JOIN, kein Update ausgeloest)",
        f"  Firmware:        {fmt_version(d['version'])}  (0x{d['version']:08x})",
        f"  Variation:       {d['variation']}",
        f"  Firmware-Gruppe: {d['firmware_group']}",
        f"  Region:          {d['region']}",
        f"  Plattform:       {d['platform']} (1 = Switch 2)",
        f"  exFAT aktiv:     {'ja' if d['has_exfat'] else 'nein'} (has_exfat={d['has_exfat']})",
        f"  SystemUpdate-ID: 0x{d['system_update_id']:016x}",
        "=" * 64,
    ]
    return lines


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Switch 2 Variation auslesen, ohne Update")
    p.add_argument("--iface", default="auto")
    p.add_argument("--channel", type=int, default=1)
    p.add_argument("--mode", choices=["ap", "ap-tap"], default="ap")
    p.add_argument("--prod-keys", default=None)
    p.add_argument("--nx1-fw", default=None)
    p.add_argument("--nickname", default="PCUpdater")
    p.add_argument("--carrier-tid", type=lambda x: int(x, 0), default=0x0100152000022000)
    p.add_argument("--carrier-ver", default="3.0.4")
    p.add_argument("--carrier-size", type=lambda x: int(x, 0), default=0)
    p.add_argument("--report", default=None, help="Ergebnis zusaetzlich in diese Datei schreiben")
    p.add_argument("--timeout", type=int, default=0, help="Sekunden bis Abbruch ohne Switch (0 = unbegrenzt)")
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args(argv)

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s [%(levelname)s] %(message)s")
    if os.geteuid() != 0:
        LOG.error("Root noetig (nl80211 / AP-Modus).")
        return 1

    iface = select_default_iface() if args.iface == "auto" else args.iface
    sec = extract_all_nx1_secrets(_resolve_prod_keys(args.prod_keys), _resolve_nx1_fw(args.nx1_fw))
    LOG.info("LDN-Schluessel aus prod.keys + Switch-1-Firmware geladen.")

    session_token = random.randint(1, 0xFFFFFFFF)

    def adv(accept_join: bool, members: int, state: int) -> bytes:
        return build_lcs_advertise_data(
            nickname=args.nickname, session_token=session_token, accept_join=accept_join,
            current_members=members, max_members=8, lobby_state=state,
            carrier_title_id=args.carrier_tid, carrier_size=args.carrier_size,
            carrier_display_version=args.carrier_ver,
        )

    ap = LdnAccessPoint(ifname=iface, channel=args.channel, secrets_obj=sec,
                        application_data=adv(True, 1, 0), mode=args.mode)

    stop_event = threading.Event()
    result: dict = {}
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())

    def on_joined(client) -> None:
        # Sicherung 1: sofort stoppen; LcsHostServer prueft stop_event vor START_COMM/Trigger.
        stop_event.set()
        try:
            result.update(decode_client_info(client.client_delivery_info))
        except (struct.error, ValueError) as exc:
            LOG.error("Client-DeliveryInfo nicht lesbar: %s", exc)

    ap.start()
    try:
        lcs = LcsHostServer(
            bind_ip=ap.host_ip,
            sender_ip=ap.host_ip,
            delivery_info=bytes(256),          # Sicherung 3: ungueltige DeliveryInfo
            host_nickname=args.nickname,
            port=LCS_CTRL_PORT,
            auto_start=True,                   # kein input(); stop_event greift nach 0,5 s
            on_client_joined=on_joined,
        )
        # Sicherung 2: KEIN nim-Server auf 55556.
        t = threading.Thread(target=lcs.serve, kwargs={"once": True, "stop_event": stop_event},
                             name="lcs-probe", daemon=True)
        t.start()
        LOG.info("PROBE bereit (kein Update moeglich). Auf der Switch 2: Spiel markieren -> '+' -> "
                 "Software-Update -> Mit lokalen Nutzern abgleichen -> '%s' beitreten.", args.nickname)
        waited = 0.0
        while not stop_event.is_set():
            stop_event.wait(0.5)
            waited += 0.5
            if args.timeout and waited >= args.timeout:
                LOG.warning("Keine Switch 2 innerhalb von %ds beigetreten.", args.timeout)
                break
        t.join(timeout=3.0)
    finally:
        stop_event.set()
        ap.stop()

    if not result:
        LOG.warning("Keine Daten von einer Switch 2 erhalten.")
        return 2
    lines = report(result)
    for line in lines:
        LOG.info(line)
    if args.report:
        Path(args.report).write_text("\n".join(lines) + "\n", encoding="utf-8")
        LOG.info("Ergebnis gespeichert: %s", args.report)
    LOG.info("Verbindung beendet, bevor ein Update angestossen wurde. Die Switch 2 meldet "
             "jetzt vermutlich einen Verbindungsfehler; das ist erwartet.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
