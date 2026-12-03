// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA retire-time resource accounting (bilisa/2, tariff_id = 1 "flat-1").
// Hardware twin of bilkrnl-core `BudgetAccount` as ported in
// softcpu/qemu/bil_bilisa.c (`charge_cycle`, `charge_out`, `note_addr`,
// `mem_range`). The core presents one retire per cycle:
//
//   * cycles     : +1 per retire, saturating; the incremented value is KEPT on
//                  exceed (`cyc_exceed_o` = next > max_cycles).
//   * out_bytes  : saturating add, rejected (account unchanged) when it would
//                  exceed max_out.
//   * mem pages  : `mem_ok_o` = bounds + page budget for an access of
//                  `m_len_i` (>= 1) bytes at `m_addr_i`; the high-water mark is
//                  updated even when the *last* byte then fails (C parity).
//
// Budgets are latched on `init_i`. Everything is combinational on the request
// side so the core can resolve a whole retire (check + commit) in one clock.

`timescale 1ns / 1ps

module bil_bilisa_acct (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        init_i,
    input  logic [63:0] max_cycles_i,
    input  logic [31:0] max_out_i,
    input  logic [15:0] max_pages_i,

    // retire cycle charge
    input  logic        chg_cyc_i,
    output logic        cyc_exceed_o,

    // out-byte charge (n bytes)
    input  logic        out_chg_i,
    input  logic [31:0] out_n_i,
    output logic        out_ovf_o,

    // memory range check (n >= 1 bytes at addr); note_i commits the high-water update
    input  logic [31:0] m_addr_i,
    input  logic [31:0] m_len_i,
    input  logic        m_note_i,
    output logic        mem_ok_o,

    output logic [63:0] cycles_o,
    output logic [31:0] out_bytes_o,
    output logic [15:0] hw_o,
    output logic [31:0] mem_bytes_o
);

  logic [63:0] max_cycles_q;
  logic [31:0] max_out_q;
  logic [15:0] max_pages_q;
  logic [63:0] cycles_q;
  logic [31:0] out_bytes_q;
  logic [15:0] hw_q;

  assign cycles_o    = cycles_q;
  assign out_bytes_o = out_bytes_q;
  assign hw_o        = hw_q;
  assign mem_bytes_o = {4'b0, max_pages_q, 12'b0};

  // ---- cycle charge ----------------------------------------------------------
  logic [63:0] cyc_next;
  assign cyc_next     = (&cycles_q) ? cycles_q : cycles_q + 64'd1;  // saturating
  assign cyc_exceed_o = cyc_next > max_cycles_q;

  // ---- out charge --------------------------------------------------------------
  logic [32:0] out_sum;
  logic [31:0] out_next;
  assign out_sum   = {1'b0, out_bytes_q} + {1'b0, out_n_i};
  assign out_next  = out_sum[32] ? 32'hFFFF_FFFF : out_sum[31:0];
  assign out_ovf_o = out_next > max_out_q;

  // ---- memory range ----------------------------------------------------------
  logic [32:0] last33;
  logic        last_wrap;
  logic [31:0] last_addr;
  logic [15:0] page_a, page_b, touch_a, touch_b;
  logic        ok_a, ok_b, in_bounds;
  logic [33:0] end_excl;
  logic [15:0] hw_a, hw_next;

  assign last33    = {1'b0, m_addr_i} + {1'b0, m_len_i - 32'd1};
  assign last_wrap = last33[32];
  assign last_addr = last33[31:0];
  assign page_a    = m_addr_i[27:12];  // (uint16_t)(addr / 4096)
  assign page_b    = last_addr[27:12];
  assign touch_a   = (&page_a) ? 16'hFFFF : page_a + 16'd1;
  assign touch_b   = (&page_b) ? 16'hFFFF : page_b + 16'd1;
  assign ok_a      = touch_a <= max_pages_q;
  assign ok_b      = touch_b <= max_pages_q;
  assign end_excl  = {2'b0, m_addr_i} + {2'b0, m_len_i};
  assign in_bounds = end_excl <= {2'b0, mem_bytes_o};

  assign hw_a    = (ok_a && touch_a > hw_q) ? touch_a : hw_q;
  assign hw_next = (ok_a && ok_b && touch_b > hw_a) ? touch_b : hw_a;
  assign mem_ok_o = !last_wrap && ok_a && ok_b && in_bounds;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      max_cycles_q <= '0;
      max_out_q    <= '0;
      max_pages_q  <= '0;
      cycles_q     <= '0;
      out_bytes_q  <= '0;
      hw_q         <= '0;
    end else if (init_i) begin
      max_cycles_q <= max_cycles_i;
      max_out_q    <= max_out_i;
      max_pages_q  <= max_pages_i;
      cycles_q     <= '0;
      out_bytes_q  <= '0;
      hw_q         <= '0;
    end else begin
      if (chg_cyc_i) cycles_q <= cyc_next;
      if (out_chg_i && !out_ovf_o) out_bytes_q <= out_next;
      if (m_note_i && !last_wrap) hw_q <= hw_next;
    end
  end

endmodule
