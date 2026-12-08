// SPDX-License-Identifier: GPL-3.0-or-later
//
// Phase 2B: Banked synchronous-read BRAM tile storage for BilISA XL_SYS (16x16x64).
//
// Replaces the unpacked register arrays `t_a_q[1024]`, `t_b_q[1024]`, `t_acc_q[256]`
// (~24,576 flip-flops at full architectural 16x16x64) with ECP5 DP16KD-inferable
// banked single-port / simple-dual-port synchronous-read memories:
//
//   * A-BRAM: PE_R banks, bank r = i % PE_R, row = (i / PE_R) * K_MAX + k
//   * B-BRAM: PE_C banks, bank c = j % PE_C, row = (j / PE_C) * K_MAX + k
//   * Acc-BRAM: PE_R * PE_C banks, bank (r, c) = (i % PE_R, j % PE_C),
//               row = (i / PE_R) * NB_MAX + (j / PE_C)
//
// Resource footprint at full 16x16x64 on ECP5 LFE5U-45F (108 DP16KD, 72 MULT18X18D):
//   * PE_R=2, PE_C=2 (4 DSPs):  2 + 2 +  4 =  8 DP16KD, 0 tile storage flops
//   * PE_R=4, PE_C=4 (16 DSPs): 4 + 4 + 16 = 24 DP16KD, 0 tile storage flops
//
// Proved alias-free and bit-exact with scalarPulse in
// `formal/lean/RtlOptProofs/XlBramTile.lean` (ADR-0002 tariff invariant).
// Ports are flat packed vectors (sv2v / Yosys friendly).

`timescale 1ns / 1ps

module bil_bilisa_xl_bram #(
    parameter int M_MAX = 16,
    parameter int N_MAX = 16,
    parameter int K_MAX = 64,
    parameter int PE_R  = 4,   // power of two dividing M_MAX (e.g. 2 or 4)
    parameter int PE_C  = 4    // power of two dividing N_MAX (e.g. 2 or 4)
) (
    input  logic                      clk,

    // --- Scalar ingest write ports (C_XL_INGEST) ---
    input  logic                      a_we_i,
    input  logic [$clog2(M_MAX)-1:0]  a_wi_i,
    input  logic [$clog2(K_MAX)-1:0]  a_wk_i,
    input  logic signed [7:0]         a_wdata_i,

    input  logic                      b_we_i,
    input  logic [$clog2(N_MAX)-1:0]  b_wj_i,
    input  logic [$clog2(K_MAX)-1:0]  b_wk_i,
    input  logic signed [7:0]         b_wdata_i,

    // --- Parallel block read request (1-cycle sync latency, C_XL_PULSE RD phase) ---
    input  logic [$clog2(M_MAX/PE_R)-1:0] rd_mb_i,
    input  logic [$clog2(N_MAX/PE_C)-1:0] rd_nb_i,
    input  logic [$clog2(K_MAX)-1:0]      rd_k_i,

    output logic [PE_R*8-1:0]             a_blk_rdata_o,
    output logic [PE_C*8-1:0]             b_blk_rdata_o,
    output logic [PE_R*PE_C*32-1:0]       acc_blk_rdata_o,

    // --- Parallel masked block writeback (C_XL_PULSE WB phase) or clear sweep ---
    input  logic                          acc_blk_we_i,
    input  logic [PE_R*PE_C-1:0]          acc_blk_mask_i,
    input  logic [$clog2(M_MAX/PE_R)-1:0] wb_mb_i,
    input  logic [$clog2(N_MAX/PE_C)-1:0] wb_nb_i,
    input  logic [PE_R*PE_C*32-1:0]       acc_blk_wdata_i,

    // --- Scalar accumulator readout (C_XL_STORE: 1-cycle sync latency) ---
    input  logic                          store_rd_en_i,
    input  logic [$clog2(M_MAX)-1:0]      store_i_i,
    input  logic [$clog2(N_MAX)-1:0]      store_j_i,
    output logic signed [31:0]            store_rdata_o
);

  localparam int MB_MAX   = M_MAX / PE_R;
  localparam int NB_MAX   = N_MAX / PE_C;
  localparam int A_DEPTH  = MB_MAX * K_MAX;
  localparam int B_DEPTH  = NB_MAX * K_MAX;
  localparam int ACC_DEPTH = MB_MAX * NB_MAX;
  localparam int A_AW     = $clog2(A_DEPTH);
  localparam int B_AW     = $clog2(B_DEPTH);
  localparam int ACC_AW   = $clog2(ACC_DEPTH);
  localparam int PE_R_LOG = $clog2(PE_R);
  localparam int PE_C_LOG = $clog2(PE_C);
  localparam int MB_W     = $clog2(MB_MAX);
  localparam int NB_W     = $clog2(NB_MAX);
  localparam int K_W      = $clog2(K_MAX);

  // ---- A-BRAM: PE_R independent byte banks (1-cycle sync read) ----
  wire [MB_W-1:0] a_wmb = a_wi_i[$clog2(M_MAX)-1:PE_R_LOG];
  wire [PE_R_LOG-1:0] a_wbank = a_wi_i[PE_R_LOG-1:0];
  wire [A_AW-1:0] a_waddr = {a_wmb, a_wk_i};
  wire [A_AW-1:0] a_raddr = {rd_mb_i, rd_k_i};

  for (genvar r = 0; r < PE_R; r++) begin : g_a_bank
    logic [7:0] mem [0:A_DEPTH-1];
    logic [7:0] rdata_q;
    always_ff @(posedge clk) begin
      rdata_q <= mem[a_raddr];
      if (a_we_i && (a_wbank == PE_R_LOG'(r))) mem[a_waddr] <= a_wdata_i;
    end
    assign a_blk_rdata_o[r*8 +: 8] = rdata_q;
  end

  // ---- B-BRAM: PE_C independent byte banks (1-cycle sync read) ----
  wire [NB_W-1:0] b_wnb = b_wj_i[$clog2(N_MAX)-1:PE_C_LOG];
  wire [PE_C_LOG-1:0] b_wbank = b_wj_i[PE_C_LOG-1:0];
  wire [B_AW-1:0] b_waddr = {b_wnb, b_wk_i};
  wire [B_AW-1:0] b_raddr = {rd_nb_i, rd_k_i};

  for (genvar c = 0; c < PE_C; c++) begin : g_b_bank
    logic [7:0] mem [0:B_DEPTH-1];
    logic [7:0] rdata_q;
    always_ff @(posedge clk) begin
      rdata_q <= mem[b_raddr];
      if (b_we_i && (b_wbank == PE_C_LOG'(c))) mem[b_waddr] <= b_wdata_i;
    end
    assign b_blk_rdata_o[c*8 +: 8] = rdata_q;
  end

  // ---- Acc-BRAM: PE_R * PE_C independent 32-bit banks (1-cycle sync read) ----
  wire [MB_W-1:0] acc_rmb = store_rd_en_i ? store_i_i[$clog2(M_MAX)-1:PE_R_LOG] : rd_mb_i;
  wire [NB_W-1:0] acc_rnb = store_rd_en_i ? store_j_i[$clog2(N_MAX)-1:PE_C_LOG] : rd_nb_i;
  wire [ACC_AW-1:0] acc_raddr = {acc_rmb, acc_rnb};
  wire [ACC_AW-1:0] acc_waddr = {wb_mb_i, wb_nb_i};

  logic [31:0] acc_lane_q [0:PE_R*PE_C-1];

  for (genvar r = 0; r < PE_R; r++) begin : g_acc_r
    for (genvar c = 0; c < PE_C; c++) begin : g_acc_c
      localparam int LANE = r * PE_C + c;
      logic [31:0] mem [0:ACC_DEPTH-1];
      always_ff @(posedge clk) begin
        acc_lane_q[LANE] <= mem[acc_raddr];
        if (acc_blk_we_i && acc_blk_mask_i[LANE])
          mem[acc_waddr] <= acc_blk_wdata_i[LANE*32 +: 32];
      end
      assign acc_blk_rdata_o[LANE*32 +: 32] = acc_lane_q[LANE];
    end
  end

  // Register scalar store lane selector to align with 1-cycle sync read.
  logic [PE_R_LOG-1:0] store_br_q;
  logic [PE_C_LOG-1:0] store_bc_q;
  always_ff @(posedge clk) begin
    store_br_q <= store_i_i[PE_R_LOG-1:0];
    store_bc_q <= store_j_i[PE_C_LOG-1:0];
  end

  always_comb begin
    store_rdata_o = 32'sd0;
    for (int r = 0; r < PE_R; r++) begin
      for (int c = 0; c < PE_C; c++) begin
        if (store_br_q == PE_R_LOG'(r) && store_bc_q == PE_C_LOG'(c))
          store_rdata_o = $signed(acc_lane_q[r * PE_C + c]);
      end
    end
  end

endmodule
