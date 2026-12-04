#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
#
# LiteX SoC with a VexRiscv (minimal, rv32i, no caches) guest CPU for Verilator: the same
# SoftISA / BilISA Wishbone slaves and addresses as soc/litex_bil_sim.py, plus a 4 KiB boot ROM
# (firmware baked into the ROM init), 4 KiB SRAM and a tiny sim mailbox the guest reports through.
# No BIOS, no Linux, no board, no UART.
#
#   0x0000_0000  4 KiB   rom        (firmware, reset vector; --rom-size, 32 KiB for vex-chamber-fw)
#   0x1000_0000  4 KiB   sram       (stack; --sram-size, 8 KiB for vex-chamber-fw)
#   0x8000_0000  64 KiB  bil_soft   (SoftISA, MAGIC 'BIL1')   MAX_PAGES=2 here
#   0x8001_0000  64 KiB  bil_bilisa (BilISA,  MAGIC 'BIL2')
#   0x9000_0000  4 KiB   mailbox    (sim-only result port; see mbox_* pads)
#
#   python3 soc/litex_bil_vex.py --firmware fw.bin --build-dir sim/build-litex-vex/gen
#
# Writes <build-dir>/litex_bil_vex_soc.v (+ ROM init file, cwd-relative) and sources.txt.
# `make -C sim litex-vex-magic` / `litex-vex-chamber` build the firmware, this SoC, and run it
# in Verilator.

import argparse
import os
import struct
import types
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from migen import Signal, ClockDomain, Module, If, Case
from litex.build.generic_platform import Pins, Subsignal, GenericPlatform
from litex.gen import LiteXModule
from litex.soc.integration.soc import SoCRegion
from litex.soc.integration.soc_core import SoCCore
from litex.soc.interconnect import wishbone

from bil_litex import BilSoftISA, BilBilISA

ROM_SIZE    = 0x1000
SRAM_SIZE   = 0x1000
SOFT_BASE   = 0x8000_0000
BILISA_BASE = 0x8001_0000
MBOX_BASE   = 0x9000_0000
WIN         = 0x1_0000

_io = [
    ("sys_clk", 0, Pins(1)),
    ("sys_rst", 0, Pins(1)),
    # Sim mailbox: latched by guest writes, observed/driven by the C++ harness.
    ("mbox", 0,
        Subsignal("done",   Pins(1)),
        Subsignal("result", Pins(32)),
        Subsignal("soft",   Pins(32)),   # value the guest read at 0x8000_0000
        Subsignal("bil",    Pins(32)),   # value the guest read at 0x8001_0000
        Subsignal("mode",   Pins(32)),   # harness -> guest (guest reads at +0xC)
        Subsignal("log_valid", Pins(1)),  # one-cycle pulse per guest write to +0x10
        Subsignal("log_data",  Pins(32)),
    ),
    ("bilisa_irq",  0, Pins(1)),
    ("bilisa_idle", 0, Pins(1)),
    ("soft_idle",   0, Pins(1)),
]


class SimPlat(GenericPlatform):
    def __init__(self):
        GenericPlatform.__init__(self, "sim", _io)

    def build(self, *a, **k):  # not used; we only emit Verilog
        raise NotImplementedError


class CRG(Module):
    def __init__(self, platform):
        self.clock_domains.cd_sys = ClockDomain("sys")
        self.comb += [
            self.cd_sys.clk.eq(platform.request("sys_clk")),
            self.cd_sys.rst.eq(platform.request("sys_rst")),
        ]


class SimMailbox(LiteXModule):
    """Word-addressed Wishbone slave: +0 RESULT (write sets done), +4 SOFT, +8 BIL, +C MODE (ro),
    +0x10 LOG (write-only stream: each write pulses log_valid with log_data for one clock)."""
    def __init__(self, pads):
        self.bus = bus = wishbone.Interface(data_width=32, address_width=16, addressing="word")
        done   = Signal()
        result = Signal(32)
        soft   = Signal(32)
        bil    = Signal(32)
        log_valid = Signal()
        log_data  = Signal(32)
        sel    = bus.adr[:3]
        self.sync += [
            bus.ack.eq(bus.cyc & bus.stb & ~bus.ack),
            log_valid.eq(0),
            If(bus.cyc & bus.stb & bus.we & ~bus.ack,
                Case(sel, {
                    0: [result.eq(bus.dat_w), done.eq(1)],
                    1: soft.eq(bus.dat_w),
                    2: bil.eq(bus.dat_w),
                    4: [log_valid.eq(1), log_data.eq(bus.dat_w)],
                })),
        ]
        self.comb += [
            Case(sel, {
                0: bus.dat_r.eq(result),
                1: bus.dat_r.eq(soft),
                2: bus.dat_r.eq(bil),
                3: bus.dat_r.eq(pads.mode),
                "default": bus.dat_r.eq(0),
            }),
            pads.done.eq(done), pads.result.eq(result), pads.soft.eq(soft), pads.bil.eq(bil),
            pads.log_valid.eq(log_valid), pads.log_data.eq(log_data),
        ]


