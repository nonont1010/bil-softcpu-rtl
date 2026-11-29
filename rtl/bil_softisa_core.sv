// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Minimal SoftISA core stub. Idle/halt skeleton only — full opcode decode
// lands when MMIO load/run path is wired (see bilkrnl softcpu/qemu/bil_isa.c).

`timescale 1ns / 1ps

module bil_softisa_core (
    input  logic       clk,
    input  logic       rst_n,
    // Stub control: step/run strobes ignored until decode lands
    input  logic       step_i,
    input  logic       run_i,
    input  logic       halt_force_i,
    output logic       idle_o,
    output logic       halted_o
);

  typedef enum logic [1:0] {
    ST_IDLE   = 2'd0,
    ST_RUN    = 2'd1,
    ST_HALTED = 2'd2
  } core_state_e;

  core_state_e state_q;

  assign idle_o   = (state_q == ST_IDLE);
  assign halted_o = (state_q == ST_HALTED);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q <= ST_IDLE;
    end else begin
      unique case (state_q)
        ST_IDLE: begin
          if (step_i || run_i)
            state_q <= ST_RUN;
          else if (halt_force_i)
            state_q <= ST_HALTED;
        end
        ST_RUN: begin
          // Day-one stub: any step/run immediately "halts" (no opcode fetch).
          state_q <= ST_HALTED;
        end
        ST_HALTED: begin
          if (!(step_i || run_i || halt_force_i))
            state_q <= ST_IDLE; // soft return when host clears strobes
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule
