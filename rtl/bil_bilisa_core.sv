// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA `bilisa/2` core (3A M4): in-order RV32I + custom-3 Crucible control
// (bil.weaken / bil.out / bil.out_buf) + ECALL -> EnvCall + EBREAK -> Halt +
// XL_SYS int8 tile (custom-2) under tariff_id = 2.
// Port of softcpu/qemu/bil_bilisa.c `bil_bilisa_step`. One architectural retire
// per decode edge; `bil.out_buf` and XL ingest/store spend extra wall clocks
// (BKART2 `cycles` is the architectural tariff, not the clock count).
//
// Strict decode: every undefined encoding is `IllegalInsn(word)` (fault 8).
// Under tariff_id = 1, custom-2 / custom-0 decode as IllegalInsn (C parity for
// the flat-1 body). Under tariff_id = 2, custom-2 runs the int8 tile; custom-0
// (XL_GFX) remains IllegalInsn here (not needed by v2t2_* fixtures).
//
// Memory is behind a 1-cycle synchronous-read / byte-enable-write port
// (banked BRAM in bil_bilisa_top, 3A M5). Fetch uses C_IF; loads use C_LD;
// COPY/XL multi-beat paths use phase_q as a req/data wait. Architectural
// BKART2 cycles are unchanged (wall-clock only).

