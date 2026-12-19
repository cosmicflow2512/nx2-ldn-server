#!/usr/bin/env python3
"""MODE=probe (container add-on, not part of upstream).

Runs the upstream LDN server unchanged but swaps the nim delivery handler:
  * answers every GetMetaPackagedContentInfo request (metadata only)
  * streams only meta NCAs (*.cnmt.nca, a few KB each) so the Switch 2 can
    resolve the list of metas it wants
  * stops BEFORE the first real content NCA and does not acknowledge
    UpdateProgress, so no firmware content is transferred

The probe only reports what happened in this session. It is NOT a guarantee
that a full update will succeed. Package completeness is checked separately
(validate_fw.py, run by the entrypoint before the probe starts).

Exit codes:
   0 PROBE_OK              every meta requested in this session was present
  10 PROBE_MISSING_META    a requested meta is not in the package
  11 PROBE_MISSING_CONTENT a requested content is not in the package
  12 PROBE_INCONCLUSIVE    session ended before a meaningful result (or no client), content
                           requested without prior metas, or a meta only present in another version
  13 PROBE_SESSION_ERROR   protocol/session error
  14 PROBE_REPORT_ERROR    the final report could not be written (the result is only in the log)
A JSON report is written to $PROBE_REPORT (default /data/probe_report.json).
"""
from __future__ import annotations

import datetime as _dt
import json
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
    CHUNK_SIZE,
    DELIVERY_HEADER_STRUCT,
    DELIVERY_MAGIC_REQUEST,
    GET_CONTENT_ARG_STRUCT,
    META_KEY_STRUCT,
    MSG_EXIT,
    MSG_GET_CONTENT,
    MSG_GET_META_PACKAGED_CONTENT_INFO,
    MSG_UPDATE_PROGRESS,
    _recv_exact,
    _send_reply_header,
)

LOG = logging.getLogger("probe")
CODES = {"PROBE_OK": 0, "PROBE_MISSING_META": 10, "PROBE_MISSING_CONTENT": 11,
         "PROBE_INCONCLUSIVE": 12, "PROBE_SESSION_ERROR": 13, "PROBE_REPORT_ERROR": 14}
STATE: dict = {"result": None, "code": None, "reason": "", "requested": [], "missing": [],
               "version_mismatches": [], "meta_ncas": 0, "stop_point": None}
_done = threading.Event()
FW_DIR = ""


def _h(tid: int) -> str:
    return f"0x{tid:016x}"


def write_report(catalog=None) -> bool:
    path = os.environ.get("PROBE_REPORT", "/data/probe_report.json")
    sysup = getattr(catalog, "sysupdate_meta", None) if catalog is not None else None
    rep = {
        "run_id": os.environ.get("PROBE_RUN_ID", ""),
        "started_at": os.environ.get("PROBE_STARTED_AT", ""),
        "status": "FINISHED",
        "timestamp": _dt.datetime.now(_dt.timezone.utc).isoformat(timespec="seconds"),
        "result": STATE["result"] or "PROBE_INCONCLUSIVE",
        "exit_code": STATE["code"] if STATE["code"] is not None else CODES["PROBE_INCONCLUSIVE"],
        "reason": STATE["reason"] or "keine Sitzung mit der Switch 2",
        "firmware_dir": FW_DIR,
        "firmware_version": None if sysup is None else f"0x{sysup.version:08x}",
        "metas_requested": len(STATE["requested"]),
        "requested_title_ids": sorted({_h(t) for t, _v, _ty in STATE["requested"]}),
        "missing": [{"title_id": _h(t), "version": f"0x{v:08x}", "type": ty} for t, v, ty in STATE["missing"]],
        "version_mismatches": [{"title_id": _h(t), "requested": f"0x{rv:08x}", "in_package": f"0x{pv:08x}", "type": ty}
                               for t, rv, pv, ty in STATE["version_mismatches"]],
        "meta_ncas_sent": STATE["meta_ncas"],
        "stopped_at": STATE["stop_point"],
        "full_install_tested": False,
    }
    try:
        tmp = Path(f"{path}.tmp-{os.getpid()}")
        tmp.write_text(json.dumps(rep, indent=2), encoding="utf-8")
        os.replace(tmp, path)   # atomar
        LOG.warning("PROBE: Report geschrieben: %s", path)
        return True
    except OSError as exc:
        LOG.error("PROBE: Report NICHT geschrieben (%s): %s", path, exc)
        try:
            tmp.unlink(missing_ok=True)
        except (OSError, UnboundLocalError):
            pass
        STATE.update(result_before_report_error=STATE["result"], result="PROBE_REPORT_ERROR",
                     code=CODES["PROBE_REPORT_ERROR"], reason=f"Report nicht schreibbar: {exc}")
        return False


