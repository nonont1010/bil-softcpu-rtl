// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// SoftISA device top: MMIO/lifecycle controller + SoftISA core + SHA-256 +
// linear RAM + bounded out buffer. Host side is the plain word bus of
// `bil_softcpu_mmio` (no AXI/Wishbone wrapper yet — open decision).
//
// RAM: `MAX_PAGES` pages (default 256 = 1 MiB), byte-wide, 1-cycle synchronous
// read, single port (BRAM-inferable). Synthesis builds pass a small MAX_PAGES
// (it is also reported in HW_CAPS) and OUT_DEPTH; see docs/synth-status.md.

`timescale 1ns / 1ps

module bil_softcpu_top #(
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
    output logic        core_idle_o
);

  localparam int AW     = $clog2(OUT_DEPTH);
  localparam int RAM_AW = $clog2(MAX_PAGES * 4096);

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

  bil_softcpu_mmio #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_mmio (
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
  // Core/controller addresses are 20-bit; the MMIO page check and the core's
  // `max_pages` bounds guarantee every *used* address is < MAX_PAGES*4096, so
  // dropping the upper bits only affects don't-care reads (e.g. PC stream).
  logic [7:0] mem [0:MAX_PAGES*4096-1];
  wire [19:0] m_addr_full = grant ? c_addr : k_addr;
  wire [RAM_AW-1:0] m_addr = m_addr_full[RAM_AW-1:0];
  wire        m_we    = grant ? c_we    : k_we;
  wire [7:0]  m_wdata = grant ? c_wdata : k_wdata;

  always_ff @(posedge clk) begin
    mem_rdata_q <= mem[m_addr];
    if (m_we) mem[m_addr] <= m_wdata;
  end

  // ---- out buffer ------------------------------------------------------------
  // Four byte banks (bank b holds byte addresses == b mod 4), one write port,
  // synchronous read: the controller presents `rd_addr` and gets the four
  // consecutive bytes {rd_addr+3 .. rd_addr} in the NEXT cycle (see
  // `outb_raddr_o` contract in bil_softcpu_mmio). Each bank is a plain
  // single-write/single-read array so synthesis maps it to BRAM.
  localparam int BROWS = OUT_DEPTH / 4;
  localparam int BAW   = AW - 2;

  logic [7:0]      ob_rd_q [4];
  logic [1:0]      ob_rot_q;
  logic            ob_we;
  logic [AW-1:0]   ob_waddr;
  logic [7:0]      ob_wdata;

  assign ob_we    = core_out_we || clr_we;
  assign ob_waddr = core_out_we ? core_out_waddr : clr_addr;
  assign ob_wdata = core_out_we ? core_out_wdata : 8'h00;

  for (genvar b = 0; b < 4; b++) begin : g_ob
    // row of bank b for the 4-byte window starting at rd_addr
    logic [7:0] bank [0:BROWS-1];   // one array per bank => one BRAM-mappable memory each
    wire [BAW-1:0] row = rd_addr[AW-1:2] + BAW'(b < int'(rd_addr[1:0]));
    always_ff @(posedge clk) begin
      ob_rd_q[b] <= bank[row];
      if (ob_we && ob_waddr[1:0] == 2'(b)) bank[ob_waddr[AW-1:2]] <= ob_wdata;
    end
  end

  always_ff @(posedge clk) ob_rot_q <= rd_addr[1:0];

  // byte i of the window lives in bank (rd_addr + i) mod 4
  always_comb begin
    for (int i = 0; i < 4; i++)
      outb_rdata[8*i +: 8] = ob_rd_q[2'(ob_rot_q + 2'(i))];
  end

endmodule
