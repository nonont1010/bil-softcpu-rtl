// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// TB top for the registered-request bridge. Exposes the same port names as
// tb_top so the Verilator C++ harness can drive either path.

`timescale 1ns / 1ps

module tb_bridge_top #(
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

  bil_softcpu_req_bridge #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_bridge (
      .clk(clk),
      .rst_n(rst_n),
      .host_valid(req_valid),
      .host_write(req_write),
      .host_addr(req_addr),
      .host_wdata(req_wdata),
      .host_rdata(req_rdata),
      .host_ready(req_ready),
      .core_idle_o(core_idle)
  );

endmodule
