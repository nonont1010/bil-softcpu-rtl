// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Verilator top: MMIO + SoftISA core stub for MAGIC/VERSION/STATUS smoke.

`timescale 1ns / 1ps

module tb_smoke_top (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        req_valid,
    input  logic        req_write,
    input  logic [15:0] req_addr,
    input  logic [31:0] req_wdata,
    output logic [31:0] req_rdata,
    output logic        req_ready,
    output logic        core_idle,
    output logic        core_halted
);

  logic core_step;
  logic core_run;

  bil_softisa_core u_core (
      .clk(clk),
      .rst_n(rst_n),
      .step_i(core_step),
      .run_i(core_run),
      .halt_force_i(1'b0),
      .idle_o(core_idle),
      .halted_o(core_halted)
  );

  bil_softcpu_mmio u_mmio (
      .clk(clk),
      .rst_n(rst_n),
      .req_valid(req_valid),
      .req_write(req_write),
      .req_addr(req_addr),
      .req_wdata(req_wdata),
      .req_rdata(req_rdata),
      .req_ready(req_ready),
      .core_step_o(core_step),
      .core_run_o(core_run),
      .core_idle_i(core_idle),
      .core_halted_i(core_halted)
  );

endmodule