`timescale 1ns / 1ps

module bil_bilisa_core #(
    parameter int OUT_AW   = 12,
    // Defaults are synth-sized (Yosys elaborates the submodule at parse with
    // these values before chparam). Sim passes -GXL_*=16/16/64 for full ISA.
    parameter int XL_M_MAX = 2,
    parameter int XL_N_MAX = 2,
    parameter int XL_K_MAX = 8,
    // XL_ARRAY=0: legacy scalar tile (all M*N MACs of a pulse in one clock; synth default).
    // XL_ARRAY=1: weight-stationary XL_PE_R x XL_PE_C array (bil_bilisa_xl_array) sweeps the
    //             tile in blocks; wall-clock only -- architectural cycles/state/out identical.
    // XL_BRAM=1 : back A/B/Acc tiles with banked sync-read BRAMs (bil_bilisa_xl_bram) instead
    //             of flop arrays (~24.5k flops -> 8..24 DP16KD at 16x16x64); implies XL_ARRAY.
    // PIPE_SCALAR=0: legacy multi-cycle scalar FSM (C_IF -> C_EX -> C_LD).
    // PIPE_SCALAR=1: non-speculative 4-stage pipeline (IF -> ID -> EX/COMMIT -> WB) with
    //                registered IF/ID boundary (breaks DP16KD -> decode -> EX), EX/WB register
    //                bypass, 1-cycle load-use interlock, taken-branch/SMC refill bubble,
    //                and full latch zeroize on !rst_n / init_i.
    parameter int XL_ARRAY    = 0,
    parameter int XL_BRAM     = 0,
    parameter int XL_PE_R     = 4,
    parameter int XL_PE_C     = 4,
    parameter int PIPE_SCALAR = 0
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        scrub_i,
    input  logic [31:0] scrub_row_i,
    input  logic        init_i,
    input  logic [31:0] entry_i,
    input  logic [7:0]  caps_i,
    input  logic [15:0] tariff_i,
    input  logic [63:0] max_cycles_i,
    input  logic [31:0] max_out_i,
    input  logic [15:0] max_pages_i,
    input  logic        run_i,

    output logic        done_o,
    // One-clock pulse in the first cycle after an architectural retire (the
    // C `bil_bilisa_step` boundary): high when the FSM has just entered C_IF
    // (instruction completed) or C_DONE (Halt / Budget / Fault step). Pure
    // observation — no effect on state; used by the per-retire lockstep TB.
    output logic        retire_o,
    output logic [1:0]  exit_kind_o,
    output logic [15:0] fault_kind_o,
    output logic [31:0] fault_payload_o,
    output logic [63:0] cycles_o,
    output logic [15:0] hw_o,
    output logic [7:0]  caps_o,
    output logic [31:0] pc_o,
    output logic [31:0] out_len_o,
    output logic [31:0] mem_bytes_o,

    input  logic [4:0]  dbg_reg_i,
    output logic [31:0] dbg_reg_o,

    output logic [31:0] if_addr_o,
    input  logic [31:0] if_data_i,
    output logic [31:0] rd_addr_o,
    input  logic [31:0] rd_data_i,
    output logic        wr_en_o,
    output logic [31:0] wr_addr_o,
    output logic [31:0] wr_data_o,
    output logic [3:0]  wr_be_o,

    output logic              out_we_o,
    output logic [OUT_AW-1:0] out_waddr_o,
    output logic [7:0]        out_wdata_o
);

  localparam logic [15:0] F_NONE        = 16'd0;
  localparam logic [15:0] F_PC_OOB      = 16'd2;
  localparam logic [15:0] F_MEM_OOB     = 16'd3;
  localparam logic [15:0] F_MISSING_CAP = 16'd5;
  localparam logic [15:0] F_OUT_OVF     = 16'd6;
  localparam logic [15:0] F_ENV_CALL    = 16'd7;
  localparam logic [15:0] F_ILLEGAL     = 16'd8;

  localparam logic [7:0] CAP_COMPUTE = 8'd1;
  localparam logic [7:0] CAP_IO_OUT  = 8'd2;

  localparam logic [6:0] OP_LUI     = 7'h37;
  localparam logic [6:0] OP_AUIPC   = 7'h17;
  localparam logic [6:0] OP_JAL     = 7'h6f;
  localparam logic [6:0] OP_JALR    = 7'h67;
  localparam logic [6:0] OP_BRANCH  = 7'h63;
  localparam logic [6:0] OP_LOAD    = 7'h03;
  localparam logic [6:0] OP_STORE   = 7'h23;
  localparam logic [6:0] OP_OP_IMM  = 7'h13;
  localparam logic [6:0] OP_OP      = 7'h33;
  localparam logic [6:0] OP_MISC    = 7'h0f;
  localparam logic [6:0] OP_SYSTEM  = 7'h73;
  localparam logic [6:0] OP_CUSTOM2 = 7'h5b;
  localparam logic [6:0] OP_CUSTOM3 = 7'h7b;

  localparam logic [6:0] XL_CFG_TILE      = 7'h41;
  localparam logic [6:0] XL_LOAD_ROW_A    = 7'h42;
  localparam logic [6:0] XL_LOAD_COL_B    = 7'h43;
  localparam logic [6:0] XL_PULSE_MAC     = 7'h44;
  localparam logic [6:0] XL_STORE_SLICE_C = 7'h46;

  localparam int XL_A_MAX     = XL_M_MAX * XL_K_MAX;
  localparam int XL_B_MAX     = XL_N_MAX * XL_K_MAX;
  localparam int XL_ACC_MAX   = XL_M_MAX * XL_N_MAX;
  localparam int XL_A_AW      = $clog2(XL_A_MAX);
  localparam int XL_B_AW      = $clog2(XL_B_MAX);
  localparam int XL_ACC_AW    = $clog2(XL_ACC_MAX);
  localparam int USE_XL_ARRAY = (XL_ARRAY != 0) || (XL_BRAM != 0);
  localparam int XL_MB_MAX    = (XL_M_MAX + XL_PE_R - 1) / XL_PE_R;
  localparam int XL_NB_MAX    = (XL_N_MAX + XL_PE_C - 1) / XL_PE_C;

  localparam logic [31:0] XL_OPERAND_S8S8S32 = 32'd1;
  localparam logic [63:0] XL_INGEST_BEAT = 64'd4;
  localparam logic [63:0] XL_PE_LANES    = 64'd16;
  localparam logic [63:0] XL_STORE_BEAT  = 64'd4;

  typedef enum logic [3:0] {
    C_IDLE, C_IF, C_EX, C_LD, C_COPY, C_DONE,
    C_XL_DESC, C_XL_CLEAR, C_XL_INGEST, C_XL_STORE, C_XL_PULSE
  } cst_e;

  cst_e        cst_q;
  logic [31:0] x_q [0:31];
  logic [31:0] pc_q;
  logic [7:0]  caps_q;
  logic [15:0] tariff_q;
  logic [31:0] out_len_q;
  logic [31:0] cp_src_q, cp_rem_q;
  logic [1:0]  exit_q;
  logic [15:0] fkind_q;
  logic [31:0] fpay_q;

  logic        t_cfg_q;
  logic [15:0] t_m_q, t_n_q, t_k_q, t_rows_q, t_cols_q, t_kctr_q;
  logic [63:0] xl_ingest_chg_q, xl_pulse_chg_q, xl_store_chg_q;
  logic signed [7:0]  t_a_q   [0:XL_A_MAX-1];
  logic signed [7:0]  t_b_q   [0:XL_B_MAX-1];
  logic signed [31:0] t_acc_q [0:XL_ACC_MAX-1];

  // xl_op: 0=cfg, 1=row, 2=col, 4=store
  // Declared before t_acc_rdata mux (Verilator ≥5.055 USEBEFOREDECL).
  logic [2:0]  xl_op_q;
  logic [31:0] xl_desc_q;
  logic [1:0]  xl_di_q;
  logic [31:0] xl_w0_q, xl_w1_q, xl_w2_q;
  logic [31:0] xl_i_q, xl_base_q, xl_stride_q, xl_count_q;
  logic [15:0] xl_si_q, xl_sj_q; // (row, col) counters for XL_BRAM C_XL_STORE (no divider)
  logic [31:0] xl_hold_insn_q; // insn word for IllegalInsn payload after leaving C_EX
  logic [31:0] insn_q;
  logic [31:0] ld_addr_q;
  logic        phase_q; // 0=present addr, 1=consume rd_data (COPY / XL beats)

  // Phase 3 non-speculative pipeline latches (used when PIPE_SCALAR != 0).
  logic        wb_valid_q;
  logic        wb_is_load_q;
  logic [4:0]  wb_rd_q;
  logic [31:0] wb_val_q;
  logic [2:0]  wb_funct3_q;
  logic [31:0] id_insn_q;
  logic        retire_pipe_q;

  logic [31:0] wb_ld_val, wb_val_eff;
  always_comb begin
    unique case (wb_funct3_q)
      3'd0: wb_ld_val = {{24{rd_data_i[7]}}, rd_data_i[7:0]};
      3'd1: wb_ld_val = {{16{rd_data_i[15]}}, rd_data_i[15:0]};
      3'd2: wb_ld_val = rd_data_i;
      3'd4: wb_ld_val = {24'h0, rd_data_i[7:0]};
      3'd5: wb_ld_val = {16'h0, rd_data_i[15:0]};
      default: wb_ld_val = 32'h0;
    endcase
    wb_val_eff = wb_is_load_q ? wb_ld_val : wb_val_q;
  end

  // Banked BRAM readout wire (driven by g_xl_bram when XL_BRAM != 0).
  logic signed [31:0] xb_store_rdata;

  // Muxed read for STORE (avoid bare unpacked-array sensitivity after sv2v/Yosys).
  logic signed [31:0] t_acc_rdata;
  always_comb begin
    if (XL_BRAM != 0) begin
      t_acc_rdata = xb_store_rdata;
    end else begin
      t_acc_rdata = t_acc_q[0];
      for (int i = 1; i < XL_ACC_MAX; i++)
        if (XL_ACC_AW'(i) == xl_i_q[XL_ACC_AW-1:0]) t_acc_rdata = t_acc_q[i];
    end
  end

  assign pc_o         = pc_q;
  assign caps_o       = caps_q;
  assign out_len_o    = out_len_q;
  assign done_o       = (cst_q == C_DONE);

  // Retire monitor: a state change into C_IF / C_DONE from anything but C_IDLE
  // (run start is not a retire). Arch state is stable for >= 1 clock after.
  cst_e cst_prev_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) cst_prev_q <= C_IDLE;
    else        cst_prev_q <= cst_q;
  end
  assign retire_o = (PIPE_SCALAR != 0) ? retire_pipe_q :
                    ((cst_q != cst_prev_q) && (cst_prev_q != C_IDLE) &&
                     (cst_q == C_IF || cst_q == C_DONE));
  assign exit_kind_o  = exit_q;
  assign fault_kind_o = fkind_q;
  assign fault_payload_o = fpay_q;
  assign dbg_reg_o    = (dbg_reg_i == 5'd0) ? 32'h0 :
                        ((PIPE_SCALAR != 0) && wb_valid_q && (wb_rd_q == dbg_reg_i)) ? wb_val_eff :
                        x_q[dbg_reg_i];

  logic        chg_cyc, cyc_exceed, out_chg, out_ovf, m_note, mem_ok;
  logic [63:0] chg_n, max_cycles_w, cycles_w;
  logic [31:0] out_n, m_addr, m_len, out_bytes;

  bil_bilisa_acct u_acct (
      .clk(clk), .rst_n(rst_n), .init_i(init_i),
      .max_cycles_i(max_cycles_i), .max_out_i(max_out_i), .max_pages_i(max_pages_i),
      .chg_cyc_i(chg_cyc), .chg_n_i(chg_n), .cyc_exceed_o(cyc_exceed),
      .out_chg_i(out_chg), .out_n_i(out_n), .out_ovf_o(out_ovf),
      .m_addr_i(m_addr), .m_len_i(m_len), .m_note_i(m_note), .mem_ok_o(mem_ok),
      .cycles_o(cycles_w), .max_cycles_o(max_cycles_w),
      .out_bytes_o(out_bytes), .hw_o(hw_o), .mem_bytes_o(mem_bytes_o)
  );
  assign cycles_o = cycles_w;

  // Local saturating exceed check (avoids combo feedback through acct mid-block).
  function automatic logic cyc_would_exceed(input logic [63:0] n);
    logic [63:0] sum, next;
    sum  = cycles_w + n;
    next = (sum < cycles_w) ? 64'hFFFF_FFFF_FFFF_FFFF : sum;
    return next > max_cycles_w;
  endfunction

  function automatic logic [63:0] ceil_div64(input logic [63:0] num, input logic [63:0] den);
    return (num + den - 64'd1) / den;
  endfunction

  logic [31:0] insn;
  logic [6:0]  opcode, funct7;
  logic [4:0]  rd, rs1, rs2;
  logic [2:0]  funct3;
  logic [31:0] imm_i, imm_s, imm_b, imm_j, next_pc, a, b;
  logic [32:0] pc_end;
  logic        pc_bad;

  assign insn    = (PIPE_SCALAR != 0) ? id_insn_q : insn_q;
  assign opcode  = insn[6:0];
  assign rd      = insn[11:7];
  assign funct3  = insn[14:12];
  assign rs1     = insn[19:15];
  assign rs2     = insn[24:20];
  assign funct7  = insn[31:25];
  assign imm_i   = {{20{insn[31]}}, insn[31:20]};
  assign imm_s   = {{20{insn[31]}}, insn[31:25], insn[11:7]};
  assign imm_b   = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
  assign imm_j   = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
  assign next_pc = pc_q + 32'd4;
  // Bypass only non-load ALU results from EX/WB so BRAM rd_data_i never feeds EX combinational paths.
  assign a       = (rs1 == 5'd0) ? 32'h0 :
                   ((PIPE_SCALAR != 0) && wb_valid_q && !wb_is_load_q && (wb_rd_q == rs1)) ? wb_val_q :
                   x_q[rs1];
  assign b       = (rs2 == 5'd0) ? 32'h0 :
                   ((PIPE_SCALAR != 0) && wb_valid_q && !wb_is_load_q && (wb_rd_q == rs2)) ? wb_val_q :
                   x_q[rs2];
  assign pc_end  = {1'b0, pc_q} + 33'd4;
  assign pc_bad  = (pc_q[1:0] != 2'b00) || (pc_end > {1'b0, mem_bytes_o});
  // IF/ID pipeline fetch address:
  //   C_IF phase 0: pc_q; phase 1: pc_q+4 (while latching mem[pc_q] into id_insn_q).
  //   C_EX stall  : pc_q+4 (re-read prefetched slot while holding id_insn_q).
  //   C_EX normal : pc_q+8 (while latching mem[pc_q+4] into id_insn_q).
  assign if_addr_o = (PIPE_SCALAR == 0) ? pc_q :
                     (cst_q == C_IF)    ? (phase_q ? next_pc : pc_q) :
                     (cst_q == C_EX)    ? (load_hazard_stall ? next_pc : (pc_q + 32'd8)) :
                     pc_q;

  logic ex_uses_rs1, ex_uses_rs2;
  always_comb begin
    ex_uses_rs1 = 1'b0;
    ex_uses_rs2 = 1'b0;
    if (PIPE_SCALAR != 0) begin
      unique case (opcode)
        OP_JALR, OP_LOAD, OP_OP_IMM: begin
          ex_uses_rs1 = 1'b1;
        end
        OP_BRANCH, OP_STORE, OP_OP: begin
          ex_uses_rs1 = 1'b1;
          ex_uses_rs2 = 1'b1;
        end
        OP_CUSTOM2: begin
          ex_uses_rs1 = (funct7 != XL_PULSE_MAC);
        end
        OP_CUSTOM3: begin
          if (funct7 == 7'd2) begin
            ex_uses_rs1 = 1'b1;
          end else if (funct7 == 7'd3) begin
            ex_uses_rs1 = 1'b1;
            ex_uses_rs2 = 1'b1;
          end
        end
        default: ;
      endcase
    end
  end

  wire load_hazard_stall = (PIPE_SCALAR != 0) && (cst_q == C_EX) && wb_valid_q && wb_is_load_q &&
                           (wb_rd_q != 5'd0) && !pc_bad &&
                           ((ex_uses_rs1 && (rs1 == wb_rd_q)) || (ex_uses_rs2 && (rs2 == wb_rd_q)));

  logic        ev_exit, ev_fault, ev_ill;
  logic [1:0]  ev_exit_kind;
  logic [15:0] ev_fkind;
  logic        wx_en;
  logic [31:0] wx_val, nx_pc, ld_addr, st_addr, ld_val, alu_v;
  logic        go_copy, go_ld, st_en, taken, ok_retire;
  logic        go_xl_desc, go_xl_pulse;
  logic [2:0]  xl_op_next;
  logic [63:0] xl_S;
  logic        xl_is_row;
  logic        xl_desc_advance, xl_ingest_step, xl_store_step;
  logic [31:0] xl_desc_addr, xl_elem_addr, xl_stage_idx;
  logic [63:0] xl_off64, xl_addr64;

  // cfg / load / store validation temps (combinational at end of desc)
  logic [31:0] d_w0, d_w1, d_w2, d_w3, d_count;
  logic [15:0] d_m, d_n, d_k, d_accw;
  logic        d_cfg_ok, d_load_ok, d_store_ok;

  always_comb begin
    ev_exit = 1'b0; ev_fault = 1'b0; ev_ill = 1'b0;
    ev_exit_kind = 2'd0; ev_fkind = F_NONE;
    wx_en = 1'b0; wx_val = 32'h0; nx_pc = next_pc;
    go_copy = 1'b0; go_ld = 1'b0; st_en = 1'b0; taken = 1'b0; ok_retire = 1'b0;
    chg_cyc = 1'b0; chg_n = 64'd1; out_chg = 1'b0; out_n = 32'h0;
    m_note = 1'b0; m_addr = 32'h0; m_len = 32'd1;
    rd_addr_o = cp_src_q;
    ld_addr = a + imm_i;
    st_addr = a + imm_s;
    ld_val = 32'h0; alu_v = 32'h0;
    wr_en_o = 1'b0; wr_addr_o = st_addr; wr_data_o = b; wr_be_o = 4'b0000;
    out_we_o = 1'b0; out_waddr_o = out_len_q[OUT_AW-1:0]; out_wdata_o = 8'h00;
    go_xl_desc = 1'b0; go_xl_pulse = 1'b0; xl_op_next = 3'd0; xl_S = 64'd0;
    xl_is_row = 1'b0;
    xl_desc_advance = 1'b0; xl_ingest_step = 1'b0; xl_store_step = 1'b0;
    xl_desc_addr = xl_desc_q + {28'h0, xl_di_q, 2'b00};
    xl_elem_addr = 32'h0; xl_stage_idx = 32'h0;
    xl_off64 = 64'h0; xl_addr64 = 64'h0;
    d_w0 = xl_w0_q; d_w1 = xl_w1_q; d_w2 = xl_w2_q; d_w3 = rd_data_i;
    d_m = d_w0[15:0]; d_n = d_w0[31:16]; d_k = d_w1[15:0]; d_accw = d_w1[31:16];
    d_count = {16'h0, t_m_q} * {16'h0, t_n_q};
    d_cfg_ok = (d_m >= 16'd1) && (d_m <= 16'(XL_M_MAX)) &&
               (d_n >= 16'd1) && (d_n <= 16'(XL_N_MAX)) &&
               (d_k >= 16'd1) && (d_k <= 16'(XL_K_MAX)) &&
               (d_accw == 16'd32) && (d_w2 == XL_OPERAND_S8S8S32) && (d_w3 == 32'd0);
    d_load_ok  = (d_w1 == {16'h0, t_k_q}) && (d_w3 == 32'd1);
    d_store_ok = (d_w1 == d_count) && (d_w3 == 32'd4);

    if (cst_q == C_COPY) begin
      rd_addr_o = cp_src_q;
      if (phase_q) begin
        out_we_o    = 1'b1;
        out_wdata_o = rd_data_i[7:0];
      end
    end else if (cst_q == C_XL_DESC) begin
      rd_addr_o = xl_desc_addr;
      m_addr = xl_desc_addr;
      m_len  = 32'd4;
      if (xl_desc_addr < xl_desc_q) begin
        ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
      end else begin
        m_note = 1'b1;
        if (!mem_ok) begin
          ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
        end else if (phase_q) begin
          xl_desc_advance = 1'b1;
        end
      end
    end else if (cst_q == C_XL_INGEST) begin
      xl_off64  = {32'h0, xl_i_q} * {32'h0, xl_stride_q};
      xl_addr64 = {32'h0, xl_base_q} + xl_off64;
      if (xl_off64 > 64'hFFFF_FFFF || xl_addr64 > 64'hFFFF_FFFF) begin
        ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
      end else begin
        xl_elem_addr = xl_addr64[31:0];
        rd_addr_o = xl_elem_addr;
        m_addr = xl_elem_addr;
        m_len  = 32'd1;
        m_note = 1'b1;
        if (!mem_ok) begin
          ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
        end else if (phase_q) begin
          xl_ingest_step = 1'b1;
          xl_stage_idx = ({16'h0, (xl_op_q == 3'd1) ? t_rows_q : t_cols_q} * {16'h0, t_k_q})
                         + xl_i_q;
        end
      end
    end else if (cst_q == C_XL_STORE) begin
      xl_off64  = {32'h0, xl_i_q} * {32'h0, xl_stride_q};
      xl_addr64 = {32'h0, xl_base_q} + xl_off64;
      if (xl_off64 > 64'hFFFF_FFFF || xl_addr64 > 64'hFFFF_FFFF) begin
        ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
      end else begin
        xl_elem_addr = xl_addr64[31:0];
        m_addr = xl_elem_addr;
        m_len  = 32'd4;
        m_note = 1'b1;
        if (!mem_ok) begin
          ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
        end else if (XL_BRAM == 0 || phase_q) begin
          xl_store_step = 1'b1;
          st_en = 1'b1;
          wr_en_o = 1'b1;
          wr_addr_o = xl_elem_addr;
          wr_data_o = $unsigned(t_acc_rdata);
          wr_be_o   = 4'b1111;
        end
      end
    end else if (cst_q == C_EX && !load_hazard_stall) begin
      chg_cyc   = 1'b1;
      chg_n     = 64'd1;
      rd_addr_o = ld_addr;
      // Base charge first (C charge_cycle): BudgetExceeded before decode.
      if (cyc_would_exceed(64'd1)) begin
        ev_exit = 1'b1; ev_exit_kind = 2'd1;
      end else if (caps_q < CAP_COMPUTE) begin
        ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
      end else if (pc_bad) begin
        ev_fault = 1'b1; ev_fkind = F_PC_OOB;
      end else begin
        unique case (opcode)
          OP_LUI: begin
            wx_en = 1'b1; wx_val = {insn[31:12], 12'h0};
          end
          OP_AUIPC: begin
            wx_en = 1'b1; wx_val = pc_q + {insn[31:12], 12'h0};
          end
          OP_JAL: begin
            wx_en = 1'b1; wx_val = next_pc; nx_pc = pc_q + imm_j;
          end
          OP_JALR: begin
            if (funct3 != 3'd0) ev_ill = 1'b1;
            wx_en = 1'b1; wx_val = next_pc; nx_pc = (a + imm_i) & ~32'd1;
          end
          OP_BRANCH: begin
            unique case (funct3)
              3'd0: taken = (a == b);
              3'd1: taken = (a != b);
              3'd4: taken = ($signed(a) < $signed(b));
              3'd5: taken = ($signed(a) >= $signed(b));
              3'd6: taken = (a < b);
              3'd7: taken = (a >= b);
              default: ev_ill = 1'b1;
            endcase
            nx_pc = taken ? pc_q + imm_b : next_pc;
          end
          OP_LOAD: begin
            m_addr = ld_addr;
            unique case (funct3)
              3'd0: begin m_len = 32'd1; ld_val = {{24{rd_data_i[7]}}, rd_data_i[7:0]}; end
              3'd1: begin m_len = 32'd2; ld_val = {{16{rd_data_i[15]}}, rd_data_i[15:0]}; end
              3'd2: begin m_len = 32'd4; ld_val = rd_data_i; end
              3'd4: begin m_len = 32'd1; ld_val = {24'h0, rd_data_i[7:0]}; end
              3'd5: begin m_len = 32'd2; ld_val = {16'h0, rd_data_i[15:0]}; end
              default: ev_ill = 1'b1;
            endcase
            if (!ev_ill) begin
              m_note = 1'b1;
              if (!mem_ok) begin
                ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
              end else begin
                go_ld = 1'b1; // sample rd_data next cycle in C_LD
              end
            end
          end
          OP_STORE: begin
            m_addr = st_addr;
            unique case (funct3)
              3'd0: begin m_len = 32'd1; wr_be_o = 4'b0001; end
              3'd1: begin m_len = 32'd2; wr_be_o = 4'b0011; end
              3'd2: begin m_len = 32'd4; wr_be_o = 4'b1111; end
              default: ev_ill = 1'b1;
            endcase
            if (!ev_ill) begin
              m_note = 1'b1;
              if (!mem_ok) begin
                ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
              end else begin
                st_en = 1'b1;
              end
            end
          end
          OP_OP_IMM: begin
            unique case (funct3)
              3'd0: alu_v = a + imm_i;
              3'd2: alu_v = {31'h0, $signed(a) < $signed(imm_i)};
              3'd3: alu_v = {31'h0, a < imm_i};
              3'd4: alu_v = a ^ imm_i;
              3'd6: alu_v = a | imm_i;
              3'd7: alu_v = a & imm_i;
              3'd1: begin
                if (funct7 != 7'h00) ev_ill = 1'b1;
                alu_v = a << rs2;
              end
              3'd5: begin
                if (funct7 == 7'h00)      alu_v = a >> rs2;
                else if (funct7 == 7'h20) alu_v = 32'($signed(a) >>> rs2);
                else                      ev_ill = 1'b1;
              end
              default: ev_ill = 1'b1;
            endcase
            wx_en = 1'b1; wx_val = alu_v;
          end
          OP_OP: begin
            if (funct7 == 7'h00) begin
              unique case (funct3)
                3'd0: alu_v = a + b;
                3'd1: alu_v = a << b[4:0];
                3'd2: alu_v = {31'h0, $signed(a) < $signed(b)};
                3'd3: alu_v = {31'h0, a < b};
                3'd4: alu_v = a ^ b;
                3'd5: alu_v = a >> b[4:0];
                3'd6: alu_v = a | b;
                default: alu_v = a & b;
              endcase
            end else if (funct7 == 7'h20 && funct3 == 3'd0) begin
              alu_v = a - b;
            end else if (funct7 == 7'h20 && funct3 == 3'd5) begin
              alu_v = 32'($signed(a) >>> b[4:0]);
            end else begin
              ev_ill = 1'b1;
            end
            wx_en = 1'b1; wx_val = alu_v;
          end
          OP_MISC: begin
            if (funct3 != 3'd0 || insn[31:28] != 4'd0 || insn == 32'h0100_000f) ev_ill = 1'b1;
          end
          OP_SYSTEM: begin
            if (funct3 != 3'd0) begin
              ev_ill = 1'b1;
            end else if (insn == 32'h0000_0073) begin
              ev_fault = 1'b1; ev_fkind = F_ENV_CALL;
            end else if (insn == 32'h0010_0073) begin
              ev_exit = 1'b1; ev_exit_kind = 2'd0;
            end else begin
              ev_ill = 1'b1;
            end
          end
          OP_CUSTOM2: begin
            if (tariff_q != 16'd2 || funct3 != 3'd0) begin
              ev_ill = 1'b1;
            end else begin
              unique case (funct7)
                XL_CFG_TILE: begin
                  // S=0; descriptor validated in C_XL_DESC after reads.
                  chg_n = 64'd1;
                  go_xl_desc = 1'b1;
                  xl_op_next = 3'd0;
                end
                XL_LOAD_ROW_A, XL_LOAD_COL_B: begin
                  xl_is_row = (funct7 == XL_LOAD_ROW_A);
                  if (!t_cfg_q || !(xl_is_row ? (t_rows_q < t_m_q) : (t_cols_q < t_n_q))) begin
                    ev_ill = 1'b1;
                  end else begin
                    chg_n = xl_ingest_chg_q;
                    if (cyc_would_exceed(chg_n)) begin
                      ev_exit = 1'b1; ev_exit_kind = 2'd1;
                    end else begin
                      go_xl_desc = 1'b1;
                      xl_op_next = xl_is_row ? 3'd1 : 3'd2;
                    end
                  end
                end
                XL_PULSE_MAC: begin
                  if (!t_cfg_q || t_rows_q != t_m_q || t_cols_q != t_n_q || t_kctr_q >= t_k_q) begin
                    ev_ill = 1'b1;
                  end else begin
                    chg_n = xl_pulse_chg_q;
                    if (cyc_would_exceed(chg_n)) begin
                      ev_exit = 1'b1; ev_exit_kind = 2'd1;
                    end else begin
                      go_xl_pulse = 1'b1;
                    end
                  end
                end
                XL_STORE_SLICE_C: begin
                  if (!t_cfg_q || t_kctr_q != t_k_q) begin
                    ev_ill = 1'b1;
                  end else begin
                    chg_n = xl_store_chg_q;
                    if (cyc_would_exceed(chg_n)) begin
                      ev_exit = 1'b1; ev_exit_kind = 2'd1;
                    end else begin
                      go_xl_desc = 1'b1;
                      xl_op_next = 3'd4;
                    end
                  end
                end
                default: ev_ill = 1'b1;
              endcase
            end
          end
          OP_CUSTOM3: begin
            if (funct3 != 3'd0 || rd != 5'd0) begin
              ev_ill = 1'b1;
            end else begin
              unique case (funct7)
                7'd1: begin
                  if (rs1 != 5'd0) ev_ill = 1'b1;
                  else if ({3'b0, rs2} > CAP_IO_OUT || {3'b0, rs2} > caps_q) begin
                    ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
                  end
                end
                7'd2: begin
                  if (rs2 != 5'd0) ev_ill = 1'b1;
                  else if (caps_q < CAP_IO_OUT) begin
                    ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
                  end else begin
                    out_chg = 1'b1; out_n = 32'd1;
                    if (out_ovf) begin
                      ev_fault = 1'b1; ev_fkind = F_OUT_OVF;
                    end else begin
                      out_we_o = 1'b1; out_wdata_o = a[7:0];
                    end
                  end
                end
                7'd3: begin
                  if (caps_q < CAP_IO_OUT) begin
                    ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
                  end else if (b != 32'h0) begin
                    out_chg = 1'b1; out_n = b;
                    m_addr = a; m_len = b;
                    if (out_ovf) begin
                      ev_fault = 1'b1; ev_fkind = F_OUT_OVF;
                    end else begin
                      m_note = 1'b1;
                      if (!mem_ok) begin
                        ev_fault = 1'b1; ev_fkind = F_MEM_OOB;
                      end else begin
                        go_copy = 1'b1;
                      end
                    end
                  end
                end
                default: ev_ill = 1'b1;
              endcase
            end
          end
          default: ev_ill = 1'b1;
        endcase
      end
      ok_retire = !ev_exit && !ev_fault && !ev_ill && ((PIPE_SCALAR != 0) || !go_ld);
      if (!ok_retire) begin
        wx_en = 1'b0; st_en = 1'b0; out_we_o = 1'b0; go_copy = 1'b0;
        go_xl_desc = 1'b0; go_xl_pulse = 1'b0;
      end
      if (cst_q == C_EX && !load_hazard_stall) wr_en_o = st_en;
    end else if (cst_q == C_LD) begin
      // Complete a load: address was presented during C_EX; rd_data is now valid.
      rd_addr_o = ld_addr_q;
      unique case (funct3)
        3'd0: ld_val = {{24{rd_data_i[7]}}, rd_data_i[7:0]};
        3'd1: ld_val = {{16{rd_data_i[15]}}, rd_data_i[15:0]};
        3'd2: ld_val = rd_data_i;
        3'd4: ld_val = {24'h0, rd_data_i[7:0]};
        3'd5: ld_val = {16'h0, rd_data_i[15:0]};
        default: ld_val = 32'h0;
      endcase
      wx_en = 1'b1; wx_val = ld_val; nx_pc = next_pc; ok_retire = 1'b1;
    end
  end

  wire retire_wcap = (cst_q == C_EX) && !load_hazard_stall && ok_retire &&
                     (opcode == OP_CUSTOM3) && (funct7 == 7'd1);

  wire [32:0] st_end33 = {1'b0, st_addr} + {1'b0, m_len};
  wire [32:0] if_end33 = {1'b0, pc_q} + 33'd12; // covers prefetched pc_q+4 and pc_q+8
  wire store_hits_if = (PIPE_SCALAR != 0) && (cst_q == C_EX) && !load_hazard_stall &&
                       ok_retire && st_en &&
                       ({1'b0, st_addr} < if_end33) && (st_end33 > {1'b0, next_pc});

  // Silence unused (acct still drives cyc_exceed; mode-gated regs keep -Wall clean).
  logic unused_ok;
  assign unused_ok = &{1'b0, out_bytes, cyc_exceed, 4'(cst_prev_q),
                       wb_valid_q, wb_is_load_q, wb_rd_q, wb_val_q, wb_funct3_q,
                       id_insn_q, retire_pipe_q,
                       wb_ld_val, wb_val_eff, ex_uses_rs1, ex_uses_rs2,
                       load_hazard_stall, store_hits_if, ld_addr_q, insn_q};

  // ---- XL banked BRAM tile storage (XL_BRAM=1) + weight-stationary array ----
  // Block sweep for nb in N-blocks: load weights, then mb in M-blocks.
  // When XL_BRAM=1, each load/MAC block uses 2 clocks (phase_q 0=RD, 1=WB/latch)
  // against banked sync-read DP16KD BRAMs (bil_bilisa_xl_bram).
  // Cycles are NOT charged here: chg_n = 1 + ceil(M*N/XL_PE_LANES) was taken in C_EX.
  logic [15:0] xp_nb_q, xp_mb_q;
  logic        xp_ld_q;       // 1 = loading stationary weights for column block nb
  logic        xp_last_mb, xp_last_nb;
  logic [XL_PE_C*8-1:0]               xa_w;
  logic [XL_PE_R*8-1:0]               xa_a;
  logic [XL_PE_R*XL_PE_C*32-1:0]      xa_psum_i, xa_psum_o;

  logic [XL_PE_R*8-1:0]               xb_a_blk_rdata;
  logic [XL_PE_C*8-1:0]               xb_b_blk_rdata;
  logic [XL_PE_R*XL_PE_C*32-1:0]      xb_acc_blk_rdata;
  logic                               xb_acc_we;
  logic [XL_PE_R*XL_PE_C-1:0]         xb_acc_mask;
  logic [XL_PE_R*XL_PE_C*32-1:0]      xb_acc_wdata;

  assign xp_last_mb = ((int'(xp_mb_q) + 1) * XL_PE_R >= int'(t_m_q));
  assign xp_last_nb = ((int'(xp_nb_q) + 1) * XL_PE_C >= int'(t_n_q));

  always_comb begin
    xa_w = '0; xa_a = '0; xa_psum_i = '0;
    xb_acc_we = 1'b0; xb_acc_mask = '0; xb_acc_wdata = '0;
    if (XL_BRAM != 0) begin
      for (int c = 0; c < XL_PE_C; c++) begin
        if (int'(xp_nb_q) * XL_PE_C + c < int'(t_n_q))
          xa_w[c*8 +: 8] = xb_b_blk_rdata[c*8 +: 8];
      end
      for (int r = 0; r < XL_PE_R; r++) begin
        if (int'(xp_mb_q) * XL_PE_R + r < int'(t_m_q))
          xa_a[r*8 +: 8] = xb_a_blk_rdata[r*8 +: 8];
        for (int c = 0; c < XL_PE_C; c++) begin
          if (int'(xp_mb_q) * XL_PE_R + r < int'(t_m_q) &&
              int'(xp_nb_q) * XL_PE_C + c < int'(t_n_q)) begin
            xa_psum_i[(r*XL_PE_C + c)*32 +: 32] =
                xb_acc_blk_rdata[(r*XL_PE_C + c)*32 +: 32];
            xb_acc_mask[r*XL_PE_C + c] = 1'b1;
          end
        end
      end
      if (cst_q == C_XL_CLEAR) begin
        xb_acc_we    = 1'b1;
        xb_acc_mask  = {XL_PE_R*XL_PE_C{1'b1}};
        xb_acc_wdata = '0;
      end else if (cst_q == C_XL_PULSE && !xp_ld_q && phase_q) begin
        xb_acc_we    = 1'b1;
        xb_acc_wdata = xa_psum_o;
      end
    end else if (XL_ARRAY != 0) begin
      for (int c = 0; c < XL_PE_C; c++) begin
        if (int'(xp_nb_q) * XL_PE_C + c < int'(t_n_q))
          xa_w[c*8 +: 8] = t_b_q[(int'(xp_nb_q) * XL_PE_C + c) * int'(t_k_q) + int'(t_kctr_q)];
      end
      for (int r = 0; r < XL_PE_R; r++) begin
        if (int'(xp_mb_q) * XL_PE_R + r < int'(t_m_q))
          xa_a[r*8 +: 8] = t_a_q[(int'(xp_mb_q) * XL_PE_R + r) * int'(t_k_q) + int'(t_kctr_q)];
        for (int c = 0; c < XL_PE_C; c++) begin
          if (int'(xp_mb_q) * XL_PE_R + r < int'(t_m_q) &&
              int'(xp_nb_q) * XL_PE_C + c < int'(t_n_q))
            xa_psum_i[(r*XL_PE_C + c)*32 +: 32] =
                t_acc_q[(int'(xp_mb_q) * XL_PE_R + r) * int'(t_n_q) +
                        int'(xp_nb_q) * XL_PE_C + c];
        end
      end
    end
  end

  generate
    if (XL_BRAM != 0) begin : g_xl_bram
      bil_bilisa_xl_bram #(
          .M_MAX(XL_M_MAX), .N_MAX(XL_N_MAX), .K_MAX(XL_K_MAX),
          .PE_R(XL_PE_R), .PE_C(XL_PE_C)
      ) u_xl_bram (
          .clk(clk),
          .scrub_i(scrub_i), .scrub_row_i(scrub_row_i),
          .a_we_i((cst_q == C_XL_INGEST) && !ev_fault && phase_q && xl_ingest_step && (xl_op_q == 3'd1)),
          .a_wi_i(t_rows_q),
          .a_wk_i(xl_i_q[15:0]),
          .a_wdata_i($signed(rd_data_i[7:0])),
          .b_we_i((cst_q == C_XL_INGEST) && !ev_fault && phase_q && xl_ingest_step && (xl_op_q == 3'd2)),
          .b_wj_i(t_cols_q),
          .b_wk_i(xl_i_q[15:0]),
          .b_wdata_i($signed(rd_data_i[7:0])),
          .rd_mb_i(xp_mb_q),
          .rd_nb_i(xp_nb_q),
          .rd_k_i(t_kctr_q),
          .a_blk_rdata_o(xb_a_blk_rdata),
          .b_blk_rdata_o(xb_b_blk_rdata),
          .acc_blk_rdata_o(xb_acc_blk_rdata),
          .acc_blk_we_i(xb_acc_we),
          .acc_blk_mask_i(xb_acc_mask),
          .wb_mb_i(xp_mb_q),
          .wb_nb_i(xp_nb_q),
          .acc_blk_wdata_i(xb_acc_wdata),
          .store_rd_en_i((cst_q == C_XL_STORE) && !phase_q),
          .store_i_i(xl_si_q),
          .store_j_i(xl_sj_q),
          .store_rdata_o(xb_store_rdata)
      );
    end else begin : g_no_xl_bram
      assign xb_a_blk_rdata   = '0;
      assign xb_b_blk_rdata   = '0;
      assign xb_acc_blk_rdata = '0;
      assign xb_store_rdata   = 32'sd0;
    end
  endgenerate

  generate
    if (USE_XL_ARRAY != 0) begin : g_xl_array
      bil_bilisa_xl_array #(.PE_R(XL_PE_R), .PE_C(XL_PE_C)) u_xl_array (
          .clk(clk), .rst_n(rst_n),
          .w_load_i(init_i || ((cst_q == C_XL_PULSE) && xp_ld_q && ((XL_BRAM == 0) || phase_q))),
          .w_i(init_i ? '0 : xa_w),
          .a_i(xa_a), .psum_i(xa_psum_i), .psum_o(xa_psum_o)
      );
    end else begin : g_no_xl_array
      assign xa_psum_o = '0;
    end
  endgenerate

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cst_q <= C_IDLE;
      pc_q <= '0; caps_q <= '0; tariff_q <= 16'd1; out_len_q <= '0;
      cp_src_q <= '0; cp_rem_q <= '0;
      exit_q <= '0; fkind_q <= '0; fpay_q <= '0;
      for (int i = 0; i < 32; i++) x_q[i] <= 32'h0;
      t_cfg_q <= 1'b0;
      t_m_q <= '0; t_n_q <= '0; t_k_q <= '0;
      xl_ingest_chg_q <= 64'd1; xl_pulse_chg_q <= 64'd1; xl_store_chg_q <= 64'd1;
      t_rows_q <= '0; t_cols_q <= '0; t_kctr_q <= '0;
      if (XL_BRAM == 0) begin
        for (int i = 0; i < XL_A_MAX; i++) t_a_q[i] <= '0;
        for (int i = 0; i < XL_B_MAX; i++) t_b_q[i] <= '0;
        for (int i = 0; i < XL_ACC_MAX; i++) t_acc_q[i] <= '0;
      end
      xl_op_q <= '0; xl_desc_q <= '0; xl_di_q <= '0;
      xl_w0_q <= '0; xl_w1_q <= '0; xl_w2_q <= '0;
      xl_i_q <= '0; xl_base_q <= '0; xl_stride_q <= '0; xl_count_q <= '0;
      xl_si_q <= '0; xl_sj_q <= '0;
      xl_hold_insn_q <= '0;
      xp_nb_q <= '0; xp_mb_q <= '0; xp_ld_q <= 1'b0;
      insn_q <= '0; ld_addr_q <= '0; phase_q <= 1'b0;
      wb_valid_q <= 1'b0; wb_is_load_q <= 1'b0; wb_rd_q <= '0;
      wb_val_q <= '0; wb_funct3_q <= '0;
      id_insn_q <= '0; retire_pipe_q <= 1'b0;
    end else if (init_i) begin
      cst_q <= C_IDLE;
      pc_q <= entry_i; caps_q <= caps_i; tariff_q <= tariff_i; out_len_q <= '0;
      cp_src_q <= '0; cp_rem_q <= '0;
      exit_q <= '0; fkind_q <= '0; fpay_q <= '0;
      for (int i = 0; i < 32; i++) x_q[i] <= 32'h0;
      t_cfg_q <= 1'b0;
      t_m_q <= '0; t_n_q <= '0; t_k_q <= '0;
      xl_ingest_chg_q <= 64'd1; xl_pulse_chg_q <= 64'd1; xl_store_chg_q <= 64'd1;
      t_rows_q <= '0; t_cols_q <= '0; t_kctr_q <= '0;
      if (XL_BRAM == 0) begin
        for (int i = 0; i < XL_A_MAX; i++) t_a_q[i] <= '0;
        for (int i = 0; i < XL_B_MAX; i++) t_b_q[i] <= '0;
        for (int i = 0; i < XL_ACC_MAX; i++) t_acc_q[i] <= '0;
      end
      xl_op_q <= '0; xl_desc_q <= '0; xl_di_q <= '0;
      xl_w0_q <= '0; xl_w1_q <= '0; xl_w2_q <= '0;
      xl_i_q <= '0; xl_base_q <= '0; xl_stride_q <= '0; xl_count_q <= '0;
      xl_si_q <= '0; xl_sj_q <= '0;
      xl_hold_insn_q <= '0;
      xp_nb_q <= '0; xp_mb_q <= '0; xp_ld_q <= 1'b0;
      insn_q <= '0; ld_addr_q <= '0; phase_q <= 1'b0;
      wb_valid_q <= 1'b0; wb_is_load_q <= 1'b0; wb_rd_q <= '0;
      wb_val_q <= '0; wb_funct3_q <= '0;
      id_insn_q <= '0; retire_pipe_q <= 1'b0;
    end else begin
      if (PIPE_SCALAR != 0) begin
        if (wb_valid_q && wb_rd_q != 5'd0) x_q[wb_rd_q] <= wb_val_eff;
        wb_valid_q    <= 1'b0;
        wb_is_load_q  <= 1'b0;
        retire_pipe_q <= 1'b0;
      end
      unique case (cst_q)
        C_IDLE: if (run_i) cst_q <= C_IF;

        // Fetch: 2-phase IF -> ID latch (PIPE_SCALAR=1 prefetches next_pc in phase 1).
        C_IF: begin
          if (!phase_q) begin
            phase_q <= 1'b1;
          end else begin
            if (PIPE_SCALAR != 0) id_insn_q <= if_data_i;
            else                  insn_q    <= if_data_i;
            phase_q <= 1'b0;
            cst_q   <= C_EX;
          end
        end

        C_EX: begin
          if (load_hazard_stall) begin
            // Hold id_insn_q; if_addr_o re-reads next_pc for the next cycle.
          end else begin
            if (ev_exit || ev_fault || ev_ill) begin
              cst_q   <= C_DONE;
              exit_q  <= ev_ill ? 2'd2 : (ev_fault ? 2'd2 : ev_exit_kind);
              fkind_q <= ev_ill ? F_ILLEGAL : (ev_fault ? ev_fkind : F_NONE);
              fpay_q  <= ev_ill ? insn : 32'h0;
              if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
            end else if (go_ld) begin
              if (PIPE_SCALAR != 0) begin
                pc_q          <= next_pc;
                id_insn_q     <= if_data_i;
                wb_valid_q    <= (rd != 5'd0);
                wb_is_load_q  <= (rd != 5'd0);
                wb_rd_q       <= rd;
                wb_funct3_q   <= funct3;
                retire_pipe_q <= 1'b1;
                cst_q         <= C_EX;
              end else begin
                ld_addr_q <= ld_addr;
                phase_q   <= 1'b0;
                cst_q     <= C_LD;
              end
            end else if (go_xl_desc) begin
              xl_op_q        <= xl_op_next;
              xl_desc_q      <= a;
              xl_di_q        <= 2'd0;
              xl_i_q         <= 32'd0;
              xl_hold_insn_q <= insn;
              phase_q        <= 1'b0;
              cst_q          <= C_XL_DESC;
            end else if (go_xl_pulse) begin
              pc_q <= next_pc;
              if (USE_XL_ARRAY != 0) begin
                // Physical schedule only; t_kctr_q advances when the sweep completes.
                xp_nb_q <= 16'd0;
                xp_mb_q <= 16'd0;
                xp_ld_q <= 1'b1;
                phase_q <= 1'b0;
                cst_q   <= C_XL_PULSE;
              end else begin
                for (int mi = 0; mi < XL_M_MAX; mi++) begin
                  if (mi < int'(t_m_q)) begin
                    for (int ni = 0; ni < XL_N_MAX; ni++) begin
                      if (ni < int'(t_n_q)) begin
                        t_acc_q[mi * int'(t_n_q) + ni] <=
                            t_acc_q[mi * int'(t_n_q) + ni] +
                            (32'(t_a_q[mi * int'(t_k_q) + int'(t_kctr_q)]) *
                             32'(t_b_q[ni * int'(t_k_q) + int'(t_kctr_q)]));
                      end
                    end
                  end
                end
                t_kctr_q <= t_kctr_q + 16'd1;
                if (PIPE_SCALAR != 0) begin
                  id_insn_q     <= if_data_i;
                  retire_pipe_q <= 1'b1;
                  cst_q         <= C_EX;
                end else begin
                  cst_q         <= C_IF;
                end
              end
            end else begin
              pc_q <= nx_pc;
              if (wx_en && rd != 5'd0) begin
                if (PIPE_SCALAR != 0) begin
                  wb_valid_q   <= 1'b1;
                  wb_is_load_q <= 1'b0;
                  wb_rd_q      <= rd;
                  wb_val_q     <= wx_val;
                end else begin
                  x_q[rd] <= wx_val;
                end
              end
              if (retire_wcap) caps_q <= {3'b0, rs2};
              if (out_we_o) out_len_q <= out_len_q + 32'd1;
              if (go_copy) begin
                cst_q    <= C_COPY;
                cp_src_q <= a;
                cp_rem_q <= b;
                phase_q  <= 1'b0;
              end else if (PIPE_SCALAR != 0) begin
                retire_pipe_q <= 1'b1;
                if ((nx_pc != next_pc) || store_hits_if) begin
                  phase_q <= 1'b0;
                  cst_q   <= C_IF;
                end else begin
                  id_insn_q <= if_data_i;
                  cst_q     <= C_EX;
                end
              end else begin
                cst_q <= C_IF;
              end
            end
          end
        end

        C_LD: begin
          if (wx_en && rd != 5'd0) x_q[rd] <= wx_val;
          pc_q  <= next_pc;
          cst_q <= C_IF;
        end

        C_COPY: begin
          if (!phase_q) begin
            phase_q <= 1'b1;
          end else begin
            phase_q   <= 1'b0;
            cp_src_q  <= cp_src_q + 32'd1;
            cp_rem_q  <= cp_rem_q - 32'd1;
            out_len_q <= out_len_q + 32'd1;
            if (cp_rem_q == 32'd1) begin
              cst_q <= C_IF;
              if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
            end
          end
        end

        C_XL_PULSE: begin
          if (XL_BRAM != 0) begin
            if (!phase_q) begin
              phase_q <= 1'b1; // 1-cycle sync BRAM read (B-BRAM or A/Acc-BRAM)
            end else if (xp_ld_q) begin
              xp_ld_q <= 1'b0; // weights latched into u_xl_array this clock
              phase_q <= 1'b0;
            end else begin
              // u_xl_bram writes back masked xa_psum_o this clock (xb_acc_we = 1)
              phase_q <= 1'b0;
              if (!xp_last_mb) begin
                xp_mb_q <= xp_mb_q + 16'd1;
              end else begin
                xp_mb_q <= 16'd0;
                if (!xp_last_nb) begin
                  xp_nb_q <= xp_nb_q + 16'd1;
                  xp_ld_q <= 1'b1;
                end else begin
                  t_kctr_q <= t_kctr_q + 16'd1;
                  cst_q    <= C_IF;
                  if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                end
              end
            end
          end else begin
            if (xp_ld_q) begin
              xp_ld_q <= 1'b0; // weights latch this clock (w_load_i)
            end else begin
              for (int r = 0; r < XL_PE_R; r++) begin
                for (int c = 0; c < XL_PE_C; c++) begin
                  if (int'(xp_mb_q) * XL_PE_R + r < int'(t_m_q) &&
                      int'(xp_nb_q) * XL_PE_C + c < int'(t_n_q))
                    t_acc_q[(int'(xp_mb_q) * XL_PE_R + r) * int'(t_n_q) +
                            int'(xp_nb_q) * XL_PE_C + c] <=
                        xa_psum_o[(r*XL_PE_C + c)*32 +: 32];
                end
              end
              if (!xp_last_mb) begin
                xp_mb_q <= xp_mb_q + 16'd1;
              end else begin
                xp_mb_q <= 16'd0;
                if (!xp_last_nb) begin
                  xp_nb_q <= xp_nb_q + 16'd1;
                  xp_ld_q <= 1'b1;
                end else begin
                  t_kctr_q <= t_kctr_q + 16'd1;
                  cst_q    <= C_IF;
                  if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                end
              end
            end
          end
        end

        // Banked Acc-BRAM zero sweep on sys.cfg_tile (XL_BRAM=1 only: MB_MAX * NB_MAX clocks).
        C_XL_CLEAR: begin
          if (int'(xp_nb_q) + 1 < XL_NB_MAX) begin
            xp_nb_q <= xp_nb_q + 16'd1;
          end else begin
            xp_nb_q <= 16'd0;
            if (int'(xp_mb_q) + 1 < XL_MB_MAX) begin
              xp_mb_q <= xp_mb_q + 16'd1;
            end else begin
              xp_mb_q <= 16'd0;
              pc_q    <= next_pc;
              cst_q   <= C_IF;
              if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
            end
          end
        end

        C_XL_DESC: begin
          if (ev_fault) begin
            cst_q   <= C_DONE;
            exit_q  <= 2'd2;
            fkind_q <= ev_fkind;
            fpay_q  <= 32'h0;
            if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
          end else if (!phase_q) begin
            phase_q <= 1'b1;
          end else if (xl_desc_advance) begin
            phase_q <= 1'b0;
            if (xl_di_q == 2'd0) xl_w0_q <= rd_data_i;
            if (xl_di_q == 2'd1) xl_w1_q <= rd_data_i;
            if (xl_di_q == 2'd2) xl_w2_q <= rd_data_i;
            if (xl_di_q != 2'd3) begin
              xl_di_q <= xl_di_q + 2'd1;
            end else begin
              // w0..w2 latched; w3 = rd_data_i (see d_* in comb)
              if (xl_op_q == 3'd0) begin
                if (!d_cfg_ok) begin
                  cst_q   <= C_DONE;
                  exit_q  <= 2'd2;
                  fkind_q <= F_ILLEGAL;
                  fpay_q  <= xl_hold_insn_q;
                  if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                end else begin
                  t_cfg_q  <= 1'b1;
                  t_m_q    <= d_m;
                  t_n_q    <= d_n;
                  t_k_q    <= d_k;
                  // Precompute tariff-2 surcharges once at cfg_tile to keep multiply/div off C_EX.
                  xl_ingest_chg_q <= 64'd1 + ceil_div64({48'h0, d_k}, XL_INGEST_BEAT);
                  xl_pulse_chg_q  <= 64'd1 + ceil_div64({32'h0, d_m} * {32'h0, d_n}, XL_PE_LANES);
                  xl_store_chg_q  <= 64'd1 + ceil_div64({32'h0, d_m} * {32'h0, d_n}, XL_STORE_BEAT);
                  t_rows_q <= '0;
                  t_cols_q <= '0;
                  t_kctr_q <= '0;
                  if (XL_BRAM != 0) begin
                    xp_mb_q <= 16'd0;
                    xp_nb_q <= 16'd0;
                    cst_q   <= C_XL_CLEAR;
                  end else begin
                    for (int i = 0; i < XL_A_MAX; i++) t_a_q[i] <= '0;
                    for (int i = 0; i < XL_B_MAX; i++) t_b_q[i] <= '0;
                    for (int i = 0; i < XL_ACC_MAX; i++) t_acc_q[i] <= '0;
                    pc_q  <= next_pc;
                    cst_q <= C_IF;
                    if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                  end
                end
              end else if (xl_op_q == 3'd1 || xl_op_q == 3'd2) begin
                if (!d_load_ok) begin
                  cst_q   <= C_DONE;
                  exit_q  <= 2'd2;
                  fkind_q <= F_MEM_OOB;
                  fpay_q  <= 32'h0;
                  if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                end else begin
                  xl_base_q   <= d_w0;
                  xl_stride_q <= (d_w2 == 32'd0) ? 32'd1 : d_w2;
                  xl_count_q  <= {16'h0, t_k_q};
                  xl_i_q      <= 32'd0;
                  phase_q     <= 1'b0;
                  cst_q       <= C_XL_INGEST;
                end
              end else begin // store
                if (!d_store_ok) begin
                  cst_q   <= C_DONE;
                  exit_q  <= 2'd2;
                  fkind_q <= F_MEM_OOB;
                  fpay_q  <= 32'h0;
                  if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
                end else begin
                  xl_base_q   <= d_w0;
                  xl_stride_q <= (d_w2 == 32'd0) ? 32'd4 : d_w2;
                  xl_count_q  <= d_count;
                  xl_i_q      <= 32'd0;
                  xl_si_q     <= 16'd0;
                  xl_sj_q     <= 16'd0;
                  phase_q     <= 1'b0;
                  cst_q       <= C_XL_STORE;
                end
              end
            end
          end
        end

        C_XL_INGEST: begin
          if (ev_fault) begin
            cst_q   <= C_DONE;
            exit_q  <= 2'd2;
            fkind_q <= ev_fkind;
            fpay_q  <= 32'h0;
            if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
          end else if (!phase_q) begin
            phase_q <= 1'b1;
          end else if (xl_ingest_step) begin
            phase_q <= 1'b0;
            if (XL_BRAM == 0) begin
              if (xl_op_q == 3'd1)
                t_a_q[xl_stage_idx[XL_A_AW-1:0]] <= $signed(rd_data_i[7:0]);
              else
                t_b_q[xl_stage_idx[XL_B_AW-1:0]] <= $signed(rd_data_i[7:0]);
            end
            if (xl_i_q + 32'd1 >= xl_count_q) begin
              if (xl_op_q == 3'd1) t_rows_q <= t_rows_q + 16'd1;
              else                t_cols_q <= t_cols_q + 16'd1;
              pc_q  <= next_pc;
              cst_q <= C_IF;
              if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
            end else begin
              xl_i_q <= xl_i_q + 32'd1;
            end
          end
        end

        C_XL_STORE: begin
          if (ev_fault) begin
            cst_q   <= C_DONE;
            exit_q  <= 2'd2;
            fkind_q <= ev_fkind;
            fpay_q  <= 32'h0;
            if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
          end else if ((XL_BRAM != 0) && !phase_q) begin
            phase_q <= 1'b1; // 1-cycle sync read from u_xl_bram
          end else if (xl_store_step) begin
            phase_q <= 1'b0;
            if (xl_i_q + 32'd1 >= xl_count_q) begin
              pc_q  <= next_pc;
              cst_q <= C_IF;
              if (PIPE_SCALAR != 0) retire_pipe_q <= 1'b1;
            end else begin
              xl_i_q <= xl_i_q + 32'd1;
              if (xl_sj_q + 16'd1 < t_n_q) begin
                xl_sj_q <= xl_sj_q + 16'd1;
              end else begin
                xl_sj_q <= 16'd0;
                xl_si_q <= xl_si_q + 16'd1;
              end
            end
          end
        end

        C_DONE: ;
        default: cst_q <= C_IDLE;
      endcase
    end
  end

endmodule
