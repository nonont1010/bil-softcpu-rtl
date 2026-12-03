// SPDX-License-Identifier: GPL-3.0-or-later
//
// BilISA XL_SYS weight-stationary int8 x int8 -> i32 PE array (physical only).
//
// One call of the array advances a PE_R x PE_C block of the output tile by ONE
// k-slice (the same slice `sys.pulse_mac` consumes):
//
//     psum_o[r][c] = psum_i[r][c] + a_i[r] * w_q[c]      (signed)
//
//   * weights (w_q[c]) are LATCHED on `w_load_i` and stay resident while the
//     caller sweeps activations (a_i) over successive row blocks -> weight-stationary;
//   * activations a_i[r] are broadcast along each PE row;
//   * partial sums are supplied/returned by the caller (the architectural tile
//     accumulator `t_acc_q` in bil_bilisa_core), so no PE-local state escapes.
//
// This module has NO architectural meaning: it never charges cycles, never
// decodes opcodes and adds no ISA encodings. bil_bilisa_core still charges
// `1 + ceil(M*N / XL_PE_LANES)` (ADR-0002 / xl-sys.md M3) in C_EX before it
// ever starts this array; the array only replaces how the M*N MACs of that one
// pulse are scheduled in wall-clock. Result must be bit-identical to the
// scalar all-at-once update (verified by `make -C sim bilisa-parity`).
//
// Ports are flat packed vectors (sv2v/Yosys friendly).

`timescale 1ns / 1ps

module bil_bilisa_xl_array #(
    parameter int PE_R = 4,  // PE rows    (output-row block height)
    parameter int PE_C = 4   // PE columns (output-col block width)
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // Latch the stationary weights (one int8 per PE column for the current k-slice).
    input  logic                     w_load_i,
    input  logic [PE_C*8-1:0]        w_i,

    // Activations for this block (one int8 per PE row), same k-slice.
    input  logic [PE_R*8-1:0]        a_i,

    // Partial sums in / out, row-major [r*PE_C + c], int32 each.
    input  logic [PE_R*PE_C*32-1:0]  psum_i,
    output logic [PE_R*PE_C*32-1:0]  psum_o
);

  logic [PE_C*8-1:0] w_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        w_q <= '0;
    else if (w_load_i) w_q <= w_i;
  end

  always_comb begin
    for (int r = 0; r < PE_R; r++) begin
      for (int c = 0; c < PE_C; c++) begin
        psum_o[(r*PE_C + c)*32 +: 32] =
            psum_i[(r*PE_C + c)*32 +: 32] +
            (32'($signed(a_i[r*8 +: 8])) * 32'($signed(w_q[c*8 +: 8])));
      end
    end
  end

endmodule
