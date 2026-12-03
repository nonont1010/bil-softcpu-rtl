// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA `bilisa/2` core (3A M4): in-order RV32I + custom-3 Crucible control
// (bil.weaken / bil.out / bil.out_buf) + ECALL -> EnvCall + EBREAK -> Halt.
// Port of softcpu/qemu/bil_bilisa.c `bil_bilisa_step` (tariff_id = 1). One
// retire per clock; `bil.out_buf` additionally spends one clock per byte
// copied (the retire is still charged exactly 1 cycle: BKART2 `cycles` is the
// architectural tariff, not the clock count).
//
// Strict decode: every undefined encoding is `IllegalInsn(word)` (fault 8).
// XL_SYS (custom-2) and XL_GFX (custom-0) are NOT implemented: both decode as
// IllegalInsn, which is what the C body does under tariff_id = 1 (the Rust
// oracle's scalar custom-2 stub is out of scope; see docs/bilisa-status.md).
//
// Memory is behind a combinational-read / byte-enable-write port (sim-first:
// a plain byte array in bil_bilisa_top, not BRAM-mapped).

`timescale 1ns / 1ps

module bil_bilisa_core #(
    parameter int OUT_AW = 12
) (
    input  logic        clk,
    input  logic        rst_n,

    // (re)initialise: clears x/pc/account/out_len, loads entry/caps/budget
    input  logic        init_i,
    input  logic [31:0] entry_i,
    input  logic [7:0]  caps_i,
    input  logic [63:0] max_cycles_i,
    input  logic [31:0] max_out_i,
    input  logic [15:0] max_pages_i,
    input  logic        run_i,

    output logic        done_o,
    output logic [1:0]  exit_kind_o,     // 0 Halt, 1 BudgetExceeded, 2 Fault
    output logic [15:0] fault_kind_o,    // BKART2 fault_kind (valid when exit_kind == 2)
    output logic [31:0] fault_payload_o, // IllegalInsn word (not bound by BKART2)
    output logic [63:0] cycles_o,
    output logic [15:0] hw_o,
    output logic [7:0]  caps_o,
    output logic [31:0] pc_o,
    output logic [31:0] out_len_o,
    output logic [31:0] mem_bytes_o,

    // debug: architectural register read
    input  logic [4:0]  dbg_reg_i,
    output logic [31:0] dbg_reg_o,

    // memory: instruction fetch + data read (combinational, 4 LE bytes) + write
    output logic [31:0] if_addr_o,
    input  logic [31:0] if_data_i,
    output logic [31:0] rd_addr_o,
    input  logic [31:0] rd_data_i,
    output logic        wr_en_o,
    output logic [31:0] wr_addr_o,
    output logic [31:0] wr_data_o,
    output logic [3:0]  wr_be_o,

    // out buffer write port
    output logic              out_we_o,
    output logic [OUT_AW-1:0] out_waddr_o,
    output logic [7:0]        out_wdata_o
);

  // ---- constants (bil_bilisa.h / bil_isa.h) -----------------------------------
  localparam logic [15:0] F_NONE        = 16'd0;
  localparam logic [15:0] F_PC_OOB      = 16'd2;
  localparam logic [15:0] F_MEM_OOB     = 16'd3;
  localparam logic [15:0] F_MISSING_CAP = 16'd5;
  localparam logic [15:0] F_OUT_OVF     = 16'd6;
  localparam logic [15:0] F_ENV_CALL    = 16'd7;
  localparam logic [15:0] F_ILLEGAL     = 16'd8;

  localparam logic [7:0] CAP_COMPUTE = 8'd1;
  localparam logic [7:0] CAP_IO_OUT  = 8'd2;

  localparam logic [6:0] OP_LUI    = 7'h37;
  localparam logic [6:0] OP_AUIPC  = 7'h17;
  localparam logic [6:0] OP_JAL    = 7'h6f;
  localparam logic [6:0] OP_JALR   = 7'h67;
  localparam logic [6:0] OP_BRANCH = 7'h63;
  localparam logic [6:0] OP_LOAD   = 7'h03;
  localparam logic [6:0] OP_STORE  = 7'h23;
  localparam logic [6:0] OP_OP_IMM = 7'h13;
  localparam logic [6:0] OP_OP     = 7'h33;
  localparam logic [6:0] OP_MISC   = 7'h0f;
  localparam logic [6:0] OP_SYSTEM = 7'h73;
  localparam logic [6:0] OP_CUSTOM3 = 7'h7b;

  typedef enum logic [1:0] {C_IDLE, C_RUN, C_COPY, C_DONE} cst_e;

  // ---- architectural state ----------------------------------------------------
  cst_e        cst_q;
  logic [31:0] x_q [0:31];
  logic [31:0] pc_q;
  logic [7:0]  caps_q;
  logic [31:0] out_len_q;
  logic [31:0] cp_src_q, cp_rem_q;
  logic [1:0]  exit_q;
  logic [15:0] fkind_q;
  logic [31:0] fpay_q;

  assign pc_o        = pc_q;
  assign caps_o      = caps_q;
  assign out_len_o   = out_len_q;
  assign done_o      = (cst_q == C_DONE);
  assign exit_kind_o = exit_q;
  assign fault_kind_o = fkind_q;
  assign fault_payload_o = fpay_q;
  assign dbg_reg_o   = x_q[dbg_reg_i];

  // ---- accounting ---------------------------------------------------------------
  logic        chg_cyc, cyc_exceed, out_chg, out_ovf, m_note, mem_ok;
  logic [31:0] out_n, m_addr, m_len, out_bytes;

  bil_bilisa_acct u_acct (
      .clk(clk), .rst_n(rst_n), .init_i(init_i),
      .max_cycles_i(max_cycles_i), .max_out_i(max_out_i), .max_pages_i(max_pages_i),
      .chg_cyc_i(chg_cyc), .cyc_exceed_o(cyc_exceed),
      .out_chg_i(out_chg), .out_n_i(out_n), .out_ovf_o(out_ovf),
      .m_addr_i(m_addr), .m_len_i(m_len), .m_note_i(m_note), .mem_ok_o(mem_ok),
      .cycles_o(cycles_o), .out_bytes_o(out_bytes), .hw_o(hw_o), .mem_bytes_o(mem_bytes_o)
  );

  // ---- decode -------------------------------------------------------------------
  logic [31:0] insn;
  logic [6:0]  opcode, funct7;
  logic [4:0]  rd, rs1, rs2;
  logic [2:0]  funct3;
  logic [31:0] imm_i, imm_s, imm_b, imm_j, next_pc, a, b;
  logic [32:0] pc_end;
  logic        pc_bad;

  assign insn   = if_data_i;
  assign opcode = insn[6:0];
  assign rd     = insn[11:7];
  assign funct3 = insn[14:12];
  assign rs1    = insn[19:15];
  assign rs2    = insn[24:20];
  assign funct7 = insn[31:25];
  assign imm_i  = {{20{insn[31]}}, insn[31:20]};
  assign imm_s  = {{20{insn[31]}}, insn[31:25], insn[11:7]};
  assign imm_b  = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
  assign imm_j  = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
  assign next_pc = pc_q + 32'd4;
  assign a      = x_q[rs1];
  assign b      = x_q[rs2];
  assign pc_end = {1'b0, pc_q} + 33'd4;
  assign pc_bad = (pc_q[1:0] != 2'b00) || (pc_end > {1'b0, mem_bytes_o});

  assign if_addr_o = pc_q;

  // ---- one-retire combinational resolution -----------------------------------------
  logic        ev_exit, ev_fault, ev_ill;           // terminal events
  logic [1:0]  ev_exit_kind;
  logic [15:0] ev_fkind;
  logic        wx_en;                               // register write (applied if retire succeeds)
  logic [31:0] wx_val;
  logic [31:0] nx_pc;
  logic        go_copy;
  logic        st_en;
  logic [31:0] ld_addr, st_addr;
  logic [31:0] ld_val;
  logic [31:0] alu_v;
  logic        taken;
  logic        ok_retire;

  always_comb begin
    ev_exit = 1'b0; ev_fault = 1'b0; ev_ill = 1'b0;
    ev_exit_kind = 2'd0; ev_fkind = F_NONE;
    wx_en = 1'b0; wx_val = 32'h0; nx_pc = next_pc;
    go_copy = 1'b0; st_en = 1'b0;
    chg_cyc = 1'b0; out_chg = 1'b0; out_n = 32'h0;
    m_note = 1'b0; m_addr = 32'h0; m_len = 32'd1;
    rd_addr_o = cp_src_q;
    ld_addr = a + imm_i;
    st_addr = a + imm_s;
    ld_val = 32'h0; alu_v = 32'h0; taken = 1'b0;
    wr_en_o = 1'b0; wr_addr_o = st_addr; wr_data_o = b; wr_be_o = 4'b0000;
    out_we_o = 1'b0; out_waddr_o = out_len_q[OUT_AW-1:0]; out_wdata_o = 8'h00;
    ok_retire = 1'b0;

    if (cst_q == C_COPY) begin
      rd_addr_o   = cp_src_q;
      out_we_o    = 1'b1;
      out_wdata_o = rd_data_i[7:0];
    end else if (cst_q == C_RUN) begin
      chg_cyc   = 1'b1;
      rd_addr_o = ld_addr;
      if (cyc_exceed) begin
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
              end
            end
            wx_en = 1'b1; wx_val = ld_val;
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
            // FENCE -> NOP; fence.i / fence.tso / pause are illegal.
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
          OP_CUSTOM3: begin
            if (funct3 != 3'd0 || rd != 5'd0) begin
              ev_ill = 1'b1;
            end else begin
              unique case (funct7)
                7'd1: begin // bil.weaken: cap byte in the rs2 slot
                  if (rs1 != 5'd0) ev_ill = 1'b1;
                  else if ({3'b0, rs2} > CAP_IO_OUT || {3'b0, rs2} > caps_q) begin
                    ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
                  end
                end
                7'd2: begin // bil.out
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
                7'd3: begin // bil.out_buf rs1=ptr rs2=len
                  if (caps_q < CAP_IO_OUT) begin
                    ev_fault = 1'b1; ev_fkind = F_MISSING_CAP;
                  end else if (b != 32'h0) begin
                    // charge first (overflow wins over OOB), then bounds, then copy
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
          default: ev_ill = 1'b1; // custom-0/1/2 and everything else
        endcase
      end
      ok_retire = !ev_exit && !ev_fault && !ev_ill;
      // Squash side effects of a retire that did not complete.
      if (!ok_retire) begin
        wx_en = 1'b0; st_en = 1'b0; out_we_o = 1'b0; go_copy = 1'b0;
      end
      // A bad bil.weaken must not change caps either: handled in the flop block.
      wr_en_o = st_en;
    end
  end

  // ---- sequential --------------------------------------------------------------------
  wire retire_wcap = (cst_q == C_RUN) && ok_retire && (opcode == OP_CUSTOM3) &&
                     (funct7 == 7'd1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cst_q <= C_IDLE;
      pc_q <= '0; caps_q <= '0; out_len_q <= '0;
      cp_src_q <= '0; cp_rem_q <= '0;
      exit_q <= '0; fkind_q <= '0; fpay_q <= '0;
      for (int i = 0; i < 32; i++) x_q[i] <= 32'h0;
    end else if (init_i) begin
      cst_q <= C_IDLE;
      pc_q <= entry_i; caps_q <= caps_i; out_len_q <= '0;
      cp_src_q <= '0; cp_rem_q <= '0;
      exit_q <= '0; fkind_q <= '0; fpay_q <= '0;
      for (int i = 0; i < 32; i++) x_q[i] <= 32'h0;
    end else begin
      unique case (cst_q)
        C_IDLE: if (run_i) cst_q <= C_RUN;

        C_RUN: begin
          if (ev_exit || ev_fault || ev_ill) begin
            cst_q   <= C_DONE;
            exit_q  <= ev_ill ? 2'd2 : (ev_fault ? 2'd2 : ev_exit_kind);
            fkind_q <= ev_ill ? F_ILLEGAL : (ev_fault ? ev_fkind : F_NONE);
            fpay_q  <= ev_ill ? insn : 32'h0;
          end else begin
            pc_q <= nx_pc;
            if (wx_en && rd != 5'd0) x_q[rd] <= wx_val;
            if (retire_wcap) caps_q <= {3'b0, rs2};
            if (out_we_o) out_len_q <= out_len_q + 32'd1;
            if (go_copy) begin
              cst_q    <= C_COPY;
              cp_src_q <= a;
              cp_rem_q <= b;
            end
          end
        end

        C_COPY: begin
          cp_src_q  <= cp_src_q + 32'd1;
          cp_rem_q  <= cp_rem_q - 32'd1;
          out_len_q <= out_len_q + 32'd1;
          if (cp_rem_q == 32'd1) cst_q <= C_RUN;
        end

        C_DONE: begin end
        default: cst_q <= C_IDLE;
      endcase
    end
  end

  // `out_bytes` mirrors out_len at exit; kept visible for debug only.
  logic unused_ok;
  assign unused_ok = &{1'b0, out_bytes};

endmodule
