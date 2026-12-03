// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA device as a Wishbone slave: bil_wb_slave -> bil_bilisa_req_bridge -> bil_bilisa_top.
// CSR map = docs/bilisa-host-bridge.md (MAGIC "BIL2" at byte offset 0x0000; CSRs live in the
// first 0x118 bytes of a 64 KiB window). `irq_o` is a level (DONE or ERR). Sim-proven only:
// docs/litex-sim.md. No board, no pins.

`timescale 1ns / 1ps

module bil_bilisa_wb #(
    parameter int MAX_PAGES = 16,
    parameter int OUT_DEPTH = 4096,
    parameter int XL_M_MAX  = 16,
    parameter int XL_N_MAX  = 16,
    parameter int XL_K_MAX  = 64
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        wb_cyc,
    input  logic        wb_stb,
    input  logic        wb_we,
    input  logic [3:0]  wb_sel,
    input  logic [13:0] wb_adr,        // word address
    input  logic [31:0] wb_dat_w,
    output logic [31:0] wb_dat_r,
    output logic        wb_ack,
    output logic        wb_err,

    output logic        irq_o,
    output logic        idle_o
);

  logic        h_valid, h_write, h_ready;
  logic [15:0] h_addr;
  logic [31:0] h_wdata, h_rdata;

  bil_wb_slave #(.ADR_W(14)) u_wb (
      .clk, .rst_n,
      .wb_cyc, .wb_stb, .wb_we, .wb_sel, .wb_adr, .wb_dat_w, .wb_dat_r, .wb_ack, .wb_err,
      .host_valid(h_valid), .host_write(h_write), .host_addr(h_addr),
      .host_wdata(h_wdata), .host_rdata(h_rdata), .host_ready(h_ready)
  );

  bil_bilisa_req_bridge #(
      .MAX_PAGES(MAX_PAGES), .OUT_DEPTH(OUT_DEPTH),
      .XL_M_MAX(XL_M_MAX), .XL_N_MAX(XL_N_MAX), .XL_K_MAX(XL_K_MAX)
  ) u_bridge (
      .clk, .rst_n,
      .host_valid(h_valid), .host_write(h_write), .host_addr(h_addr),
      .host_wdata(h_wdata), .host_rdata(h_rdata), .host_ready(h_ready),
      .irq_o, .idle_o
  );

endmodule