class _IrqShim(LiteXModule):
    """Exposes a plain level IRQ in the shape SoC.finalize expects (`.ev.irq`)."""
    def __init__(self, irq):
        self.ev = types.SimpleNamespace(irq=irq)


class BilVexSoC(SoCCore):
    def __init__(self, platform, rom_init, rom_size=ROM_SIZE, sram_size=SRAM_SIZE):
        SoCCore.__init__(self, platform, clk_freq=int(1e6),
                         cpu_type="vexriscv", cpu_variant="minimal",
                         integrated_rom_size=rom_size, integrated_rom_init=rom_init,
                         integrated_sram_size=sram_size,
                         ident="bil-softcpu-rtl LiteX sim SoC (VexRiscv guest)",
                         with_uart=False, with_timer=False, with_ctrl=False,
                         # Same reason as litex_bil_sim.py: no fake-ack bus timeout (MAX_PAGES=2
                         # keeps stalls short; SoftISA RUN/BEGIN/ZEROIZE from the chamber guest
                         # hold the bus until done).
                         bus_timeout=None)
        self.submodules.crg = CRG(platform)

        self.submodules.bil_soft = BilSoftISA(platform, max_pages=2, out_depth=2048)
        self.bus.add_slave("bil_soft", self.bil_soft.bus,
                           SoCRegion(origin=SOFT_BASE, size=WIN, cached=False))
        self.submodules.bil_bilisa = BilBilISA(platform)
        self.bus.add_slave("bil_bilisa", self.bil_bilisa.bus,
                           SoCRegion(origin=BILISA_BASE, size=WIN, cached=False))
        # LiteX requires >=1 IRQ line for a CPU SoC; wired to VexRiscv's external interrupt but
        # the guest never enables interrupts (no trap handler), so it is not exercised.
        self.submodules.bil_irq = _IrqShim(self.bil_bilisa.irq)
        self.irq.add("bil_irq")
        self.submodules.mailbox = SimMailbox(platform.request("mbox"))
        self.bus.add_slave("mailbox", self.mailbox.bus,
                           SoCRegion(origin=MBOX_BASE, size=0x1000, cached=False))
        self.comb += [
            platform.request("bilisa_irq").eq(self.bil_bilisa.irq),
            platform.request("bilisa_idle").eq(self.bil_bilisa.idle),
            platform.request("soft_idle").eq(self.bil_soft.core_idle),
        ]


def load_words(path, rom_size):
    data = open(path, "rb").read()
    if len(data) > rom_size:
        sys.exit("firmware %d bytes > ROM %d" % (len(data), rom_size))
    data += b"\0" * (-len(data) % 4)
    return list(struct.unpack("<%dI" % (len(data) // 4), data))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build-dir", default="sim/build-litex-vex/gen")
    ap.add_argument("--firmware", required=True, help="raw rv32i binary linked at 0x0 (soc/vex-*-fw)")
    ap.add_argument("--rom-size", type=lambda x: int(x, 0), default=ROM_SIZE,
                    help="boot ROM bytes; must match the firmware link.ld (default 0x1000)")
    ap.add_argument("--sram-size", type=lambda x: int(x, 0), default=SRAM_SIZE,
                    help="SRAM bytes; must match the firmware link.ld (default 0x1000)")
    args = ap.parse_args()
    fw = os.path.abspath(args.firmware)
    os.makedirs(args.build_dir, exist_ok=True)
    os.chdir(args.build_dir)          # LiteX drops <name>_mem.init (ROM image) in the cwd

    platform = SimPlat()
    soc = BilVexSoC(platform, load_words(fw, args.rom_size), args.rom_size, args.sram_size)
    v = platform.get_verilog(soc, name="litex_bil_vex_soc")
    v.write("litex_bil_vex_soc.v")
    with open("sources.txt", "w") as f:
        for path, lang, lib in platform.sources:
            f.write(path + "\n")
    print("wrote litex_bil_vex_soc.v (firmware %s, %d bytes)" % (fw, os.path.getsize(fw)))
    print("memory map:")
    for name, r in soc.bus.regions.items():
        print("  %-12s 0x%08x +0x%x" % (name, r.origin, r.size))


if __name__ == "__main__":
    main()
