// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Registered-request CSR bridge for the BilISA device (`bil_bilisa_top`).
// Mirrors `bil_softcpu_req_bridge` timing: host_* is sampled once (IDLE -> WAIT),
// the response is held in RESP until the host drops host_valid. The BilISA top's
// stream/command/status/digest/debug ports are exposed as a word-addressed CSR
// map (docs/bilisa-host-bridge.md) so a LiteX / Wishbone wrapper can map it later.
//
// No change to `bil_bilisa_top` (BKART2 digests / tariff semantics untouched):
// this module only registers config, pulses begin/commit/run/zeroize, streams
// image bytes with ready/valid backpressure (a LD_DATA write holds host_ready low
// until the byte is accepted), and muxes read-only results.
//
// Accesses are 32-bit, word aligned (host_addr[1:0] ignored). Unmapped reads
// return 0; writes to read-only / unmapped words are ignored.

`timescale 1ns / 1ps

module bil_bilisa_req_bridge #(
    parameter int MAX_PAGES = 16,
    parameter int OUT_DEPTH = 4096,
    parameter int XL_M_MAX  = 16,
    parameter int XL_N_MAX  = 16,
    parameter int XL_K_MAX  = 64
) (
    input  logic        clk,
    input  logic        rst_n,

    // Host / fabric: hold host_* stable while host_valid until host_ready.
    input  logic        host_valid,
    input  logic        host_write,
    input  logic [15:0] host_addr,
    input  logic [31:0] host_wdata,
    output logic [31:0] host_rdata,
    output logic        host_ready,

    // Level interrupt: run finished (DONE) or latched error (ERR state).
    output logic        irq_o,
    output logic        idle_o
);

  // ---- CSR byte addresses (word aligned) ----------------------------------
  localparam logic [15:0] A_MAGIC     = 16'h0000;  // RO  0x42494C32 "BIL2"
  localparam logic [15:0] A_VERSION   = 16'h0004;  // RO  bridge map version (1)
  localparam logic [15:0] A_CTRL      = 16'h0008;  // WO  [0]begin [1]commit [2]run [3]zeroize (pulses)
  localparam logic [15:0] A_STATUS    = 16'h000C;  // RO  see below
  localparam logic [15:0] A_ERR       = 16'h0010;  // RO  err_o
  localparam logic [15:0] A_TARIFF    = 16'h0014;  // RW  [15:0]
  localparam logic [15:0] A_CAPS      = 16'h0018;  // RW  [7:0]
  localparam logic [15:0] A_ENTRY     = 16'h001C;  // RW
  localparam logic [15:0] A_MAXCYC_LO = 16'h0020;  // RW
  localparam logic [15:0] A_MAXCYC_HI = 16'h0024;  // RW
  localparam logic [15:0] A_MAX_OUT   = 16'h0028;  // RW
  localparam logic [15:0] A_MAX_PAGES = 16'h002C;  // RW  [15:0]
  localparam logic [15:0] A_LD_DATA   = 16'h0030;  // WO  [7:0] image byte (stalls until accepted)
  localparam logic [15:0] A_EXIT_KIND = 16'h0040;  // RO
  localparam logic [15:0] A_FAULT     = 16'h0044;  // RO  fault_kind
  localparam logic [15:0] A_FPAYLOAD  = 16'h0048;  // RO
  localparam logic [15:0] A_CYC_LO    = 16'h004C;  // RO
  localparam logic [15:0] A_CYC_HI    = 16'h0050;  // RO
  localparam logic [15:0] A_MEM_HW    = 16'h0054;  // RO
  localparam logic [15:0] A_CAPS_EXIT = 16'h0058;  // RO
  localparam logic [15:0] A_TARIFF_O  = 16'h005C;  // RO
  localparam logic [15:0] A_OUT_LEN   = 16'h0060;  // RO
  localparam logic [15:0] A_PC        = 16'h0064;  // RO  dbg_pc
  localparam logic [15:0] A_CODE_DIG  = 16'h0080;  // RO  8 words, word0 = digest bytes 0..3 (big-endian)
  localparam logic [15:0] A_OUT_DIG   = 16'h00A0;  // RO  8 words
  localparam logic [15:0] A_ART_DIG   = 16'h00C0;  // RO  8 words
  localparam logic [15:0] A_DBG_REG_SEL  = 16'h0100;  // RW [4:0]
  localparam logic [15:0] A_DBG_REG_DATA = 16'h0104;  // RO x[sel]
  localparam logic [15:0] A_DBG_MEM_ADDR = 16'h0108;  // RW
  localparam logic [15:0] A_DBG_MEM_DATA = 16'h010C;  // RO byte; read auto-increments MEM_ADDR
  localparam logic [15:0] A_DBG_OUT_ADDR = 16'h0110;  // RW
  localparam logic [15:0] A_DBG_OUT_DATA = 16'h0114;  // RO byte; read auto-increments OUT_ADDR

  localparam logic [3:0] ST_LOAD = 4'd2, ST_DONE = 4'd7, ST_ERR = 4'd8;

  typedef enum logic [1:0] { S_IDLE, S_WAIT, S_RESP } state_t;
  state_t state_q;

  // Latched request.
  logic        lat_write;
  logic [15:0] lat_addr;
  logic [31:0] lat_wdata;
  logic        ld_pend_q;       // LD_DATA byte presented to the top (ld_valid_i)
  logic        ld_drop_q;       // sticky: LD_DATA write dropped (not in LOAD)
  logic [31:0] rdata_hold_q;

  // Config / CSR registers.
  logic [15:0] tariff_q;
  logic [7:0]  caps_q;
  logic [31:0] entry_q;
  logic [63:0] maxcyc_q;
  logic [31:0] max_out_q;
  logic [15:0] max_pages_q;
  logic [4:0]  dbg_reg_q;
  logic [31:0] dbg_mem_a_q;
  logic [31:0] dbg_out_a_q;

  // One-cycle command pulses to the top.
  logic begin_q, commit_q, run_q, zero_q;

  // ---- BilISA top ---------------------------------------------------------
  logic        ld_ready;
  logic [3:0]  state_w;
  logic        busy_w, done_w, zero_ver_w;
  logic [15:0] err_w;
  logic [1:0]  exit_w;
  logic [15:0] fault_w;
  logic [31:0] fpay_w;
  logic [63:0] cycles_w;
  logic [15:0] hw_w;
  logic [7:0]  caps_exit_w;
  logic [15:0] tariff_o_w;
  logic [31:0] out_len_w;
  logic [255:0] code_dig_w, out_dig_w, art_dig_w;
  logic [31:0] dbg_reg_w, dbg_pc_w;
  logic [7:0]  dbg_mem_w, dbg_out_w;

  bil_bilisa_top #(
      .MAX_PAGES(MAX_PAGES), .OUT_DEPTH(OUT_DEPTH),
      .XL_M_MAX(XL_M_MAX), .XL_N_MAX(XL_N_MAX), .XL_K_MAX(XL_K_MAX)
  ) u_dev (
      .clk(clk), .rst_n(rst_n),
      .tariff_i(tariff_q), .caps_i(caps_q), .max_cycles_i(maxcyc_q),
      .max_out_i(max_out_q), .max_pages_i(max_pages_q), .entry_i(entry_q),
      .begin_i(begin_q), .commit_i(commit_q), .run_i(run_q), .zeroize_i(zero_q),
      .ld_valid_i(ld_pend_q), .ld_data_i(lat_wdata[7:0]), .ld_ready_o(ld_ready),
      .state_o(state_w), .busy_o(busy_w), .done_o(done_w), .err_o(err_w),
      .zero_verified_o(zero_ver_w),
      .exit_kind_o(exit_w), .fault_kind_o(fault_w), .fault_payload_o(fpay_w),
      .cycles_o(cycles_w), .mem_hw_o(hw_w), .caps_at_exit_o(caps_exit_w),
      .tariff_o(tariff_o_w), .out_len_o(out_len_w),
      .code_digest_o(code_dig_w), .out_digest_o(out_dig_w), .artifact_digest_o(art_dig_w),
      .dbg_reg_i(dbg_reg_q), .dbg_reg_o(dbg_reg_w), .dbg_pc_o(dbg_pc_w),
      .dbg_mem_addr_i(dbg_mem_a_q), .dbg_mem_o(dbg_mem_w),
      .dbg_out_addr_i(dbg_out_a_q), .dbg_out_o(dbg_out_w)
  );

  // STATUS: [3:0] state, [4] busy, [5] done, [6] zero_verified, [7] ld_ready,
  //         [8] ld_drop (sticky; cleared by begin/zeroize), [9] err_nonzero
  logic [31:0] status_w;
  assign status_w = {22'h0, (err_w != 16'h0), ld_drop_q, ld_ready, zero_ver_w, done_w, busy_w,
                     state_w};

  function automatic logic [31:0] dig_word(input logic [255:0] d, input logic [2:0] i);
    dig_word = d[255 - 32 * int'(i) -: 32];
  endfunction

  // Combinational read mux over the latched address (captured at WAIT).
  logic [31:0] rd_mux;
  always_comb begin
    rd_mux = 32'h0;
    unique case (lat_addr & 16'hFFFC)
      A_MAGIC:       rd_mux = 32'h42494C32;
      A_VERSION:     rd_mux = 32'd1;
      A_STATUS:      rd_mux = status_w;
      A_ERR:         rd_mux = {16'h0, err_w};
      A_TARIFF:      rd_mux = {16'h0, tariff_q};
      A_CAPS:        rd_mux = {24'h0, caps_q};
      A_ENTRY:       rd_mux = entry_q;
      A_MAXCYC_LO:   rd_mux = maxcyc_q[31:0];
      A_MAXCYC_HI:   rd_mux = maxcyc_q[63:32];
      A_MAX_OUT:     rd_mux = max_out_q;
      A_MAX_PAGES:   rd_mux = {16'h0, max_pages_q};
      A_EXIT_KIND:   rd_mux = {30'h0, exit_w};
      A_FAULT:       rd_mux = {16'h0, fault_w};
      A_FPAYLOAD:    rd_mux = fpay_w;
      A_CYC_LO:      rd_mux = cycles_w[31:0];
      A_CYC_HI:      rd_mux = cycles_w[63:32];
      A_MEM_HW:      rd_mux = {16'h0, hw_w};
      A_CAPS_EXIT:   rd_mux = {24'h0, caps_exit_w};
      A_TARIFF_O:    rd_mux = {16'h0, tariff_o_w};
      A_OUT_LEN:     rd_mux = out_len_w;
      A_PC:          rd_mux = dbg_pc_w;
      A_DBG_REG_SEL:  rd_mux = {27'h0, dbg_reg_q};
      A_DBG_REG_DATA: rd_mux = dbg_reg_w;
      A_DBG_MEM_ADDR: rd_mux = dbg_mem_a_q;
      A_DBG_MEM_DATA: rd_mux = {24'h0, dbg_mem_w};
      A_DBG_OUT_ADDR: rd_mux = dbg_out_a_q;
      A_DBG_OUT_DATA: rd_mux = {24'h0, dbg_out_w};
      default: begin
        if (lat_addr >= A_CODE_DIG && lat_addr < A_CODE_DIG + 16'h20)
          rd_mux = dig_word(code_dig_w, lat_addr[4:2]);
        else if (lat_addr >= A_OUT_DIG && lat_addr < A_OUT_DIG + 16'h20)
          rd_mux = dig_word(out_dig_w, lat_addr[4:2]);
        else if (lat_addr >= A_ART_DIG && lat_addr < A_ART_DIG + 16'h20)
          rd_mux = dig_word(art_dig_w, lat_addr[4:2]);
      end
    endcase
  end

  wire [15:0] la = lat_addr & 16'hFFFC;
  wire        lat_is_ld = lat_write && (la == A_LD_DATA);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q      <= S_IDLE;
      lat_write    <= 1'b0;
      lat_addr     <= '0;
      lat_wdata    <= '0;
      rdata_hold_q <= 32'h0;
      ld_pend_q    <= 1'b0;
      ld_drop_q    <= 1'b0;
      tariff_q     <= 16'd1;
      caps_q       <= '0;
      entry_q      <= '0;
      maxcyc_q     <= '0;
      max_out_q    <= '0;
      max_pages_q  <= '0;
      dbg_reg_q    <= '0;
      dbg_mem_a_q  <= '0;
      dbg_out_a_q  <= '0;
      begin_q <= 1'b0; commit_q <= 1'b0; run_q <= 1'b0; zero_q <= 1'b0;
    end else begin
      // Command pulses last exactly one cycle.
      begin_q  <= 1'b0;
      commit_q <= 1'b0;
      run_q    <= 1'b0;
      zero_q   <= 1'b0;

      unique case (state_q)
        S_IDLE: begin
          if (host_valid) begin
            lat_write <= host_write;
            lat_addr  <= host_addr;
            lat_wdata <= host_wdata;
            // LD_DATA write: present the byte to the top from the next cycle.
            ld_pend_q <= host_write && ((host_addr & 16'hFFFC) == A_LD_DATA);
            state_q   <= S_WAIT;
          end
        end

        S_WAIT: begin
          if (lat_is_ld) begin
            if (ld_ready) begin             // accepted by the top at this edge
              ld_pend_q <= 1'b0;
              state_q   <= S_RESP;
            end else if (state_w != ST_LOAD) begin  // would never be accepted: drop, don't hang
              ld_pend_q <= 1'b0;
              ld_drop_q <= 1'b1;
              state_q   <= S_RESP;
            end
            rdata_hold_q <= 32'h0;
          end else begin
            rdata_hold_q <= lat_write ? 32'h0 : rd_mux;
            if (lat_write) begin
              unique case (la)
                A_CTRL: begin
                  begin_q  <= lat_wdata[0];
                  commit_q <= lat_wdata[1];
                  run_q    <= lat_wdata[2];
                  zero_q   <= lat_wdata[3];
                  if (lat_wdata[0] || lat_wdata[3]) ld_drop_q <= 1'b0;
                end
                A_TARIFF:      tariff_q    <= lat_wdata[15:0];
                A_CAPS:        caps_q      <= lat_wdata[7:0];
                A_ENTRY:       entry_q     <= lat_wdata;
                A_MAXCYC_LO:   maxcyc_q[31:0]  <= lat_wdata;
                A_MAXCYC_HI:   maxcyc_q[63:32] <= lat_wdata;
                A_MAX_OUT:     max_out_q   <= lat_wdata;
                A_MAX_PAGES:   max_pages_q <= lat_wdata[15:0];
                A_DBG_REG_SEL:  dbg_reg_q   <= lat_wdata[4:0];
                A_DBG_MEM_ADDR: dbg_mem_a_q <= lat_wdata;
                A_DBG_OUT_ADDR: dbg_out_a_q <= lat_wdata;
                default: ;
              endcase
            end else begin
              // Auto-increment after a data-window read.
              if (la == A_DBG_MEM_DATA) dbg_mem_a_q <= dbg_mem_a_q + 32'd1;
              if (la == A_DBG_OUT_DATA) dbg_out_a_q <= dbg_out_a_q + 32'd1;
            end
            state_q <= S_RESP;
          end
        end

        S_RESP: begin
          // Hold host_ready until the host deasserts valid (classic handoff).
          if (!host_valid) begin
            // Release payloads only after the handshake, including dropped loads.
            lat_wdata <= '0;
            rdata_hold_q <= '0;
            state_q <= S_IDLE;
          end
        end

        default: state_q <= S_IDLE;
      endcase
    end
  end

  assign host_rdata = rdata_hold_q;
  assign host_ready = (state_q == S_RESP);
  assign irq_o      = done_w || (state_w == ST_ERR);
  assign idle_o     = (state_q == S_IDLE) && !busy_w;

endmodule
