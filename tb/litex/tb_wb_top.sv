// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// LiteX variant of tb/tb_wb_top.sv. SAME module name and ports, so the unmodified C++
// parity harness (tb/sim_main.cpp, -DBIL_WB_TB) drives SoftISA through the LiteX-generated
// SoC (soc/litex_bil_sim.py): req_* -> external Wishbone master -> LiteX bus interconnect
// -> decoder (0x8000_0000) -> bil_softcpu_wb. Never compiled together with tb/tb_wb_top.sv.

`timescale 1ns / 1ps

module tb_wb_top (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        req_valid,
    input  logic        req_write,
    input  logic [15:0] req_addr,
    input  logic [31:0] req_wdata,
    output logic [31:0] req_rdata,
    output logic        req_ready,
    output logic        core_idle
);

  localparam logic [31:0] BASE = 32'h8000_0000;   // SOFT_BASE in soc/litex_bil_sim.py
  logic ack, err, bi_idle, bi_irq;

  litex_bil_soc u_soc (
      .sys_clk(clk), .sys_rst(~rst_n),
      .wb_master_cyc(req_valid), .wb_master_stb(req_valid), .wb_master_we(req_write),
      .wb_master_sel(4'hF), .wb_master_adr(30'((BASE >> 2) + 32'(req_addr[15:2]))),
      .wb_master_dat_w(req_wdata), .wb_master_dat_r(req_rdata),
      .wb_master_ack(ack), .wb_master_err(err),
      .soft_idle(core_idle), .bilisa_idle(bi_idle), .bilisa_irq(bi_irq)
  );

  assign req_ready = ack | err;

endmodule
