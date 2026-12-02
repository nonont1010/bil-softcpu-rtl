// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// SoftISA device top: MMIO/lifecycle controller + SoftISA core + SHA-256 +
// linear RAM + bounded out buffer. Host side is the plain word bus of
// `bil_softcpu_mmio` (no AXI/Wishbone wrapper yet — open decision).
//
// RAM: up to 256 pages (1 MiB), byte-wide, 1-cycle synchronous read. Sim-only
// style arrays; BRAM mapping / reduced `max_pages` is phase B work.

`timescale 1ns / 1ps

module bil_softcpu_top #(
    parameter int OUT_DEPTH = 4096
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        req_valid,
    input  logic        req_write,
    input  logic [15:0] req_addr,
    input  logic [31:0] req_wdata,
    output logic [31:0] req_rdata,
    output logic        req_ready,
    output logic        core_idle_o
);

  localparam int AW = $clog2(OUT_DEPTH);

  // core <-> controller
  logic        clear, init, step, run, grant;
  logic [31:0] entry, max_out, exit_kind, fault, out_len;
  logic [7:0]  caps_i, caps_o;
  logic [63:0] max_cycles, cycles;
  logic [15:0] max_pages, hw;
  logic        core_ready, core_done;

  // RAM ports
  logic [19:0] c_addr, k_addr;
  logic        c_we, k_we;
  logic [7:0]  c_wdata, k_wdata;
  logic [7:0]  mem_rdata_q;

  // out buffer
  logic [7:0]  out_buf [0:OUT_DEPTH-1];
  logic            core_out_we, clr_we;
  logic [AW-1:0]   core_out_waddr, clr_addr, rd_addr;
  logic [7:0]      core_out_wdata;
  logic [31:0]     outb_rdata;

  bil_softisa_core #(.OUT_DEPTH(OUT_DEPTH)) u_core (
      .clk(clk), .rst_n(rst_n),
      .clear_i(clear), .init_i(init), .entry_i(entry), .caps_i(caps_i),
      .max_cycles_i(max_cycles), .max_out_i(max_out), .max_pages_i(max_pages),
      .step_i(step), .run_i(run),
      .idle_o(core_idle_o), .ready_o(core_ready), .done_o(core_done),
      .exit_kind_o(exit_kind), .fault_detail_o(fault), .cycles_o(cycles),
      .mem_high_water_o(hw), .caps_o(caps_o), .out_len_o(out_len),
      .mem_addr_o(c_addr), .mem_we_o(c_we), .mem_wdata_o(c_wdata),
      .mem_rdata_i(mem_rdata_q),
      .out_we_o(core_out_we), .out_waddr_o(core_out_waddr), .out_wdata_o(core_out_wdata)
  );

  bil_softcpu_mmio #(.OUT_DEPTH(OUT_DEPTH)) u_mmio (
      .clk(clk), .rst_n(rst_n),
      .req_valid(req_valid), .req_write(req_write), .req_addr(req_addr),
      .req_wdata(req_wdata), .req_rdata(req_rdata), .req_ready(req_ready),
      .core_clear_o(clear), .core_init_o(init), .core_entry_o(entry),
      .core_caps_o(caps_i), .core_max_cycles_o(max_cycles), .core_max_out_o(max_out),
      .core_max_pages_o(max_pages), .core_step_o(step), .core_run_o(run),
      .core_ready_i(core_ready), .core_done_i(core_done),
      .core_exit_kind_i(exit_kind), .core_fault_i(fault), .core_cycles_i(cycles),
      .core_hw_i(hw), .core_caps_i(caps_o), .core_out_len_i(out_len),
      .core_grant_o(grant),
      .mem_addr_o(k_addr), .mem_we_o(k_we), .mem_wdata_o(k_wdata),
      .mem_rdata_i(mem_rdata_q),
      .outb_raddr_o(rd_addr), .outb_rdata_i(outb_rdata),
      .outb_clr_we_o(clr_we), .outb_clr_addr_o(clr_addr)
  );

  // ---- linear RAM (read-first, 1-cycle latency) ----------------------------
  logic [7:0] mem [0:(1<<20)-1];
  wire [19:0] m_addr  = grant ? c_addr  : k_addr;
  wire        m_we    = grant ? c_we    : k_we;
  wire [7:0]  m_wdata = grant ? c_wdata : k_wdata;

  always_ff @(posedge clk) begin
    mem_rdata_q <= mem[m_addr];
    if (m_we) mem[m_addr] <= m_wdata;
  end

  // ---- out buffer ------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (core_out_we) out_buf[core_out_waddr] <= core_out_wdata;
    else if (clr_we) out_buf[clr_addr] <= 8'h00;
  end

  always_comb begin
    for (int i = 0; i < 4; i++)
      outb_rdata[8*i +: 8] = out_buf[AW'(rd_addr + AW'(i))];
  end

endmodule