def _result(kind: str, reason: str, lines: list[str], catalog=None) -> None:
    """Erst Report schreiben, dann das ENDGUELTIGE Ergebnis ausgeben (fachlich vs. technisch getrennt)."""
    if _done.is_set():
        return
    STATE.update(result=kind, code=CODES[kind], reason=reason)
    for line in lines:
        LOG.info("PROBE-DETAIL: %s", line)
    ok = write_report(catalog)
    if ok:
        LOG.warning("PROBE-ERGEBNIS: %s (Exit-Code %d)", kind, CODES[kind])
        for line in lines:
            LOG.warning("PROBE-ERGEBNIS: %s", line)
    else:
        LOG.warning("PROBE-ERGEBNIS: Technischer Status: PROBE_REPORT_ERROR (Exit-Code %d)", CODES["PROBE_REPORT_ERROR"])
        LOG.warning("PROBE-ERGEBNIS: Urspruengliches Pruefergebnis: %s", kind)
        for line in lines:
            LOG.warning("PROBE-ERGEBNIS:   %s", line)
        LOG.warning("PROBE-ERGEBNIS: Der Ergebnisbericht konnte nicht gespeichert werden. Das Pruefergebnis steht nur in diesem Log.")
    _done.set()
    threading.Timer(2.0, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()


def _ok_or_mismatch(reason: str, lines: list[str], catalog) -> None:
    mm = STATE["version_mismatches"]
    if mm:
        _result("PROBE_INCONCLUSIVE", f"{reason}, aber {len(mm)} Versionsabweichung(en)",
                [f"Alle angeforderten Title-IDs waren vorhanden, bei {len(mm)} aber in anderer Version "
                 "(Upstream liefert dann die vorhandene Version).",
                 *[f"  {_h(t)}: angefordert v0x{rv:08x}, im Paket v0x{pv:08x}" for t, rv, pv, _ty in mm[:10]],
                 "Ob die Konsole das akzeptiert, ist ungeklaert -> Ergebnis UNKLAR, keine Freigabe."], catalog)
    else:
        _result("PROBE_OK", reason, lines, catalog)


OK_LINES = [
    "Alle waehrend dieser Sitzung angeforderten Metadaten waren im Paket vorhanden.",
    "Keine fehlenden Pakete festgestellt.",
    "Die vollstaendige Installation wurde nicht getestet. Das Ergebnis ist keine Garantie fuer ein erfolgreiches Firmware-Update.",
]


def probe_nim_client(conn: socket.socket, addr: tuple[str, int], catalog, dry_run: bool = False) -> None:  # noqa: ARG001
    LOG.warning("PROBE: nim-Client verbunden %s:%d - nur Metadaten, es wird keine Firmware-Datei uebertragen", addr[0], addr[1])
    req = STATE["requested"]
    try:
        while True:
            raw = _recv_exact(conn, DELIVERY_HEADER_STRUCT.size)
            if raw is None:
                _result("PROBE_INCONCLUSIVE", "Client hat getrennt",
                        [f"Switch 2 hat nach {len(req)} Metas getrennt, ohne dass etwas fehlte und vor dem Firmware-Download."], catalog)
                return
            magic, msg_id, _pad, meta_size, _data_size = DELIVERY_HEADER_STRUCT.unpack(raw)
            if magic != DELIVERY_MAGIC_REQUEST:
                raise ValueError(f"Invalid delivery magic 0x{magic:08x}")
            if meta_size > 0:
                _recv_exact(conn, meta_size)

            if msg_id == MSG_EXIT:
                _result("PROBE_INCONCLUSIVE", "Client hat Exit gesendet",
                        [f"Switch 2 hat die Sitzung nach {len(req)} Metas beendet."], catalog)
                return

            if msg_id == MSG_GET_META_PACKAGED_CONTENT_INFO:
                tid, ver, mtype, _it = META_KEY_STRUCT.unpack(_recv_exact(conn, META_KEY_STRUCT.size))
                req.append((tid, ver, mtype))
                me = catalog.metas_by_key.get((tid, ver, mtype))
                if me is None:
                    m = catalog.metas_by_id_type.get((tid, mtype), [])
                    me = m[0] if len(m) == 1 else None
                    if me is not None:
                        # Upstream-Fallback (gleiche Title-ID + Typ, andere Version) beibehalten, aber dokumentieren.
                        STATE["version_mismatches"].append((tid, ver, me.version, mtype))
                        LOG.warning("PROBE: Versionsabweichung %s: angefordert v0x%08x, im Paket v0x%08x (Upstream-Fallback)",
                                    _h(tid), ver, me.version)
                if me is None:
                    STATE["missing"].append((tid, ver, mtype))
                    STATE["stop_point"] = "missing_meta"
                    lines = [
                        f"Angeforderte Meta {_h(tid)} v0x{ver:08x} type={mtype} ist im Firmware-Paket NICHT vorhanden "
                        f"(nach {len(req) - 1} vorhandenen Metas).",
                        "Ein Paket, das diese Meta enthaelt, wird fuer diese Konsole benoetigt.",
                    ]
                    if tid == 0x040000000000084E:
                        lines.append("Im GBAtemp-Thread wurde genau diese Meta im Zusammenhang mit zusaetzlichen "
                                     "Sprachausgabe-Paketen (Variation 12) und Fehler 2211-0516 beobachtet.")
                    lines.append("Es wurde keine Firmware-Datei uebertragen, nur Metadaten. MODE=serve mit diesem Paket nicht starten.")
                    _result("PROBE_MISSING_META", f"Meta {_h(tid)} fehlt", lines, catalog)
                    return
                payload = me.to_packaged_content_info()
                _send_reply_header(conn, MSG_GET_META_PACKAGED_CONTENT_INFO, len(payload))
                conn.sendall(payload)
                LOG.info("PROBE: Meta %d %s angefordert v0x%08x -> geliefert v0x%08x", len(req), _h(tid), ver, me.version)

            elif msg_id == MSG_GET_CONTENT:
                cid, _flag = GET_CONTENT_ARG_STRUCT.unpack(_recv_exact(conn, GET_CONTENT_ARG_STRUCT.size))
                fe = catalog.files_by_id.get(cid)
                if fe is None:
                    STATE["stop_point"] = "missing_content"
                    _result("PROBE_MISSING_CONTENT", f"Content {cid.hex()} fehlt",
                            [f"Angeforderter Content {cid.hex()} ist im Paket NICHT vorhanden -> Paket unvollstaendig.",
                             "Es wurde keine Firmware-Datei uebertragen."], catalog)
                    return
                if not fe.path.name.endswith(".cnmt.nca"):
                    STATE["stop_point"] = "first_content"
                    if not req:
                        _result("PROBE_INCONCLUSIVE", "Firmware-Datei ohne vorherige Meta-Anfragen angefordert",
                                ["Switch 2 verlangte eine Firmware-Datei, ohne vorher Metas anzufordern - keine Aussage moeglich. Nicht gesendet."],
                                catalog)
                        return
                    _ok_or_mismatch("Switch 2 verlangt die erste Firmware-Datei",
                            [f"{len(req)} Metas angefordert, alle vorhanden. Gestoppt VOR der ersten Firmware-Datei ({fe.path.name})."]
                            + OK_LINES, catalog)
                    return
                _send_reply_header(conn, MSG_GET_CONTENT, fe.size)
                with fe.path.open("rb") as f:
                    while chunk := f.read(CHUNK_SIZE):
                        conn.sendall(chunk)
                STATE["meta_ncas"] += 1
                LOG.info("PROBE: Meta-NCA %d %s (%d Bytes)", STATE["meta_ncas"], fe.path.name, fe.size)

            elif msg_id == MSG_UPDATE_PROGRESS:
                (total,) = struct.unpack("<q", _recv_exact(conn, 8))
                STATE["stop_point"] = "update_progress"
                if not req:
                    _result("PROBE_INCONCLUSIVE", "UpdateProgress ohne Meta-Anfragen",
                            ["Switch 2 meldete die Update-Groesse, ohne vorher Metas anzufordern - keine Aussage moeglich."], catalog)
                    return
                _ok_or_mismatch("UpdateProgress erreicht",
                        [f"{len(req)} Metas angefordert, alle vorhanden. Gestoppt bei UpdateProgress "
                         f"({total / 1048576:.1f} MB), VOR der ersten Firmware-Datei."] + OK_LINES, catalog)
                return
            else:
                raise ValueError(f"Unsupported delivery message id={msg_id}")
    except Exception as exc:  # noqa: BLE001
        LOG.error("PROBE: nim-Sitzungsfehler (%s:%d): %s", addr[0], addr[1], exc)
        _result("PROBE_SESSION_ERROR", f"Sitzungsfehler: {exc}", [f"Sitzungsfehler: {exc}"], catalog)
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main(argv: list[str]) -> int:
    global FW_DIR
    if "--fw-dir" in argv:
        i = argv.index("--fw-dir")
        FW_DIR = argv[i + 1] if i + 1 < len(argv) else ""
    nx2_ldn_server.handle_nim_client = probe_nim_client
    rc = nx2_ldn_server.main(argv)
    if STATE["code"] is None:
        STATE.update(result="PROBE_INCONCLUSIVE", code=CODES["PROBE_INCONCLUSIVE"],
                     reason="Server beendet ohne Sitzung" if rc == 0 else f"Server-Fehler rc={rc}")
        write_report()
    return STATE["code"]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
