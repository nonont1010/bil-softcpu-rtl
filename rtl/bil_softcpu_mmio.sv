// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// MMIO register file matching bilkrnl softcpu/DEVICE.md (1C draft offsets).
// Little-endian 32-bit word access model. Stub: MAGIC/VERSION/HW_CAPS/STATUS
// probe + CMD accept with RESET_ZEROIZE idle behavior. Load/run not yet live.

`timescale 1ns / 1ps

module bil_softcpu_mmio (
    input  logic        clk,
    input  logic        rst_n,
    // Simple host bus: byte address in 64 KiB aperture; 32-bit LE words
    input  logic        req_valid,
    input  logic        req_write,
    input  logic [15:0] req_addr,
    input  logic [31:0] req_wdata,
    output logic [31:0] req_rdata,
    output logic        req_ready,
    // SoftISA core stub hooks (unused until load/run path lands)
    output logic        core_step_o,
    output logic        core_run_o,
    input  logic        core_idle_i,
    input  logic        core_halted_i
);

  // ---- DEVICE.md constants -------------------------------------------------
  localparam logic [31:0] MAGIC_VAL   = 32'h314C_4942; // "BIL1" LE
  localparam logic [31:0] VERSION_VAL = 32'h0001_0000; // 1C draft
  // pages[15:0]=256, max_code[31:16]=65535
  localparam logic [31:0] HW_CAPS_VAL = 32'hFFFF_0100;

  localparam logic [15:0] OFF_MAGIC          = 16'h0000;
  localparam logic [15:0] OFF_VERSION        = 16'h0004;
  localparam logic [15:0] OFF_HW_CAPS        = 16'h0008;
  localparam logic [15:0] OFF_STATUS         = 16'h000C;
  localparam logic [15:0] OFF_CMD            = 16'h0010;
  localparam logic [15:0] OFF_LOAD_ERR       = 16'h0014;
  localparam logic [15:0] OFF_IMG_LEN        = 16'h0018;
  localparam logic [15:0] OFF_IMG_FIFO       = 16'h001C;
  localparam logic [15:0] OFF_EXIT_KIND      = 16'h0020;
  localparam logic [15:0] OFF_FAULT_DETAIL   = 16'h0024;
  localparam logic [15:0] OFF_CYCLES_LO      = 16'h0028;
  localparam logic [15:0] OFF_CYCLES_HI      = 16'h002C;
  localparam logic [15:0] OFF_MEM_HIGH_WATER = 16'h0030; // also packs CAPS @ +2
  localparam logic [15:0] OFF_OUT_LEN        = 16'h0034;
  localparam logic [15:0] OFF_OUT_READ_IDX   = 16'h0038;
  localparam logic [15:0] OFF_OUT_DATA       = 16'h003C;
  localparam logic [15:0] OFF_ZERO_VERIFIED  = 16'h0080;

  localparam logic [31:0] STATUS_IDLE     = 32'd0;
  localparam logic [31:0] STATUS_DISPOSED = 32'd6;

  localparam logic [31:0] STATUS_LOADED  = 32'd2;
  localparam logic [31:0] STATUS_RUNNING = 32'd3;
  localparam logic [31:0] STATUS_DONE    = 32'd4;

  localparam logic [31:0] CMD_BEGIN_LOAD    = 32'd1;
  localparam logic [31:0] CMD_COMMIT_LOAD   = 32'd2;
  localparam logic [31:0] CMD_STEP          = 32'd3;
  localparam logic [31:0] CMD_RUN           = 32'd4;
  localparam logic [31:0] CMD_RESET_ZEROIZE = 32'd5;

  // ---- Architectural stub state --------------------------------------------
  logic [31:0] status_q;
  logic [31:0] load_err_q;
  logic [31:0] img_len_q;
  logic [31:0] exit_kind_q;
  logic [31:0] fault_detail_q;
  logic [31:0] cycles_lo_q;
  logic [31:0] cycles_hi_q;
  logic [15:0] mem_high_water_q;
  logic [7:0]  caps_at_exit_q;
  logic [31:0] out_len_q;
  logic [31:0] out_read_idx_q;
  logic [31:0] zero_verified_q;

  logic        core_step_q;
  logic        core_run_q;

  assign core_step_o = core_step_q;
  assign core_run_o  = core_run_q;
  assign req_ready   = 1'b1; // single-cycle accept

  // Word-aligned offset for decode
  wire [15:0] word_off = {req_addr[15:2], 2'b00};

  // Combinational RO / RW read mux (LE 32-bit)
  always_comb begin
    req_rdata = 32'h0;
    unique case (word_off)
      OFF_MAGIC:   req_rdata = MAGIC_VAL;
      OFF_VERSION: req_rdata = VERSION_VAL;
      OFF_HW_CAPS: req_rdata = HW_CAPS_VAL;
      OFF_STATUS:  req_rdata = status_q;
      OFF_CMD:     req_rdata = 32'h0; // WO
      OFF_LOAD_ERR: req_rdata = load_err_q;
      OFF_IMG_LEN:  req_rdata = img_len_q;
      OFF_IMG_FIFO: req_rdata = 32'h0; // WO
      OFF_EXIT_KIND:    req_rdata = exit_kind_q;
      OFF_FAULT_DETAIL: req_rdata = fault_detail_q;
      OFF_CYCLES_LO:    req_rdata = cycles_lo_q;
      OFF_CYCLES_HI:    req_rdata = cycles_hi_q;
      // bits[15:0]=MEM_HIGH_WATER, bits[23:16]=CAPS_AT_EXIT (byte @ 0x0032)
      OFF_MEM_HIGH_WATER: req_rdata = {8'h0, caps_at_exit_q, mem_high_water_q};
      OFF_OUT_LEN:      req_rdata = out_len_q;
      OFF_OUT_READ_IDX: req_rdata = out_read_idx_q;
      OFF_OUT_DATA:     req_rdata = 32'h0; // stub empty out
      OFF_ZERO_VERIFIED: req_rdata = zero_verified_q;
      default: begin
        // CODE_DIGEST / OUT_DIGEST windows read as zero until SHA lands
        req_rdata = 32'h0;
      end
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      status_q         <= STATUS_IDLE;
      load_err_q       <= 32'h0;
      img_len_q        <= 32'h0;
      exit_kind_q      <= 32'h0;
      fault_detail_q   <= 32'h0;
      cycles_lo_q      <= 32'h0;
      cycles_hi_q      <= 32'h0;
      mem_high_water_q <= 16'h0;
      caps_at_exit_q   <= 8'h0;
      out_len_q        <= 32'h0;
      out_read_idx_q   <= 32'h0;
      zero_verified_q  <= 32'h0;
      core_step_q      <= 1'b0;
      core_run_q       <= 1'b0;
    end else begin
      // Default: clear one-cycle core strobes
      core_step_q <= 1'b0;
      core_run_q  <= 1'b0;

      if (req_valid && req_write && req_ready) begin
        unique case (word_off)
          OFF_IMG_LEN: begin
            img_len_q <= req_wdata;
          end
          OFF_OUT_READ_IDX: begin
            out_read_idx_q <= req_wdata;
          end
          OFF_IMG_FIFO: begin
            // Stub: discard stream bytes until load FSM lands
          end
          OFF_CMD: begin
            unique case (req_wdata)
              CMD_BEGIN_LOAD: begin
                // Legal from Idle or Disposed; stub stays Idle (no loading yet)
                if (status_q == STATUS_IDLE || status_q == STATUS_DISPOSED) begin
                  status_q        <= STATUS_IDLE;
                  zero_verified_q <= 32'h0;
                end
              end
              CMD_COMMIT_LOAD: begin
                // Stub: reject — remain non-runnable
                load_err_q <= 32'h1;
              end
              CMD_STEP: begin
                if (status_q == STATUS_LOADED || status_q == STATUS_RUNNING)
                  core_step_q <= 1'b1;
              end
              CMD_RUN: begin
                if (status_q == STATUS_LOADED)
                  core_run_q <= 1'b1;
              end
              CMD_RESET_ZEROIZE: begin
                // DEVICE.md: Idle + no image → stay Idle, ZERO_VERIFIED=0
                load_err_q       <= 32'h0;
                exit_kind_q      <= 32'h0;
                fault_detail_q   <= 32'h0;
                cycles_lo_q      <= 32'h0;
                cycles_hi_q      <= 32'h0;
                mem_high_water_q <= 16'h0;
                caps_at_exit_q   <= 8'h0;
                out_len_q        <= 32'h0;
                out_read_idx_q   <= 32'h0;
                img_len_q        <= 32'h0;
                if (status_q == STATUS_IDLE) begin
                  status_q        <= STATUS_IDLE;
                  zero_verified_q <= 32'h0;
                end else begin
                  zero_verified_q <= 32'h1;
                  status_q        <= STATUS_DISPOSED;
                end
              end
              default: begin
                // ignore unknown CMD
              end
            endcase
          end
          default: begin
            // RO / unmapped writes ignored
          end
        endcase
      end

      // Reflect core halt into STATUS when we eventually leave stub
      if (core_halted_i && (status_q == STATUS_RUNNING))
        status_q <= STATUS_DONE;

      // Keep core_idle_i referenced (lint) without changing STATUS yet
      if (core_idle_i && 1'b0)
        status_q <= status_q;
    end
  end

endmodule
