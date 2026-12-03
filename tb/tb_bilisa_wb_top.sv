// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// TB top: BilISA behind Wishbone (bil_bilisa_wb). Exposes host_* / irq_o / idle_o so
// bilisa_bridge_main.cpp (-DBIL_WB_TB) drives it. host_* -> wb_*: classic master
// (cyc=stb=host_valid, full sel, word address); host_ready is wb_ack. wb_err is folded in
// so a harness bug cannot hang.

`timescale 1ns / 1ps

module tb_bilisa_wb_top #(
    parameter int MAX_PAGES = 16,
    parameter int OUT_DEPTH = 4096,
    parameter int XL_M_MAX  = 16,
    parameter int XL_N_MAX  = 16,
    parameter int XL_K_MAX  = 64
) (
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

  logic wb_ack, wb_err;

  bil_bilisa_wb #(
      .MAX_PAGES(MAX_PAGES), .OUT_DEPTH(OUT_DEPTH),
      .XL_M_MAX(XL_M_MAX), .XL_N_MAX(XL_N_MAX), .XL_K_MAX(XL_K_MAX)
  ) u_wb (
      .clk, .rst_n,
      .wb_cyc(host_valid), .wb_stb(host_valid), .wb_we(host_write), .wb_sel(4'hF),
      .wb_adr(host_addr[15:2]), .wb_dat_w(host_wdata), .wb_dat_r(host_rdata),
      .wb_ack, .wb_err,
      .irq_o, .idle_o
  );

  assign host_ready = wb_ack | wb_err;

endmodule
