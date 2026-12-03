# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
#
# LiteX wrappers around the Wishbone-facing modules in rtl/ (bil_softcpu_wb, bil_bilisa_wb).
# Sim-proven only (docs/litex-sim.md): generated Verilog is run through Verilator by
# `make -C sim litex-sim`. No board, no pins, no timing closure.
#
# Usage inside a LiteX SoC:
#     soc.submodules.bil_soft = BilSoftISA(platform, max_pages=256, out_depth=4096)
#     soc.bus.add_slave("bil_soft", soc.bil_soft.bus,
#                       SoCRegion(origin=0x8000_0000, size=0x1_0000, cached=False))
#     soc.submodules.bil_bilisa = BilBilISA(platform)
#     soc.bus.add_slave("bil_bilisa", soc.bil_bilisa.bus,
#                       SoCRegion(origin=0x8001_0000, size=0x1_0000, cached=False))
#     soc.irq.add("bil_bilisa")      # only if the SoC has a CPU; bil_bilisa.irq is a level

import os

from migen import Signal, Instance, ClockSignal, ResetSignal

from litex.gen import LiteXModule
from litex.soc.interconnect import wishbone

RTL_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "rtl"))

SOFT_RTL   = ["bil_sha256.sv", "bil_softisa_core.sv", "bil_softcpu_mmio.sv", "bil_softcpu_top.sv",
              "bil_softcpu_req_bridge.sv", "bil_wb_slave.sv", "bil_softcpu_wb.sv"]
BILISA_RTL = ["bil_sha256.sv", "bil_bilisa_acct.sv", "bil_bilisa_xl_array.sv", "bil_bilisa_core.sv",
              "bil_bilisa_mem.sv", "bil_bilisa_top.sv", "bil_bilisa_req_bridge.sv",
              "bil_wb_slave.sv", "bil_bilisa_wb.sv"]


def _add_sources(platform, names):
    for n in names:
        path = os.path.join(RTL_DIR, n)
        if path not in [s[0] for s in platform.sources]:
            platform.add_source(path, "systemverilog")


class _BilWB(LiteXModule):
    """Common: 14-bit word-address (64 KiB) 32-bit classic Wishbone slave, sys clock domain."""
    def __init__(self):
        self.bus = wishbone.Interface(data_width=32, address_width=16, addressing="word")


class BilSoftISA(_BilWB):
    """SoftISA device. MMIO map = DEVICE.md; MAGIC ('BIL1') at offset 0x0000."""
    def __init__(self, platform, max_pages=256, out_depth=4096):
        super().__init__()
        self.core_idle = Signal()
        _add_sources(platform, SOFT_RTL)
        self.specials += Instance("bil_softcpu_wb",
            p_OUT_DEPTH = out_depth,
            p_MAX_PAGES = max_pages,
            i_clk       = ClockSignal("sys"),
            i_rst_n     = ~ResetSignal("sys"),
            i_wb_cyc    = self.bus.cyc,
            i_wb_stb    = self.bus.stb,
            i_wb_we     = self.bus.we,
            i_wb_sel    = self.bus.sel,
            i_wb_adr    = self.bus.adr[:14],
            i_wb_dat_w  = self.bus.dat_w,
            o_wb_dat_r  = self.bus.dat_r,
            o_wb_ack    = self.bus.ack,
            o_wb_err    = self.bus.err,
            o_core_idle_o = self.core_idle,
        )


class BilBilISA(_BilWB):
    """BilISA device. CSR map = docs/bilisa-host-bridge.md; MAGIC ('BIL2') at offset 0x0000."""
    def __init__(self, platform, max_pages=16, out_depth=4096,
                 xl_m_max=16, xl_n_max=16, xl_k_max=64):
        super().__init__()
        self.irq  = Signal()   # level: DONE or ERR
        self.idle = Signal()
        _add_sources(platform, BILISA_RTL)
        self.specials += Instance("bil_bilisa_wb",
            p_MAX_PAGES = max_pages,
            p_OUT_DEPTH = out_depth,
            p_XL_M_MAX  = xl_m_max,
            p_XL_N_MAX  = xl_n_max,
            p_XL_K_MAX  = xl_k_max,
            i_clk       = ClockSignal("sys"),
            i_rst_n     = ~ResetSignal("sys"),
            i_wb_cyc    = self.bus.cyc,
            i_wb_stb    = self.bus.stb,
            i_wb_we     = self.bus.we,
            i_wb_sel    = self.bus.sel,
            i_wb_adr    = self.bus.adr[:14],
            i_wb_dat_w  = self.bus.dat_w,
            o_wb_dat_r  = self.bus.dat_r,
            o_wb_ack    = self.bus.ack,
            o_wb_err    = self.bus.err,
            o_irq_o     = self.irq,
            o_idle_o    = self.idle,
        )
