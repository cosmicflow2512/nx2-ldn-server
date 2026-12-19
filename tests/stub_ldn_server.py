"""Test stub for app/nx2_ldn_server.py (used only by tests/run_tests.sh).

--self-test     -> exit $STUB_SELFTEST_RC (default 0)
--detect-iface  -> prints wlan0
otherwise       -> "LDN AP LIVE", then, if $PROBE_SCENARIO is set, plays a fake
                   Switch 2 nim session against the module-level handle_nim_client
                   (which MODE=probe replaces), then waits for SIGTERM and returns 0.
Scenario: JSON list of ["meta", "<tid hex>", ver, type] | ["content", "<cid hex>"]
                       | ["content_first_real"] | ["content_first_meta"] | ["progress", n] | ["close"]
"""
from __future__ import annotations

import json
import os
import signal
import socket
import struct
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nx2_pc_server import (  # noqa: E402
    DELIVERY_HEADER_STRUCT, DELIVERY_MAGIC_REQUEST, GET_CONTENT_ARG_STRUCT, META_KEY_STRUCT,
    MSG_GET_CONTENT, MSG_GET_META_PACKAGED_CONTENT_INFO, MSG_UPDATE_PROGRESS, load_firmware_catalog,
)


def parse_args(argv=None):  # echter Upstream-Parser (fuer args_guard.py)
    from nx2_ldn_server_upstream import parse_args as _pa
    return _pa(argv)


def handle_nim_client(conn, addr, catalog, dry_run=False):  # replaced by nx2_probe
    print("stub: upstream handler called (serve)", flush=True)


def _hdr(msg: int, size: int) -> bytes:
    return DELIVERY_HEADER_STRUCT.pack(DELIVERY_MAGIC_REQUEST, msg, 0, 0, size)


def _client(sock: socket.socket, steps: list, catalog) -> None:
    real = sorted(c for c, fe in catalog.files_by_id.items() if not fe.path.name.endswith(".cnmt.nca"))
    meta = sorted(c for c, fe in catalog.files_by_id.items() if fe.path.name.endswith(".cnmt.nca"))
    sock.settimeout(5)
    try:
        for st in steps:
            k = st[0]
            if k == "meta":
                sock.sendall(_hdr(MSG_GET_META_PACKAGED_CONTENT_INFO, 16) + META_KEY_STRUCT.pack(int(st[1], 16), st[2], st[3], 0))
            elif k == "content_first_meta":
                sock.sendall(_hdr(MSG_GET_CONTENT, 24) + GET_CONTENT_ARG_STRUCT.pack(meta[0], 0))
            elif k == "content_first_real":
                sock.sendall(_hdr(MSG_GET_CONTENT, 24) + GET_CONTENT_ARG_STRUCT.pack(real[0], 0))
            elif k == "content":
                sock.sendall(_hdr(MSG_GET_CONTENT, 24) + GET_CONTENT_ARG_STRUCT.pack(bytes.fromhex(st[1]), 0))
            elif k == "progress":
                sock.sendall(_hdr(MSG_UPDATE_PROGRESS, 8) + struct.pack("<q", st[1]))
            elif k == "garbage":
                sock.sendall(b"\x00" * DELIVERY_HEADER_STRUCT.size)
            elif k == "close":
                sock.shutdown(socket.SHUT_WR)
            time.sleep(0.05)
        total = 0
        while True:
            d = sock.recv(65536)
            if not d:
                break
            total += len(d)
        print(f"stub client: received {total} bytes", flush=True)
        Path(os.environ.get("STUB_RX", "/tmp/stub_rx")).write_text(str(total))
    except OSError:
        pass


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if "--self-test" in argv:
        rc = int(os.environ.get("STUB_SELFTEST_RC", "0"))
        if os.environ.get("STUB_SELFTEST_SILENT") != "1":
            print("[PASS] stub self-test" if rc == 0 else "[FAIL] stub self-test", flush=True)
        return rc
    if "--detect-iface" in argv:
        print("wlan0")
        return 0
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    print("stub argv: " + " ".join(argv), flush=True)
    print("LDN AP LIVE! (stub)", flush=True)
    if os.environ.get("STUB_SELF_KILL") == "1":
        os.kill(os.getpid(), signal.SIGKILL)
    scen = os.environ.get("PROBE_SCENARIO")
    if scen:
        fw = argv[argv.index("--fw-dir") + 1]
        catalog = load_firmware_catalog(Path(fw), verify_sha256=False)
        a, b = socket.socketpair()
        threading.Thread(target=_client, args=(b, json.loads(scen), catalog), daemon=True).start()
        mod = sys.modules[__name__]
        mod.handle_nim_client(a, ("169.254.0.2", 50000), catalog)
        if os.environ.get("STUB_KILL_AFTER_RESULT") == "1":   # Ergebnis steht, Prozess stirbt vor sauberem Ende
            os.kill(os.getpid(), signal.SIGKILL)
    while not stop.is_set():
        stop.wait(0.2)
    print("stub server: SIGTERM -> cleanup", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
