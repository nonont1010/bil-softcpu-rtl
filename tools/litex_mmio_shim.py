#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
"""
litex_server -> bil MMIO link shim.

Serves the 8-byte QEMU bridge protocol (tb/mmio_server_main.cpp; client = bilkrnl
softcpu/qemu/bil_mmio_link.c, i.e. `-device bil-softcpu,backend=HOST:PORT`) and forwards every
word access to a device behind a running `litex_server` (LiteX Etherbone-over-TCP), using LiteX's
own `RemoteClient`.

    litex_server --uart --uart-port /dev/ttyUSB0 &        # real board (UARTBone), or --udp ...
    python3 tools/litex_mmio_shim.py --litex localhost:1234 --base 0x80000000 --port 0
    qemu-system-aarch64 ... -device bil-softcpu,backend=127.0.0.1:<PORT>

Request : u8 op | u8 rsvd | u16 addr | u32 data   (LE)  op 1 READ, 2 WRITE, 3 RESET, 4 BYE
Response: u8 status | u8 idle | u16 rsvd | u32 data (LE) status 0 OK, 1 BUS_ERR, 2 BAD_REQ

Differences from the Verilator server (documented, not hidden):
  * RESET cannot power-cycle a board over the bus. It writes CMD=RESET_ZEROIZE and returns; a
    pristine IDLE device needs `--soc-reset ADDR[:VAL]` (a write that resets the SoC, e.g. the
    LiteX ctrl_reset CSR) -- if given it is written first and the device is re-probed (MAGIC).
  * Etherbone has no error channel, so a faulting bus access cannot come back as BUS_ERR. A
    transport failure or timeout is reported as BUS_ERR and the connection is dropped (never
    a silent 0, which RemoteClient would otherwise return on timeout).
  * `idle` is refreshed from STATUS after every CMD write (STATUS != RUNNING).
  * Only 127.0.0.1 by default; no authentication (same as the Verilator server).
Needs `pip install litex` (RemoteClient only). No board claim: see docs/litex-shim.md.
"""
import argparse
import socket
import struct
import sys

OP_READ, OP_WRITE, OP_RESET, OP_BYE = 1, 2, 3, 4
ST_OK, ST_BUS_ERR, ST_BAD_REQ = 0, 1, 2
OFF_MAGIC, OFF_STATUS, OFF_CMD = 0x0000, 0x000C, 0x0010
CMD_RESET_ZEROIZE, STATUS_RUNNING = 5, 3
MAGIC = {0x314C4942: "BIL1", 0x324C4942: "BIL2"}
WIN = 0x10000


class LinkError(Exception):
    pass


def make_client(host, port, base, timeout):
    from litex.tools.litex_client import RemoteClient
    from litex.tools.remote.etherbone import (EtherbonePacket, EtherboneRecord, EtherboneReads)

    class StrictClient(RemoteClient):
        """RemoteClient.read() returns 0 on timeout/EOF; a device read must not. Raise instead."""
        def strict_read(self, addr):
            record = EtherboneRecord(4)
            record.reads = EtherboneReads(addr_size=4, addrs=[self.base_address + addr])
            record.rcount = len(record.reads)
            pkt = EtherbonePacket(self.csr_bus_address_width)
            pkt.records = [record]
            pkt.encode()
            self.send_packet(self.socket, pkt)
            resp = self.receive_packet(self.socket, 4)
            if resp == 0:
                raise LinkError("litex_server timeout/EOF reading 0x%x" % addr)
            p = EtherbonePacket(addr_width=self.csr_bus_address_width, init=resp)
            p.decode()
            return p.records.pop().writes.get_datas()[0]

    c = StrictClient(host=host, port=port, base_address=base, csr_csv=None)
    c.open()
    c.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)  # writes are unacked: avoid Nagle stalls
    c.socket.settimeout(timeout)   # RUN blocks the bus for the whole program; default 2 s is too short
    return c


class Device:
    def __init__(self, client, soc_reset=None):
        self.c, self.soc_reset, self.idle = client, soc_reset, 1

    def read(self, a):
        try:
            return self.c.strict_read(a) & 0xFFFFFFFF
        except (OSError, LinkError) as e:
            raise LinkError(str(e))

    def write(self, a, v):
        try:
            self.c.write(a, v & 0xFFFFFFFF)
        except OSError as e:
            raise LinkError(str(e))
        if a == OFF_CMD:
            self.idle = int(self.read(OFF_STATUS) != STATUS_RUNNING)

    def reset(self):
        if self.soc_reset:
            self.c.write(self.soc_reset[0], self.soc_reset[1])
            if self.read(OFF_MAGIC) not in MAGIC:
                raise LinkError("device did not come back after SoC reset")
        self.write(OFF_CMD, CMD_RESET_ZEROIZE)


def recv_exact(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            return None
        b += c
    return b


def serve_conn(conn, dev, log):
    dev.idle = 1
    while True:
        req = recv_exact(conn, 8)
        if req is None:
            return
        op, _, addr, data = struct.unpack("<BBHI", req)
        st, val = ST_OK, 0
        try:
            if op == OP_BYE:
                return
            elif op in (OP_READ, OP_WRITE):
                if addr & 3 or addr >= WIN:
                    st = ST_BAD_REQ
                elif op == OP_READ:
                    val = dev.read(addr)
                else:
                    dev.write(addr, data)
            elif op == OP_RESET:
                dev.reset()
            else:
                st = ST_BAD_REQ
        except LinkError as e:
            log("link error: %s (dropping connection)" % e)
            conn.sendall(struct.pack("<BBHI", ST_BUS_ERR, dev.idle, 0, 0))
            return
        conn.sendall(struct.pack("<BBHI", st, dev.idle, 0, val))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--litex", default="localhost:1234", help="litex_server host:port")
    ap.add_argument("--base", type=lambda x: int(x, 0), default=0x80000000, help="device base on the SoC bus")
    ap.add_argument("--port", type=int, default=0, help="listen port (0 = ephemeral; prints 'PORT n')")
    ap.add_argument("--timeout", type=float, default=120.0, help="seconds to wait on one bus access (RUN blocks)")
    ap.add_argument("--soc-reset", help="ADDR[:VAL] absolute bus write that resets the SoC on RESET")
    ap.add_argument("--once", action="store_true", help="exit after one connection")
    a = ap.parse_args()
    host, _, port = a.litex.rpartition(":")
    sr = None
    if a.soc_reset:
        x, _, v = a.soc_reset.partition(":")
        sr = (int(x, 0), int(v, 0) if v else 1)
    try:
        client = make_client(host or "localhost", int(port), a.base, a.timeout)
    except OSError as e:
        sys.exit("shim: cannot connect to litex_server at %s: %s" % (a.litex, e))
    dev = Device(client, sr)
    try:
        m = dev.read(OFF_MAGIC)
    except LinkError as e:
        sys.exit("shim: cannot read the device through litex_server at %s: %s" % (a.litex, e))
    if m not in MAGIC:
        sys.exit("shim: no BIL device at 0x%08x (MAGIC=0x%08x)" % (a.base, m))
    print("shim: %s at 0x%08x" % (MAGIC[m], a.base), file=sys.stderr, flush=True)
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", a.port))
    srv.listen(1)
    print("PORT %d" % srv.getsockname()[1], flush=True)
    while True:
        conn, _ = srv.accept()
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with conn:
            dev.reset()   # each connection starts clean (a fresh QEMU boot), like the Verilator server
            serve_conn(conn, dev, lambda s: print("shim:", s, file=sys.stderr, flush=True))
        if a.once:
            return


if __name__ == "__main__":
    main()
