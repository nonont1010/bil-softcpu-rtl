#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
#
# CPU-less LiteX SoC for Verilator: SoftISA + BilISA as Wishbone slaves behind the LiteX
# bus interconnect, with ONE external Wishbone master exposed as top-level ports
# (`wb_master_*`) for a C++ harness. No VexRiscv, no BIOS, no Linux, no board.
#
#   0x8000_0000  64 KiB  bil_soft   (SoftISA, MAGIC 'BIL1')
#   0x8001_0000  64 KiB  bil_bilisa (BilISA,  MAGIC 'BIL2')
#
#   python3 soc/litex_bil_sim.py --build-dir sim/build-litex/gen
#
# Writes <build-dir>/litex_bil_soc.v and <build-dir>/sources.txt (RTL file list). Requires
# `pip install litex` (tested: litex 2024.12, migen 0.10.0, Python 3.15). Does not run Verilator;
# `make -C sim litex-sim` does.

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from migen import Signal, ClockDomain, Module
from litex.build.generic_platform import Pins, Subsignal
from litex.build.generic_platform import GenericPlatform
from litex.soc.integration.soc import SoCRegion
from litex.soc.integration.soc_core import SoCMini
from litex.soc.interconnect import wishbone

from bil_litex import BilSoftISA, BilBilISA

SOFT_BASE   = 0x8000_0000
BILISA_BASE = 0x8001_0000
WIN         = 0x1_0000

_io = [
    ("sys_clk", 0, Pins(1)),
    ("sys_rst", 0, Pins(1)),
    # External Wishbone master (word address, 30 bits = 32-bit byte address >> 2).
    ("wb_master", 0,
        Subsignal("cyc",   Pins(1)),
        Subsignal("stb",   Pins(1)),
        Subsignal("we",    Pins(1)),
        Subsignal("sel",   Pins(4)),
        Subsignal("adr",   Pins(30)),
        Subsignal("dat_w", Pins(32)),
        Subsignal("dat_r", Pins(32)),
        Subsignal("ack",   Pins(1)),
        Subsignal("err",   Pins(1)),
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


class BilSoC(SoCMini):
    def __init__(self, platform, soft_pages=256, soft_out=4096, bilisa_pages=16, bilisa_out=4096):
        SoCMini.__init__(self, platform, clk_freq=int(1e6), cpu_type=None,
                         ident="bil-softcpu-rtl LiteX sim SoC (no CPU)", with_ctrl=False,
                         # LiteX's default 1e6-cycle bus timeout would turn a stalled access into a
                         # fake ack with dat_r=0xFFFFFFFF. The sim SoftISA (MAX_PAGES=256) holds the
                         # bus >1e6 clocks on BEGIN/ZEROIZE (1 MiB RAM sweep), so disable it here;
                         # see docs/litex-sim.md ("bus timeout") before reusing it on a real SoC.
                         bus_timeout=None)
        self.submodules.crg = CRG(platform)

        # External master -> SoC bus.
        wbm = wishbone.Interface(data_width=32, address_width=32, addressing="word")
        pads = platform.request("wb_master")
        self.comb += [
            wbm.cyc.eq(pads.cyc), wbm.stb.eq(pads.stb), wbm.we.eq(pads.we), wbm.sel.eq(pads.sel),
            wbm.adr.eq(pads.adr), wbm.dat_w.eq(pads.dat_w),
            pads.dat_r.eq(wbm.dat_r), pads.ack.eq(wbm.ack), pads.err.eq(wbm.err),
        ]
        self.bus.add_master(name="tb", master=wbm)

        self.submodules.bil_soft = BilSoftISA(platform, max_pages=soft_pages, out_depth=soft_out)
        self.bus.add_slave("bil_soft", self.bil_soft.bus,
                           SoCRegion(origin=SOFT_BASE, size=WIN, cached=False))
        self.submodules.bil_bilisa = BilBilISA(platform, max_pages=bilisa_pages, out_depth=bilisa_out)
        self.bus.add_slave("bil_bilisa", self.bil_bilisa.bus,
                           SoCRegion(origin=BILISA_BASE, size=WIN, cached=False))
        self.comb += [
            platform.request("bilisa_irq").eq(self.bil_bilisa.irq),
            platform.request("bilisa_idle").eq(self.bil_bilisa.idle),
            platform.request("soft_idle").eq(self.bil_soft.core_idle),
        ]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build-dir", default="sim/build-litex/gen")
    args = ap.parse_args()
    os.makedirs(args.build_dir, exist_ok=True)
    os.chdir(args.build_dir)          # LiteX drops <name>_mem.init (ident ROM) in the cwd
    args.build_dir = "."

    platform = SimPlat()
    soc = BilSoC(platform)
    v = platform.get_verilog(soc, name="litex_bil_soc")
    out = os.path.join(args.build_dir, "litex_bil_soc.v")
    v.write(out)
    with open(os.path.join(args.build_dir, "sources.txt"), "w") as f:
        for path, lang, lib in platform.sources:
            f.write(path + "\n")
    print("wrote", out)
    print("memory map:")
    for name, r in soc.bus.regions.items():
        print("  %-12s 0x%08x +0x%x" % (name, r.origin, r.size))


if __name__ == "__main__":
    main()
