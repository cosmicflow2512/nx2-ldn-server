#!/usr/bin/env python3
"""Build a synthetic Switch 2 firmware folder in the real on-disk format.

Same layout the upstream loader and validate_fw.py read:
  <cid>.cnmt      CNMT header (0x20) + content records (56 B) + meta records (16 B)
  <cid>.cnmt.nca  meta NCA, cid = sha256(file)[:16]
  <cid>.nca       content NCA, cid = sha256(file)[:16]

Usage: mkfw.py <dir> [--titles N] [--with 0x...] [--list-absent 0x...]
                     [--drop-content K] [--drop-meta-nca K] [--orphan] [--bad-size K]
"""
from __future__ import annotations

import argparse
import hashlib
import os
import struct
from pathlib import Path

HDR = struct.Struct("<QIBBHHHBB")
SYSUP_TID = 0x0400000000000816
SYSUP_VER = 0x5C01753C


def write_nca(d: Path, data: bytes, suffix: str) -> bytes:
    cid = hashlib.sha256(data).digest()[:16]
    (d / f"{cid.hex()}{suffix}").write_bytes(data)
    return cid


def cnmt(tid: int, ver: int, mtype: int, contents: list[tuple[bytes, bytes, int]], metas: list[tuple[int, int, int]], declare_extra: int = 0) -> bytes:
    raw = bytearray(HDR.pack(tid, ver, mtype, 0, 0, len(contents), len(metas) + declare_extra, 0, 0))
    raw += bytes(0x20 - len(raw))
    for sha, cid, size in contents:
        raw += sha + cid + size.to_bytes(6, "little") + bytes([0, 1])   # attr, type(Program)
    for mt, mv, mty in metas:
        raw += struct.pack("<QIBB2x", mt, mv, mty, 0)
    return bytes(raw)


def build(d: Path, titles: int, extra: list[int], listed_absent: list[int], drop_content: int,
          drop_meta_nca: int, orphan: bool, bad_size: int, truncate_meta: int = 0) -> None:
    d.mkdir(parents=True, exist_ok=True)
    subs = [0x0100000000000800 + i for i in range(titles)] + extra
    listed = []
    for i, tid in enumerate(subs):
        data = os.urandom(512 + i)
        sha = hashlib.sha256(data).digest()
        cid = sha[:16]
        if i != drop_content:
            (d / f"{cid.hex()}.nca").write_bytes(data)
        size = len(data) + (1 if i == bad_size else 0)
        meta_nca = os.urandom(256) + tid.to_bytes(8, "little")
        mcid = write_nca(d, meta_nca, ".cnmt.nca")
        if i == drop_meta_nca:
            (d / f"{mcid.hex()}.cnmt.nca").unlink()
        (d / f"{mcid.hex()}.cnmt").write_bytes(cnmt(tid, SYSUP_VER, 1, [(sha, cid, size)], []))
        listed.append((tid, SYSUP_VER, 1))
    listed += [(t, SYSUP_VER, 1) for t in listed_absent]
    sys_nca = os.urandom(256)
    scid = write_nca(d, sys_nca, ".cnmt.nca")
    if truncate_meta:
        listed = []   # Tabelle leer, Header deklariert aber Eintraege
    (d / f"{scid.hex()}.cnmt").write_bytes(cnmt(SYSUP_TID, SYSUP_VER, 3, [], listed, declare_extra=truncate_meta))
    if orphan:
        write_nca(d, os.urandom(300), ".nca")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("dir")
    p.add_argument("--titles", type=int, default=4)
    p.add_argument("--with", dest="extra", action="append", default=[])
    p.add_argument("--list-absent", action="append", default=[])
    p.add_argument("--drop-content", type=int, default=-1)
    p.add_argument("--drop-meta-nca", type=int, default=-1)
    p.add_argument("--orphan", action="store_true")
    p.add_argument("--bad-size", type=int, default=-1)
    p.add_argument("--truncate-meta", type=int, default=0, help="SystemUpdate deklariert N Sub-Metas ohne Eintraege")
    a = p.parse_args()
    build(Path(a.dir), a.titles, [int(x, 16) for x in a.extra], [int(x, 16) for x in a.list_absent],
          a.drop_content, a.drop_meta_nca, a.orphan, a.bad_size, a.truncate_meta)


if __name__ == "__main__":
    main()
