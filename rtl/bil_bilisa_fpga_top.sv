// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Pin-light wrapper around `bil_bilisa_top` for open-tools P&R fit checks.
// Wide digests / debug ports stay internal (folded into a 32-bit observe bus)
// so ECP5 packages are not blown out by TRELLIS_IO. Unconstrained pins —
// NOT board-ready; no on-silicon claim.

`timescale 1ns / 1ps

module bil_bilisa_fpga_top #(
    parameter int MAX_PAGES = 1,
    parameter int OUT_DEPTH = 256,
    parameter int XL_M_MAX  = 2,
    parameter int XL_N_MAX  = 2,
    parameter int XL_K_MAX  = 8,
    parameter int XL_ARRAY  = 0,
    parameter int XL_BRAM   = 0,
    parameter int XL_PE_R   = 4,
    parameter int XL_PE_C   = 4,
    parameter int PIPE_SCALAR = 0
) (
    input  logic         clk,
    input  logic         rst_n,

    // Minimal host strobes (tie unused inputs low in a board wrap).
    input  logic         begin_i,
    input  logic         commit_i,
    input  logic         run_i,
    input  logic         zeroize_i,
    input  logic         ld_valid_i,
    input  logic [7:0]   ld_data_i,
    output logic         ld_ready_o,

    output logic [3:0]   state_o,
    output logic         busy_o,
    output logic         done_o,
    output logic         zero_verified_o,
    output logic [15:0]  err_o,
    output logic [1:0]   exit_kind_o,
    // Folded observe: XOR-reduce digests + a few status words (not architectural).
    output logic [31:0]  observe_o
);

  // Fixed bring-up budget (matches small SoftISA-port images).
  localparam logic [15:0] TARIFF    = 16'd1;
  localparam logic [7:0]  CAPS      = 8'h01; // SoftISA-port chamber images need IoOutBounded-ish; TB sets real caps
  localparam logic [63:0] MAX_CYC   = 64'd65535;
  localparam logic [31:0] MAX_OUT   = 32'd256;
  localparam logic [15:0] MAX_PAGES_I = 16'd1;
  localparam logic [31:0] ENTRY     = 32'h0;

  logic [15:0]  fault_kind;
  logic [31:0]  fault_payload;
  logic [63:0]  cycles;
  logic [15:0]  mem_hw;
  logic [7:0]   caps_at_exit;
  logic [15:0]  tariff;
  logic [31:0]  out_len;
  logic [255:0] code_digest;
  logic [255:0] out_digest;
  logic [255:0] artifact_digest;
  logic [31:0]  dbg_reg;
  logic [31:0]  dbg_pc;
  logic [7:0]   dbg_mem;
  logic [7:0]   dbg_out;

  bil_bilisa_top #(
      .MAX_PAGES(MAX_PAGES),
      .OUT_DEPTH(OUT_DEPTH),
      .XL_M_MAX(XL_M_MAX),
      .XL_N_MAX(XL_N_MAX),
      .XL_K_MAX(XL_K_MAX),
      .XL_ARRAY(XL_ARRAY),
      .XL_BRAM(XL_BRAM),
      .XL_PE_R(XL_PE_R),
      .XL_PE_C(XL_PE_C),
      .PIPE_SCALAR(PIPE_SCALAR)
  ) u_dut (
      .clk(clk), .rst_n(rst_n),
      .tariff_i(TARIFF), .caps_i(CAPS),
      .max_cycles_i(MAX_CYC), .max_out_i(MAX_OUT),
      .max_pages_i(MAX_PAGES_I), .entry_i(ENTRY),
      .begin_i(begin_i), .commit_i(commit_i), .run_i(run_i), .zeroize_i(zeroize_i),
      .ld_valid_i(ld_valid_i), .ld_data_i(ld_data_i), .ld_ready_o(ld_ready_o),
      .state_o(state_o), .busy_o(busy_o), .done_o(done_o), .err_o(err_o),
      .zero_verified_o(zero_verified_o),
      .exit_kind_o(exit_kind_o), .fault_kind_o(fault_kind), .fault_payload_o(fault_payload),
      .cycles_o(cycles), .mem_hw_o(mem_hw), .caps_at_exit_o(caps_at_exit),
      .tariff_o(tariff), .out_len_o(out_len),
      .code_digest_o(code_digest), .out_digest_o(out_digest), .artifact_digest_o(artifact_digest),
      .dbg_reg_i(5'd0), .dbg_reg_o(dbg_reg), .dbg_pc_o(dbg_pc),
      .dbg_mem_addr_i(32'd0), .dbg_mem_o(dbg_mem),
      .dbg_out_addr_i(32'd0), .dbg_out_o(dbg_out),
      .retire_o(), .trc_wr_en_o(), .trc_wr_addr_o(), .trc_wr_data_o(), .trc_wr_be_o(),
      .trc_out_we_o(), .trc_out_waddr_o(), .trc_out_wdata_o()
  );

  // Fold 3×256-bit digests + a few status words into one observe word.
  function automatic logic [31:0] fold256(input logic [255:0] d);
    fold256 = d[31:0] ^ d[63:32] ^ d[95:64] ^ d[127:96]
            ^ d[159:128] ^ d[191:160] ^ d[223:192] ^ d[255:224];
  endfunction

  always_comb begin
    observe_o = fold256(code_digest) ^ fold256(out_digest) ^ fold256(artifact_digest)
              ^ cycles[31:0] ^ cycles[63:32]
              ^ {16'h0, fault_kind} ^ fault_payload
              ^ {16'h0, mem_hw} ^ {24'h0, caps_at_exit}
              ^ {16'h0, tariff} ^ out_len
              ^ dbg_reg ^ dbg_pc ^ {24'h0, dbg_mem} ^ {24'h0, dbg_out};
  end

endmodule
