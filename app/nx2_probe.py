#!/usr/bin/env python3
"""MODE=probe (container add-on, not part of upstream).

Runs the upstream LDN server unchanged, but swaps the nim delivery handler for
a probe handler:
  * answers every GetMetaPackagedContentInfo request (metadata only)
  * streams only meta NCAs (*.cnmt.nca, a few KB each) so the Switch 2 can
    resolve its full list of required metas
  * stops BEFORE the first real content NCA and does not acknowledge
    UpdateProgress, so no firmware content is transferred
Result:
  * a meta that is missing from the package (e.g. 0x040000000000084e)
    -> console needs packages the firmware package lacks (Variation 12)
  * UpdateProgress or a request for real content without anything missing
    -> the package covers everything this console asks for
After the result the server shuts down on its own.
"""
from __future__ import annotations

import logging
import os
import signal
import socket
import struct
import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nx2_ldn_server  # noqa: E402
from nx2_pc_server import (  # noqa: E402
    DELIVERY_HEADER_STRUCT,
    DELIVERY_MAGIC_REQUEST,
    GET_CONTENT_ARG_STRUCT,
    META_KEY_STRUCT,
    MSG_EXIT,
    MSG_GET_CONTENT,
    MSG_GET_META_PACKAGED_CONTENT_INFO,
    MSG_UPDATE_PROGRESS,
    CHUNK_SIZE,
    _recv_exact,
    _send_reply_header,
)

LOG = logging.getLogger("probe")
_done = threading.Event()


def _result(lines: list[str]) -> None:
    for line in lines:
        LOG.warning("PROBE-ERGEBNIS: %s", line)
    _done.set()
    # Let the upstream main loop clean up (AP down, wlan0 back to managed).
    threading.Timer(2.0, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()


def probe_nim_client(conn: socket.socket, addr: tuple[str, int], catalog, dry_run: bool = False) -> None:  # noqa: ARG001
    LOG.warning("PROBE: nim-Client verbunden %s:%d - nur Metadaten, es wird keine Firmware uebertragen", addr[0], addr[1])
    metas = 0
    meta_ncas = 0
    meta_bytes = 0
    try:
        while True:
            raw = _recv_exact(conn, DELIVERY_HEADER_STRUCT.size)
            if raw is None:
                LOG.warning("PROBE: Client getrennt (Metas=%d, Meta-NCAs=%d)", metas, meta_ncas)
                if not _done.is_set():
                    _result([f"UNKLAR: Switch 2 hat nach {metas} Metas getrennt, ohne dass etwas fehlte und vor UpdateProgress."])
                return
            magic, msg_id, _pad, meta_size, data_size = DELIVERY_HEADER_STRUCT.unpack(raw)
            if magic != DELIVERY_MAGIC_REQUEST:
                raise ValueError(f"Invalid delivery magic 0x{magic:08x}")
            if meta_size > 0:
                _recv_exact(conn, meta_size)

            if msg_id == MSG_EXIT:
                LOG.warning("PROBE: Client hat Exit gesendet (Metas=%d)", metas)
                if not _done.is_set():
                    _result([f"UNKLAR: Switch 2 hat die Sitzung nach {metas} Metas beendet."])
                return

            if msg_id == MSG_GET_META_PACKAGED_CONTENT_INFO:
                tid, ver, mtype, _it = META_KEY_STRUCT.unpack(_recv_exact(conn, META_KEY_STRUCT.size))
                me = catalog.metas_by_key.get((tid, ver, mtype))
                if me is None:
                    m = catalog.metas_by_id_type.get((tid, mtype), [])
                    me = m[0] if len(m) == 1 else None
                if me is None:
                    var12 = 0x0400000000000840 <= tid <= 0x040000000000085F
                    _result([
                        f"META FEHLT: 0x{tid:016x} v0x{ver:08x} type={mtype} (nach {metas} gefundenen Metas)",
                        "-> Diese Konsole braucht Pakete, die im Firmware-Paket fehlen."
                        + (" Das ist ein Variation-12-Sprachausgabe-Paket -> Konsole ist VARIATION 12." if var12 else ""),
                        "-> Es wurde keine Firmware uebertragen. MODE=serve mit diesem Paket NICHT starten.",
                    ])
                    return
                payload = me.to_packaged_content_info()
                _send_reply_header(conn, MSG_GET_META_PACKAGED_CONTENT_INFO, len(payload))
                conn.sendall(payload)
                metas += 1
                LOG.info("PROBE: Meta %d OK 0x%016x v0x%08x", metas, tid, ver)

            elif msg_id == MSG_GET_CONTENT:
                cid, flag = GET_CONTENT_ARG_STRUCT.unpack(_recv_exact(conn, GET_CONTENT_ARG_STRUCT.size))
                fe = catalog.files_by_id.get(cid)
                if fe is None:
                    _result([f"CONTENT FEHLT: {cid.hex()} -> Firmware-Paket unvollstaendig. Nichts uebertragen."])
                    return
                if not fe.path.name.endswith(".cnmt.nca"):
                    _result([
                        f"OK: Switch 2 hat alle {metas} Metas aufgeloest, nichts fehlt, sie verlangt jetzt echte Firmware ({fe.path.name}).",
                        "-> VOR dem Senden gestoppt. Das Firmware-Paket passt zu dieser Konsole (Variation 11 reicht).",
                        "-> MODE=serve kann gestartet werden.",
                    ])
                    return
                _send_reply_header(conn, MSG_GET_CONTENT, fe.size)
                with fe.path.open("rb") as f:
                    while chunk := f.read(CHUNK_SIZE):
                        conn.sendall(chunk)
                meta_ncas += 1
                meta_bytes += fe.size
                LOG.info("PROBE: Meta-NCA %d %s (%d Bytes)", meta_ncas, fe.path.name, fe.size)

            elif msg_id == MSG_UPDATE_PROGRESS:
                (total,) = struct.unpack("<q", _recv_exact(conn, 8))
                _result([
                    f"OK: Switch 2 hat alle {metas} Metas aufgeloest, nichts fehlt (Update-Groesse {total / 1048576:.1f} MB).",
                    "-> Bei UpdateProgress gestoppt, VOR jeder Firmware. Das Paket passt zu dieser Konsole (Variation 11 reicht).",
                    "-> MODE=serve kann gestartet werden.",
                ])
                return
            else:
                raise ValueError(f"Unsupported delivery message id={msg_id}")
    except Exception as exc:  # noqa: BLE001
        LOG.error("PROBE: nim-Sitzungsfehler (%s:%d): %s", addr[0], addr[1], exc)
        if not _done.is_set():
            _result([f"UNKLAR: Sitzungsfehler {exc}"])
    finally:
        try:
            conn.close()
        except OSError:
            pass


if __name__ == "__main__":
    nx2_ldn_server.handle_nim_client = probe_nim_client
    sys.exit(nx2_ldn_server.main(sys.argv[1:]))
