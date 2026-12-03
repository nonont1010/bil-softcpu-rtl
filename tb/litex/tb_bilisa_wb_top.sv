// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// LiteX variant of tb/tb_bilisa_wb_top.sv (same module name/ports): host_* -> external
// Wishbone master -> LiteX interconnect -> decoder (0x8001_0000) -> bil_bilisa_wb.
// Never compiled together with tb/tb_bilisa_wb_top.sv.

`timescale 1ns / 1ps

module tb_bilisa_wb_top (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        host_valid,
    input  logic        host_write,
    input  logic [15:0] host_addr,
    input  logic [31:0] host_wdata,
    output logic [31:0] host_rdata,
    output logic        host_ready,
    output logic        irq_o,
    output logic        idle_o
);

  localparam logic [31:0] BASE = 32'h8001_0000;   // BILISA_BASE in soc/litex_bil_sim.py
  logic ack, err, soft_idle;

  litex_bil_soc u_soc (
      .sys_clk(clk), .sys_rst(~rst_n),
      .wb_master_cyc(host_valid), .wb_master_stb(host_valid), .wb_master_we(host_write),
      .wb_master_sel(4'hF), .wb_master_adr(30'((BASE >> 2) + 32'(host_addr[15:2]))),
      .wb_master_dat_w(host_wdata), .wb_master_dat_r(host_rdata),
      .wb_master_ack(ack), .wb_master_err(err),
      .soft_idle(soft_idle), .bilisa_idle(idle_o), .bilisa_irq(irq_o)
  );

  assign host_ready = ack | err;

endmodule
