#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
"""
Stand-in for a board: LiteX's real RemoteServer (the code `litex_server` runs) with a comm
backend that forwards to the Verilator MMIO server (tb/mmio_server_main.cpp). Lets the shim and
LiteX's real Etherbone client/server stack be exercised with no hardware:

    sim/build-mmio/Vtb_wb_top --port 5555 &
    python3 tools/litex_server_sim.py --mmio 127.0.0.1:5555 --bind-port 1234 --base 0x80000000
"""
import argparse
import socket
import struct
import sys
import time


class CommMmio:
    """litex comm: open/close/read/write at absolute bus addresses; window = [base, base+64K)."""
    def __init__(self, hostport, base):
        h, _, p = hostport.rpartition(":")
        self.h, self.p, self.base = h, int(p), base

    def open(self):
        self.s = socket.create_connection((self.h, self.p))
        self.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    def close(self):
        self.s.close()

    def _rpc(self, op, addr, data):
        self.s.sendall(struct.pack("<BBHI", op, 0, addr, data))
        b = b""
        while len(b) < 8:
            c = self.s.recv(8 - len(b))
            if not c:
                raise ConnectionError("mmio server closed")
            b += c
        st, _, _, val = struct.unpack("<BBHI", b)
        return st, val

    def _off(self, a):
        o = a - self.base
        return o if 0 <= o < 0x10000 else None   # unmapped: reads 0xFFFFFFFF, writes dropped (like an idle bus)

    def read(self, addr, length=1, burst="incr"):
        out = []
        for i in range(length):
            o = self._off(addr + (4 * i if burst == "incr" else 0))
            out.append(0xFFFFFFFF if o is None else self._rpc(1, o, 0)[1])
        return out

    def write(self, addr, datas):
        for i, d in enumerate(datas):
            o = self._off(addr + 4 * i)
            if o is not None:
                self._rpc(2, o, d)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mmio", required=True)
    ap.add_argument("--base", type=lambda x: int(x, 0), default=0x80000000)
    ap.add_argument("--bind-port", type=int, default=0)
    a = ap.parse_args()
    from litex.tools.litex_server import RemoteServer
    srv = RemoteServer(CommMmio(a.mmio, a.base), "127.0.0.1", a.bind_port)
    srv.open()
    srv.start(1)
    print("LITEX_PORT %d" % srv.socket.getsockname()[1], flush=True)
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
