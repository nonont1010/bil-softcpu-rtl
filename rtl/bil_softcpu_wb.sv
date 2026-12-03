// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// SoftISA device as a Wishbone slave: bil_wb_slave -> bil_softcpu_req_bridge -> bil_softcpu_top.
// MMIO map = DEVICE.md (MAGIC at byte offset 0x0000; 64 KiB window, 14-bit word address).
// This is the module a LiteX wrapper instantiates (litex/bil_litex.py). Sim-proven only:
// docs/litex-sim.md. No board, no pins.

`timescale 1ns / 1ps

module bil_softcpu_wb #(
    parameter int OUT_DEPTH = 2048,
    parameter int MAX_PAGES = 2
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

    output logic        core_idle_o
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

  bil_softcpu_req_bridge #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_bridge (
      .clk, .rst_n,
      .host_valid(h_valid), .host_write(h_write), .host_addr(h_addr),
      .host_wdata(h_wdata), .host_rdata(h_rdata), .host_ready(h_ready),
      .core_idle_o
  );

endmodule
