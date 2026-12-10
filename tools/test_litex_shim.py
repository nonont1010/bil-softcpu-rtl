#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
"""
Self-test of tools/litex_mmio_shim.py against LiteX's real client/server code, no board:
Verilator MMIO server <- litex_server_sim (litex RemoteServer) <- shim (litex RemoteClient).
Checks protocol behaviour and the failure modes (hung/dead board => BUS_ERR, never a silent 0).
Usage: <python-with-litex> tools/test_litex_shim.py [path/to/Vtb_wb_top]
"""
import os, signal, socket, struct, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRV = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "sim", "build-mmio", "Vtb_wb_top")
procs, fails = [], 0


def spawn(argv, key, err=subprocess.DEVNULL):
    p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=err, text=True)
    procs.append(p)
    for line in p.stdout:
        if line.startswith(key):
            return p, line.split()[1]
    raise SystemExit("did not get %s from %s" % (key, argv))


def check(ok, msg):
    global fails
    print(("ok   " if ok else "FAIL ") + msg)
    fails += 0 if ok else 1


def rpc(s, op, a, d=0):
    s.sendall(struct.pack("<BBHI", op, 0, a, d))
    b = b""
    while len(b) < 8:
        c = s.recv(8 - len(b))
        if not c:
            return None
        b += c
    return struct.unpack("<BBHI", b)


try:
    sp, mport = spawn([SRV], "PORT")
    _, lport = spawn([sys.executable, os.path.join(HERE, "litex_server_sim.py"), "--mmio", "127.0.0.1:" + mport], "LITEX_PORT")
    # wrong base / dead litex_server: clean refusal, not a traceback
    r = subprocess.run([sys.executable, os.path.join(HERE, "litex_mmio_shim.py"), "--litex", "127.0.0.1:" + lport,
                        "--base", "0x90000000"], capture_output=True, text=True)
    check(r.returncode != 0 and "no BIL device" in r.stderr and "Traceback" not in r.stderr, "wrong base refused cleanly")
    r = subprocess.run([sys.executable, os.path.join(HERE, "litex_mmio_shim.py"), "--litex", "127.0.0.1:1"],
                       capture_output=True, text=True)
    check(r.returncode != 0 and "cannot connect" in r.stderr and "Traceback" not in r.stderr, "no litex_server refused cleanly")

    shim, port = spawn([sys.executable, os.path.join(HERE, "litex_mmio_shim.py"), "--litex", "127.0.0.1:" + lport,
                        "--timeout", "1"], "PORT")
    s = socket.create_connection(("127.0.0.1", int(port)))
    s.settimeout(10)
    check(rpc(s, 1, 0)[0::3] == (0, 0x314C4942), "MAGIC read through the LiteX stack")
    check(rpc(s, 1, 2)[0] == 2, "misaligned read -> BAD_REQ")
    check(rpc(s, 9, 0)[0] == 2, "unknown op -> BAD_REQ")
    check(rpc(s, 2, 0x10, 5)[0] == 0 and rpc(s, 1, 0x0C)[3] == 0, "CMD write (RESET_ZEROIZE from idle) leaves STATUS idle")
    check(rpc(s, 3, 0)[0] == 0, "RESET op OK")
    os.kill(sp.pid, signal.SIGSTOP)           # board hangs: litex_server never answers
    r = rpc(s, 1, 0)
    check(r is not None and r[0] == 1 and r[3] == 0, "hung board -> BUS_ERR (not a silent 0)")
    check(s.recv(1) == b"", "connection dropped after a link error")
    os.kill(sp.pid, signal.SIGCONT)
finally:
    for p in procs:
        try:
            p.kill()
        except Exception:
            pass
print("LITEX SHIM TEST %s" % ("FAILED (%d)" % fails if fails else "OK"))
sys.exit(1 if fails else 0)
