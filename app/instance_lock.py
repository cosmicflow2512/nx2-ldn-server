#!/usr/bin/env python3
"""Host-wide single-instance lock (container add-on).

All nx2-ldn-server containers run with --net=host, so they share the host's
network namespace. An abstract Unix socket lives in that namespace, which
makes it a lock that every instance sees, independent of volumes or PIDs,
and that the kernel releases automatically when the holder dies.

Usage: started in the background by entrypoint.sh. Prints "LOCKED" and keeps
the socket until the parent process (the entrypoint) is gone.
Prints "BUSY" and exits 1 if another instance holds the lock,
"ERROR <msg>" and exits 2 on any other failure (e.g. no host network).
"""
from __future__ import annotations

import errno
import os
import socket
import sys
import time

NAME = b"\0nx2-ldn-server.instance-lock"


def main() -> int:
    parent = os.getppid()
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.bind(NAME)
    except OSError as exc:
        if exc.errno == errno.EADDRINUSE:
            print("BUSY", flush=True)
            return 1
        print(f"ERROR {exc}", flush=True)
        return 2
    print("LOCKED", flush=True)
    sys.stdout.close()
    while os.getppid() == parent:
        time.sleep(0.5)
    return 0


if __name__ == "__main__":
    sys.exit(main())
