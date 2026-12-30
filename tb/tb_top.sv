// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Simulation TB top: the full SoftISA device behind the plain MMIO word bus.

`timescale 1ns / 1ps

module tb_top #(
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
`ifndef BIL_NETLIST
    input logic         inject_bad_read,
    output logic        wipe_failed,
    output logic        wipe_verified,
`endif
    output logic        core_idle
);

`ifdef BIL_NETLIST
  // Post-synthesis netlist (parameters already resolved by chparam).
  bil_softcpu_top u_dut (
`else
  bil_softcpu_top #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_dut (
`endif
      .clk(clk), .rst_n(rst_n),
      .req_valid(req_valid), .req_write(req_write), .req_addr(req_addr),
      .req_wdata(req_wdata), .req_rdata(req_rdata), .req_ready(req_ready),
      .core_idle_o(core_idle)
  );

`ifndef BIL_NETLIST
  // Corrupt only the verification read port, leaving the backing RAM intact.
  always @(posedge inject_bad_read) force u_dut.u_mmio.mem_rdata_i = 8'ha5;
  always @(negedge inject_bad_read) release u_dut.u_mmio.mem_rdata_i;
  assign wipe_failed = u_dut.u_mmio.zfail_q;
  assign wipe_verified = u_dut.u_mmio.zero_verified_q == 1;
`endif
endmodule
