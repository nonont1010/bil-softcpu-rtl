#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate tb/vectors/*.vec from the bilkrnl PARITY fixtures.

Sources (read-only):
  * classic unit images: encoded here from the code bytes in softcpu/PARITY.md
  * chamber images: `bil1asm assemble tools/bil1asm/examples/<name>.bil1.ir`
  * expected digests: must appear verbatim in softcpu/PARITY.md

A pure-python SoftISA model (port of softcpu/qemu/bil_isa.c) computes the full
result window. Its code/out/artifact digests are asserted against the hex
pinned in PARITY.md, so a vector can only be written if the model agrees with
the 1A oracle numbers in the doc. `mem_high_water` is NOT pinned by PARITY.md;
it comes from the model (and the RTL is checked against it).

Usage:
  tools/gen_vectors.py [--bilkrnl DIR] [--out DIR] [--check]
"""
import argparse
import hashlib
import os
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CAP_COMPUTE, CAP_IO = 1, 2


# --------------------------------------------------------------------------
# BIL1 image + SoftISA model (port of bil_isa.c)
# --------------------------------------------------------------------------
def encode(entry, code, caps, max_cycles, max_out, pages):
    hdr = bytearray(32)
    hdr[0:4] = b"BIL1"
    struct.pack_into("<II", hdr, 4, entry, len(code))
    hdr[12] = caps
    struct.pack_into("<QIH", hdr, 16, max_cycles, max_out, pages)
    return bytes(hdr) + bytes(code)


def decode(img):
    assert img[:4] == b"BIL1"
    entry, clen = struct.unpack_from("<II", img, 4)
    caps = img[12]
    max_cycles, max_out, pages = struct.unpack_from("<QIH", img, 16)
    return entry, img[32:32 + clen], caps, max_cycles, max_out, pages


def run_model(img):
    entry, code, caps, max_cycles, max_out, pages = decode(img)
    mem_bytes = pages * 4096
    mem = bytearray(mem_bytes)
    mem[:len(code)] = code
    pc, acc, cycles, hw = entry, 0, 0, 0
    out = bytearray()

    def fault(disc, payload=0):
        return 2, (disc << 8) | payload

    def rd8():
        nonlocal pc
        if pc >= mem_bytes:
            return None
        v = mem[pc]
        pc += 1
        return v

    def rd16():
        lo = rd8()
        hi = rd8() if lo is not None else None
        return None if hi is None else lo | (hi << 8)

    exit_kind, fdet = 0, 0
    while True:
        cycles = min(cycles + 1, (1 << 64) - 1)
        if cycles > max_cycles:
            exit_kind, fdet = 1, 0
            break
        if caps < CAP_COMPUTE:
            exit_kind, fdet = fault(4)
            break
        op = rd8()
        if op is None:
            exit_kind, fdet = fault(1)
            break
        if 0xE0 <= op <= 0xEF:
            exit_kind, fdet = fault(3, op)
            break
        if op == 0x00:
            exit_kind = 0
            break
        if op == 0x01:
            continue
        if op in (0x02, 0x05, 0x06, 0x0A):
            imm = rd8()
            if imm is None:
                exit_kind, fdet = fault(1)
                break
            if op == 0x02:
                acc = imm
            elif op == 0x05:
                acc = (acc + imm) & 0xFF
            elif op == 0x06:
                acc = (acc - imm) & 0xFF
            else:
                if imm > 2:
                    exit_kind, fdet = fault(0, imm)
                    break
                if imm > caps:
                    exit_kind, fdet = fault(4)
                    break
                caps = imm
            continue
        if op in (0x03, 0x04, 0x07, 0x08):
            a = rd16()
            if a is None:
                exit_kind, fdet = fault(1)
                break
            if op in (0x03, 0x04):
                touched = (a >> 12) + 1
                if touched > pages:
                    exit_kind, fdet = fault(2)
                    break
                hw = max(hw, touched)
                if op == 0x03:
                    acc = mem[a]
                else:
                    mem[a] = acc
            elif op == 0x07 or acc == 0:
                if a >= mem_bytes:
                    exit_kind, fdet = fault(1)
                    break
                pc = a
            continue
        if op == 0x09:
            if caps < CAP_IO:
                exit_kind, fdet = fault(4)
                break
            if len(out) + 1 > max_out:
                exit_kind, fdet = fault(5)
                break
            out.append(acc)
            continue
        exit_kind, fdet = fault(0, op)
        break

    code_d = hashlib.sha256(code).digest()
    out_d = hashlib.sha256(bytes(out)).digest()
    art = hashlib.sha256(
        bytes([exit_kind]) + struct.pack("<QI", cycles, len(out)) + bytes(out) + code_d + out_d
    ).digest()
    return dict(exit_kind=exit_kind, fault_detail=fdet, cycles=cycles, mem_high_water=hw,
                caps_at_exit=caps, out=bytes(out), code_digest=code_d, out_digest=out_d,
                artifact_digest=art)


# --------------------------------------------------------------------------
# Fixture table. cycles/out/exit are transcribed from PARITY.md prose; the
# digests are asserted to appear in PARITY.md.
# --------------------------------------------------------------------------
def unit(name, code, caps, mc, mo, pages=1):
    return dict(name=name, tier="unit", image=encode(0, bytes.fromhex(code), caps, mc, mo, pages))


CLASSIC = [
    # name, code hex, caps, max_cycles, max_out, (exit, fault, cycles, out, caps_at_exit)
    (unit("halt", "024f09024b09020a0900", CAP_IO, 64, 8), (0, 0x0000, 7, b"OK\n", CAP_IO)),
    (unit("budget_exceed", "010100", CAP_COMPUTE, 2, 0), (1, 0x0000, 3, b"", CAP_COMPUTE)),
    (unit("host_escape_e0", "e0", CAP_IO, 8, 0), (2, 0x03E0, 1, b"", CAP_IO)),
    (unit("out_fill_ok", "025809025809025809" + "00", CAP_IO, 10000, 3), (0, 0x0000, 7, b"XXX", CAP_IO)),
    (unit("out_fill_overflow", "025809025809025809" + "00", CAP_IO, 10000, 2),
     (2, 0x0500, 6, b"XX", CAP_IO)),
    (unit("mem_oob", "02ab04001000", CAP_COMPUTE, 16, 0), (2, 0x0200, 2, b"", CAP_COMPUTE)),
]

# (example basename, vector name, expect)
BIL1IR = [
    ("policy_fail", "unit", (0, 0, 21, b"FAIL\n", 1)),
    ("policy_pass", "chamber", (0, 0, 15, b"PASS\n", 1)),
    ("rev4_pass", "chamber", (0, 0, 10, b"!LIB", 1)),
    ("rot4_pass", "chamber", (0, 0, 10, b"IL1B", 1)),
    ("sum4_pass", "chamber", (0, 0, 150, bytes([0x10]), 1)),
    ("cmp4_pass", "chamber", (0, 0, 24, b"\x01", 1)),
    ("lenN_pass", "chamber", (0, 0, 22, b"ABC", 1)),
    ("pack2_pass", "chamber", (0, 0, 178, b"\xab", 1)),
]


def assemble(bilkrnl, name):
    ir = os.path.join(bilkrnl, "tools/bil1asm/examples", name + ".bil1.ir")
    tmp = os.path.join(os.environ.get("TMPDIR", "/tmp"), "bil-softcpu-rtl-%s.bil1" % name)
    env = dict(os.environ)
    env.setdefault("CARGO_TARGET_DIR", os.path.join(os.environ.get("TMPDIR", "/tmp"), "bil1asm-target"))
    subprocess.run(
        ["cargo", "run", "-q", "--locked", "--offline", "--manifest-path",
         os.path.join(bilkrnl, "tools/bil1asm/Cargo.toml"), "--",
         "assemble", ir, "-o", tmp],
        check=True, env=env)
    with open(tmp, "rb") as f:
        return f.read()


def vec_text(v, r, parity_rev):
    lines = [
        "# generated by tools/gen_vectors.py from bilkrnl %s -- do not edit" % parity_rev,
        "name=%s" % v["name"],
        "tier=%s" % v["tier"],
        "image=%s" % v["image"].hex(),
        "exit_kind=%d" % r["exit_kind"],
        "fault_detail=0x%04x" % r["fault_detail"],
        "cycles=%d" % r["cycles"],
        "mem_high_water=%d" % r["mem_high_water"],
        "caps_at_exit=%d" % r["caps_at_exit"],
        "out=%s" % r["out"].hex(),
        "code_digest=%s" % r["code_digest"].hex(),
        "out_digest=%s" % r["out_digest"].hex(),
        "artifact_digest=%s" % r["artifact_digest"].hex(),
    ]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bilkrnl", default=os.environ.get("BILKRNL", os.path.join(ROOT, "..", "bilkrnl")))
    ap.add_argument("--out", default=os.path.join(ROOT, "tb", "vectors"))
    ap.add_argument("--check", action="store_true", help="fail if files differ instead of writing")
    args = ap.parse_args()

    bilkrnl = os.path.abspath(args.bilkrnl)
    parity = open(os.path.join(bilkrnl, "softcpu/PARITY.md")).read()
    rev = subprocess.run(["git", "-C", bilkrnl, "rev-parse", "--short", "HEAD"],
                         capture_output=True, text=True).stdout.strip() or "unknown"

    items = []
    for v, exp in CLASSIC:
        items.append((v, exp))
    for name, tier, exp in BIL1IR:
        items.append((dict(name=name, tier=tier, image=assemble(bilkrnl, name)), exp))

    os.makedirs(args.out, exist_ok=True)
    bad = 0
    for v, (ek, fd, cyc, out, caps) in items:
        r = run_model(v["image"])
        want = dict(exit_kind=ek, fault_detail=fd, cycles=cyc, out=out, caps_at_exit=caps)
        for k, w in want.items():
            if r[k] != w:
                print("MODEL MISMATCH %s %s: model=%r doc=%r" % (v["name"], k, r[k], w), file=sys.stderr)
                bad += 1
        for k in ("code_digest", "out_digest", "artifact_digest"):
            if r[k].hex() not in parity:
                print("DIGEST NOT IN PARITY.md %s %s %s" % (v["name"], k, r[k].hex()), file=sys.stderr)
                bad += 1
    if bad:
        sys.exit(1)

    drift = 0
    for v, _ in items:
        r = run_model(v["image"])
        path = os.path.join(args.out, v["name"] + ".vec")
        text = vec_text(v, r, rev)
        if args.check:
            old = open(path).read() if os.path.exists(path) else ""
            # ignore the provenance comment (rev may move)
            if old.split("\n", 1)[1:] != text.split("\n", 1)[1:]:
                print("DRIFT", path, file=sys.stderr)
                drift += 1
        else:
            with open(path, "w") as f:
                f.write(text)
            print("wrote", path)
    if drift:
        sys.exit(1)


if __name__ == "__main__":
    main()
