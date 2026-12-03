// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// TB top: SoftISA behind Wishbone (bil_softcpu_wb). Exposes the same req_* port names as
// tb_top so the existing C++ parity harness (sim_main.cpp, -DBIL_WB_TB) drives it. The
// req_* -> wb_* mapping here is a classic Wishbone master (cyc=stb=req_valid, full sel,
// word address); req_ready is wb_ack. wb_err is folded into req_ready only so a harness
// bug cannot hang; the parity harness never issues a partial-lane write.

`timescale 1ns / 1ps

module tb_wb_top #(
    parameter int OUT_DEPTH = 4096,
    parameter int MAX_PAGES = 256
) (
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

  logic wb_ack, wb_err;

  bil_softcpu_wb #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_wb (
      .clk, .rst_n,
      .wb_cyc(req_valid), .wb_stb(req_valid), .wb_we(req_write), .wb_sel(4'hF),
      .wb_adr(req_addr[15:2]), .wb_dat_w(req_wdata), .wb_dat_r(req_rdata),
      .wb_ack, .wb_err,
      .core_idle_o(core_idle)
  );

  assign req_ready = wb_ack | wb_err;

endmodule
