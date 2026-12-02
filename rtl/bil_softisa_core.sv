// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// SoftISA execution core: multi-cycle microsequence per architectural
// instruction. Behaviour is ported from bilkrnl softcpu/qemu/bil_isa.c
// (`bil_vm_step`) — same charge order, fault kinds, and cycle accounting:
//
//   1. charge_cycle (cycles saturate +1; > max_cycles => BudgetExceeded,
//      the counter still advances, Halt not retired)
//   2. caps >= Compute else MissingCap
//   3. fetch op at PC (PC >= mem_bytes => PcOob)
//   4. 0xE0..=0xEF => HostEscapeAttempt(op)  (never leaves the device)
//   5. execute 0x00..=0x0A, else IllegalOpcode(op)
//
// Architectural `cycles` counts retired-or-faulting instructions, not clock
// edges: the RTL spends several clocks per instruction.
//
// Memory is external, 1-cycle synchronous read (`mem_rdata_i` is valid the
// cycle after `mem_addr_o`). The bounded `out` buffer is write-only here.

`timescale 1ns / 1ps

module bil_softisa_core #(
    parameter int OUT_DEPTH = 4096
) (
    input  logic        clk,
    input  logic        rst_n,
    // Control
    input  logic        clear_i,        // drop program, zero architectural state
    input  logic        init_i,         // start a new program (params below)
    input  logic [31:0] entry_i,
    input  logic [7:0]  caps_i,
    input  logic [63:0] max_cycles_i,
    input  logic [31:0] max_out_i,
    input  logic [15:0] max_pages_i,
    input  logic        step_i,         // one instruction (when ready_o)
    input  logic        run_i,          // run until exit (when ready_o)
    // Status
    output logic        idle_o,         // no program
    output logic        ready_o,        // program live, between instructions
    output logic        done_o,         // Halt / BudgetExceeded / Fault latched
    output logic [31:0] exit_kind_o,
    output logic [31:0] fault_detail_o,
    output logic [63:0] cycles_o,
    output logic [15:0] mem_high_water_o,
    output logic [7:0]  caps_o,
    output logic [31:0] out_len_o,
    // Linear RAM (byte-wide, 1-cycle sync read)
    output logic [19:0] mem_addr_o,
    output logic        mem_we_o,
    output logic [7:0]  mem_wdata_o,
    input  logic [7:0]  mem_rdata_i,
    // Bounded out buffer (write port)
    output logic        out_we_o,
    output logic [$clog2(OUT_DEPTH)-1:0] out_waddr_o,
    output logic [7:0]  out_wdata_o
);

  localparam logic [7:0] OP_HALT   = 8'h00;
  localparam logic [7:0] OP_NOP    = 8'h01;
  localparam logic [7:0] OP_LDI    = 8'h02;
  localparam logic [7:0] OP_LD     = 8'h03;
  localparam logic [7:0] OP_ST     = 8'h04;
  localparam logic [7:0] OP_ADDI   = 8'h05;
  localparam logic [7:0] OP_SUBI   = 8'h06;
  localparam logic [7:0] OP_JMP    = 8'h07;
  localparam logic [7:0] OP_JZ     = 8'h08;
  localparam logic [7:0] OP_OUT    = 8'h09;
  localparam logic [7:0] OP_WEAKEN = 8'h0A;

  localparam logic [7:0] FK_ILLEGAL  = 8'd0;
  localparam logic [7:0] FK_PC_OOB   = 8'd1;
  localparam logic [7:0] FK_MEM_OOB  = 8'd2;
  localparam logic [7:0] FK_HOST_ESC = 8'd3;
  localparam logic [7:0] FK_MISSCAP  = 8'd4;
  localparam logic [7:0] FK_OUT_OVF  = 8'd5;

  typedef enum logic [3:0] {
    S_IDLE,
    S_READY,
    S_CHARGE,
    S_DEC,
    S_IMM,
    S_A0,
    S_A1,
    S_EXEC,
    S_LD,
    S_DONE
  } st_e;

  st_e         st_q;
  logic        auto_q;
  logic [31:0] pc_q;
  logic [7:0]  acc_q;
  logic [7:0]  caps_q;
  logic [7:0]  op_q;
  logic [7:0]  lo_q;
  logic [15:0] addr_q;
  logic [63:0] cycles_q;
  logic [31:0] out_len_q;
  // Program limits are NOT copied: `*_i` come straight from the controller's
  // header register file, which is stable from COMMIT_LOAD until the
  // clear that also resets this core (BEGIN_LOAD / RESET_ZEROIZE). Saves
  // 112 flops (phase B area; see docs/synth-status.md).
  wire [63:0]  max_cycles_q = max_cycles_i;
  wire [31:0]  max_out_q    = max_out_i;
  wire [15:0]  max_pages_q  = max_pages_i;
  logic [15:0] hw_q;
  logic [31:0] exit_kind_q;
  logic [31:0] fault_q;

  wire [20:0] mem_bytes = {max_pages_q[8:0], 12'h000};  // pages <= 256 enforced by MMIO

  assign idle_o           = (st_q == S_IDLE);
  assign ready_o          = (st_q == S_READY);
  assign done_o           = (st_q == S_DONE);
  assign exit_kind_o      = exit_kind_q;
  assign fault_detail_o   = fault_q;
  assign cycles_o         = cycles_q;
  assign mem_high_water_o = hw_q;
  assign caps_o           = caps_q;
  assign out_len_o        = out_len_q;

  // ---- combinational helpers -------------------------------------------
  wire        pc_oob    = ({1'b0, pc_q} >= {12'b0, mem_bytes});  // 33-bit compare
  wire        addr_oob  = ({16'b0, addr_q} >= {11'b0, mem_bytes});
  wire [4:0]  touched   = {1'b0, addr_q[15:12]} + 5'd1;
  wire        pages_bad = ({12'b0, touched} > {1'b0, max_pages_q});
  wire [63:0] cyc_next  = (cycles_q == 64'hFFFF_FFFF_FFFF_FFFF) ? cycles_q : cycles_q + 64'd1;
  wire [32:0] out_next  = {1'b0, out_len_q} + 33'd1;
  wire        out_ok    = (out_next <= {1'b0, max_out_q}) && (out_len_q < OUT_DEPTH);

  // Memory port mux: PC stream everywhere except data accesses in S_EXEC.
  always_comb begin
    mem_addr_o  = pc_q[19:0];
    mem_we_o    = 1'b0;
    mem_wdata_o = acc_q;
    if (st_q == S_EXEC) begin
      mem_addr_o = {4'b0, addr_q};
      mem_we_o   = (op_q == OP_ST) && !pages_bad;
    end
  end

  assign out_we_o    = (st_q == S_DEC) && (mem_rdata_i == OP_OUT) && (caps_q >= 8'd2) && out_ok;
  assign out_waddr_o = out_len_q[$clog2(OUT_DEPTH)-1:0];
  assign out_wdata_o = acc_q;

  // ---- sequencer ---------------------------------------------------------
  task automatic do_fault(input logic [7:0] disc, input logic [7:0] payload);
    exit_kind_q <= 32'd2;
    fault_q     <= {16'h0, disc, payload};
    st_q        <= S_DONE;
  endtask

  task automatic do_next();
    st_q <= S_READY;
  endtask

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q         <= S_IDLE;
      auto_q       <= 1'b0;
      pc_q         <= '0;
      acc_q        <= '0;
      caps_q       <= '0;
      op_q         <= '0;
      lo_q         <= '0;
      addr_q       <= '0;
      cycles_q     <= '0;
      out_len_q    <= '0;
      hw_q         <= '0;
      exit_kind_q  <= '0;
      fault_q      <= '0;
    end else if (clear_i) begin
      st_q         <= S_IDLE;
      auto_q       <= 1'b0;
      pc_q         <= '0;
      acc_q        <= '0;
      caps_q       <= '0;
      op_q         <= '0;
      lo_q         <= '0;
      addr_q       <= '0;
      cycles_q     <= '0;
      out_len_q    <= '0;
      hw_q         <= '0;
      exit_kind_q  <= '0;
      fault_q      <= '0;
    end else if (init_i) begin
      st_q         <= S_READY;
      auto_q       <= 1'b0;
      pc_q         <= entry_i;
      acc_q        <= '0;
      caps_q       <= caps_i;
      cycles_q     <= '0;
      out_len_q    <= '0;
      hw_q         <= '0;
      exit_kind_q  <= '0;
      fault_q      <= '0;
    end else begin
      unique case (st_q)
        S_IDLE: begin
        end

        S_READY: begin
          if (run_i) begin
            auto_q <= 1'b1;
            st_q   <= S_CHARGE;
          end else if (step_i || auto_q) begin
            st_q <= S_CHARGE;
          end
        end

        // charge, cap gate, PC bound, issue opcode fetch (mem_addr_o = pc)
        S_CHARGE: begin
          cycles_q <= cyc_next;
          if (cyc_next > max_cycles_q) begin
            exit_kind_q <= 32'd1;
            st_q        <= S_DONE;
          end else if (caps_q < 8'd1) begin
            do_fault(FK_MISSCAP, 8'h00);
          end else if (pc_oob) begin
            do_fault(FK_PC_OOB, 8'h00);
          end else begin
            pc_q <= pc_q + 32'd1;
            st_q <= S_DEC;
          end
        end

        // mem_rdata_i = opcode
        S_DEC: begin
          op_q <= mem_rdata_i;
          if (mem_rdata_i >= 8'hE0 && mem_rdata_i <= 8'hEF) begin
            do_fault(FK_HOST_ESC, mem_rdata_i);
          end else begin
            unique case (mem_rdata_i)
              OP_HALT: begin
                exit_kind_q <= 32'd0;
                st_q        <= S_DONE;
              end
              OP_NOP: do_next();
              OP_LDI, OP_ADDI, OP_SUBI, OP_WEAKEN: begin
                if (pc_oob) do_fault(FK_PC_OOB, 8'h00);
                else begin
                  pc_q <= pc_q + 32'd1;
                  st_q <= S_IMM;
                end
              end
              OP_LD, OP_ST, OP_JMP, OP_JZ: begin
                if (pc_oob) do_fault(FK_PC_OOB, 8'h00);
                else begin
                  pc_q <= pc_q + 32'd1;
                  st_q <= S_A0;
                end
              end
              OP_OUT: begin
                if (caps_q < 8'd2) do_fault(FK_MISSCAP, 8'h00);
                else if (!out_ok)  do_fault(FK_OUT_OVF, 8'h00);
                else begin
                  out_len_q <= out_len_q + 32'd1;
                  do_next();
                end
              end
              default: do_fault(FK_ILLEGAL, mem_rdata_i);
            endcase
          end
        end

        // mem_rdata_i = imm8
        S_IMM: begin
          unique case (op_q)
            OP_LDI:  begin acc_q <= mem_rdata_i; do_next(); end
            OP_ADDI: begin acc_q <= acc_q + mem_rdata_i; do_next(); end
            OP_SUBI: begin acc_q <= acc_q - mem_rdata_i; do_next(); end
            default: begin  // OP_WEAKEN
              if (mem_rdata_i > 8'd2)           do_fault(FK_ILLEGAL, mem_rdata_i);
              else if (mem_rdata_i > caps_q)    do_fault(FK_MISSCAP, 8'h00);
              else begin
                caps_q <= mem_rdata_i;
                do_next();
              end
            end
          endcase
        end

        // mem_rdata_i = addr lo; issue hi fetch
        S_A0: begin
          lo_q <= mem_rdata_i;
          if (pc_oob) do_fault(FK_PC_OOB, 8'h00);
          else begin
            pc_q <= pc_q + 32'd1;
            st_q <= S_A1;
          end
        end

        // mem_rdata_i = addr hi
        S_A1: begin
          addr_q <= {mem_rdata_i, lo_q};
          st_q   <= S_EXEC;
        end

        S_EXEC: begin
          unique case (op_q)
            OP_LD, OP_ST: begin
              if (pages_bad) begin
                do_fault(FK_MEM_OOB, 8'h00);
              end else begin
                if ({12'b0, touched} > {1'b0, hw_q}) hw_q <= {11'b0, touched};
                if (op_q == OP_LD) st_q <= S_LD;
                else               do_next();
              end
            end
            OP_JMP: begin
              if (addr_oob) do_fault(FK_PC_OOB, 8'h00);
              else begin
                pc_q <= {16'b0, addr_q};
                do_next();
              end
            end
            default: begin  // OP_JZ
              if (acc_q == 8'h00) begin
                if (addr_oob) do_fault(FK_PC_OOB, 8'h00);
                else begin
                  pc_q <= {16'b0, addr_q};
                  do_next();
                end
              end else begin
                do_next();
              end
            end
          endcase
        end

        S_LD: begin
          acc_q <= mem_rdata_i;
          do_next();
        end

        S_DONE: begin
        end

        default: st_q <= S_IDLE;
      endcase
    end
  end

endmodule
