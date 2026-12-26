// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA guest RAM (3A M5): four byte banks (addr[1:0] selects bank), synchronous
// read, single write port — BRAM-inferable like SoftISA's out-buffer banks.
// Dirty-page bits track stores / image loads for dispose zeroize scaffolding.
//
// Word ports return the 4-byte little-endian window starting at the address
// presented on the *previous* clock (1-cycle read latency). Debug / verify
// byte ports have the same latency.

`timescale 1ns / 1ps

module bil_bilisa_mem #(
    parameter int MAX_PAGES = 1  // synth default; sim top passes 16
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic [31:0] if_addr_i,
    output logic [31:0] if_data_o,

    input  logic [31:0] rd_addr_i,
    output logic [31:0] rd_data_o,

    input  logic        wr_en_i,
    input  logic [31:0] wr_addr_i,
    input  logic [31:0] wr_data_i,
    input  logic [3:0]  wr_be_i,

    input  logic        ld_we_i,
    input  logic [31:0] ld_addr_i,
    input  logic [7:0]  ld_data_i,

    input  logic        clr_we_i,
    input  logic [31:0] clr_addr_i,

    input  logic [31:0] ver_addr_i,
    output logic [7:0]  ver_data_o,

    input  logic [31:0] dbg_addr_i,
    output logic [7:0]  dbg_data_o,

    input  logic        dirty_set_all_i,
    input  logic [15:0] dirty_pages_i,
    input  logic        dirty_clr_page_i,
    input  logic [7:0]  dirty_clr_idx_i,
    input  logic        dirty_clr_all_i,
    output logic [MAX_PAGES-1:0] dirty_o
);

  localparam int MEM_BYTES = MAX_PAGES * 4096;
  localparam int RAM_AW    = $clog2(MEM_BYTES);
  localparam int BROWS     = MEM_BYTES / 4;
  localparam int BAW       = RAM_AW - 2;
  localparam int PAGE_W    = $clog2(MAX_PAGES > 1 ? MAX_PAGES : 2);

  if (MAX_PAGES < 1 || MAX_PAGES > 256 || (MAX_PAGES & (MAX_PAGES - 1)) != 0) begin : g_chk
    $error("bil_bilisa_mem: MAX_PAGES must be a power of two in 1..256");
  end

  logic [MAX_PAGES-1:0] dirty_q;
  assign dirty_o = dirty_q;

  function automatic logic [PAGE_W-1:0] page_of(input logic [31:0] a);
    return a[12 +: PAGE_W];
  endfunction

  logic [7:0] if_rd_q [4];
  logic [7:0] rd_rd_q [4];
  logic [1:0] rd_rot_q;
  logic [7:0] ver_rd_q [4];
  logic [1:0] ver_rot_q;
  logic [7:0] dbg_rd_q [4];
  logic [1:0] dbg_rot_q;

  always_ff @(posedge clk) begin
    rd_rot_q  <= rd_addr_i[1:0];
    ver_rot_q <= ver_addr_i[1:0];
    dbg_rot_q <= dbg_addr_i[1:0];
  end

  // Valid instruction fetch requires 4-byte alignment (pc_q[1:0] == 2'b00);
  // skipping byte rotation keeps the 4:1 mux off the IF -> EX critical path.
  assign if_data_o = {if_rd_q[3], if_rd_q[2], if_rd_q[1], if_rd_q[0]};

  always_comb begin
    for (int i = 0; i < 4; i++) begin
      rd_data_o[8*i +: 8] = rd_rd_q[2'(rd_rot_q + 2'(i))];
    end
  end
  assign ver_data_o = ver_rd_q[ver_rot_q];
  assign dbg_data_o = dbg_rd_q[dbg_rot_q];

  for (genvar b = 0; b < 4; b++) begin : g_bank
    logic [7:0] bank [0:BROWS-1];

    wire [BAW-1:0] if_row = if_addr_i[RAM_AW-1:2];
    wire [BAW-1:0] rd_row =
        rd_addr_i[RAM_AW-1:2] + BAW'(b < int'(rd_addr_i[1:0]));
    // Byte ports: each bank stores only its own lane (addr[1:0]==b).
    wire [BAW-1:0] ver_row = ver_addr_i[RAM_AW-1:2];
    wire [BAW-1:0] dbg_row = dbg_addr_i[RAM_AW-1:2];

    logic        w_hit, l_hit, c_hit;
    logic [BAW-1:0] w_row, l_row, c_row;
    logic [7:0]  w_data;

    always_comb begin
      w_hit  = 1'b0;
      w_row  = '0;
      w_data = 8'h00;
      for (int i = 0; i < 4; i++) begin
        if (wr_en_i && wr_be_i[i] && (2'(wr_addr_i[1:0] + 2'(i)) == 2'(b))) begin
          w_hit  = 1'b1;
          w_row  = (wr_addr_i[RAM_AW-1:0] + RAM_AW'(i)) >> 2;
          w_data = wr_data_i[8*i +: 8];
        end
      end
      l_hit = ld_we_i && (ld_addr_i[1:0] == 2'(b));
      l_row = ld_addr_i[RAM_AW-1:2];
      c_hit = clr_we_i && (clr_addr_i[1:0] == 2'(b));
      c_row = clr_addr_i[RAM_AW-1:2];
    end

    always_ff @(posedge clk) begin
      if_rd_q[b]  <= bank[if_row];
      rd_rd_q[b]  <= bank[rd_row];
      ver_rd_q[b] <= bank[ver_row];
      dbg_rd_q[b] <= bank[dbg_row];

      if (c_hit)      bank[c_row] <= 8'h00;
      else if (l_hit) bank[l_row] <= ld_data_i;
      else if (w_hit) bank[w_row] <= w_data;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    // Reset does not clear the RAM, so every page counts as dirty until it is scrubbed.
    if (!rst_n) begin
      dirty_q <= '1;
    end else if (dirty_clr_all_i) begin
      dirty_q <= '0;
    end else if (dirty_set_all_i) begin
      for (int p = 0; p < MAX_PAGES; p++)
        dirty_q[p] <= (32'(p) < 32'(dirty_pages_i));
    end else begin
      if (dirty_clr_page_i && (32'(dirty_clr_idx_i) < 32'(MAX_PAGES)))
        dirty_q[dirty_clr_idx_i] <= 1'b0;
      if (wr_en_i) begin
        for (int i = 0; i < 4; i++)
          if (wr_be_i[i] && (32'(page_of(wr_addr_i + 32'(i))) < 32'(MAX_PAGES)))
            dirty_q[page_of(wr_addr_i + 32'(i))] <= 1'b1;
      end
      if (ld_we_i && (32'(page_of(ld_addr_i)) < 32'(MAX_PAGES)))
        dirty_q[page_of(ld_addr_i)] <= 1'b1;
    end
  end

endmodule
