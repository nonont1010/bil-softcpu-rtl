// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA `bilisa/2` device (3A M4), simulation-first. Parallel to — and
// independent of — the SoftISA MMIO device (`bil_softcpu_top`): shares only
// `bil_sha256`. Lifecycle (hardware twin of the C `bil_bilisa_init/run/zeroize`
// plus the host-side BKART2 digest):
//
//   begin_i    validate budget, zeroize RAM + out buffer, load cfg into the core
//   ld_*       stream the code image (also fed to SHA-256 -> code_digest)
//   commit_i   validate image (entry/len/align/caps), finalize code_digest
//   run_i      retire until Halt / BudgetExceeded / Fault
//   (auto)     out_digest = SHA(out bytes); artifact_digest = SHA(BKART2 framing)
//   zeroize_i  dispose: clear RAM / out buffer / registers / account
//
// Config inputs (tariff, caps, budget, entry) are sampled on `begin_i`.
// `tariff_id = 1` (flat-1) and `tariff_id = 2` (XL pulse + int8 tile) are
// accepted; other tariffs are rejected with ERR_TARIFF. Memory is a plain byte
// array with combinational reads (sim-first; not BRAM-mapped, not synthesized
// by `make -C synth`).
//
// `err_o` codes: BKART2 fault codes (2 PC_OOB, 3 MEM_OOB) for a bad image,
// plus RTL-only 0x100 (config exceeds MAX_PAGES/OUT_DEPTH), 0x101 (bad caps),
// 0x102 (unsupported tariff).

`timescale 1ns / 1ps

module bil_bilisa_top #(
    parameter int MAX_PAGES = 16,    // RAM pages (power of two, <= 256)
    parameter int OUT_DEPTH = 4096   // out buffer bytes (power of two)
) (
    input  logic         clk,
    input  logic         rst_n,

    // configuration (sampled on begin_i)
    input  logic [15:0]  tariff_i,
    input  logic [7:0]   caps_i,
    input  logic [63:0]  max_cycles_i,
    input  logic [31:0]  max_out_i,
    input  logic [15:0]  max_pages_i,
    input  logic [31:0]  entry_i,

    // commands (1-cycle pulses; ignored while busy)
    input  logic         begin_i,
    input  logic         commit_i,
    input  logic         run_i,
    input  logic         zeroize_i,

    // image byte stream
    input  logic         ld_valid_i,
    input  logic [7:0]   ld_data_i,
    output logic         ld_ready_o,

    // status
    output logic [3:0]   state_o,       // see ST_* below
    output logic         busy_o,
    output logic         done_o,
    output logic [15:0]  err_o,

    // results (valid when done_o)
    output logic [1:0]   exit_kind_o,
    output logic [15:0]  fault_kind_o,
    output logic [31:0]  fault_payload_o,
    output logic [63:0]  cycles_o,
    output logic [15:0]  mem_hw_o,
    output logic [7:0]   caps_at_exit_o,
    output logic [15:0]  tariff_o,
    output logic [31:0]  out_len_o,
    output logic [255:0] code_digest_o,
    output logic [255:0] out_digest_o,
    output logic [255:0] artifact_digest_o,

    // debug reads (architectural end-state, residue probes)
    input  logic [4:0]   dbg_reg_i,
    output logic [31:0]  dbg_reg_o,
    output logic [31:0]  dbg_pc_o,
    input  logic [31:0]  dbg_mem_addr_i,
    output logic [7:0]   dbg_mem_o,
    input  logic [31:0]  dbg_out_addr_i,
    output logic [7:0]   dbg_out_o
);

  // coarse status codes for state_o
  localparam logic [3:0] ST_IDLE = 4'd0, ST_CLEAR = 4'd1, ST_LOAD = 4'd2, ST_COMMIT = 4'd3,
                         ST_LOADED = 4'd4, ST_RUN = 4'd5, ST_DIGEST = 4'd6, ST_DONE = 4'd7,
                         ST_ERR = 4'd8;

  localparam int MEM_BYTES = MAX_PAGES * 4096;
  localparam int RAM_AW    = $clog2(MEM_BYTES);
  localparam int OUT_AW    = $clog2(OUT_DEPTH);

  if (MAX_PAGES < 1 || MAX_PAGES > 256 || (MAX_PAGES & (MAX_PAGES - 1)) != 0) begin : g_chk_pages
    $error("MAX_PAGES must be a power of two in 1..256");
  end
  if (OUT_DEPTH < 4 || (OUT_DEPTH & (OUT_DEPTH - 1)) != 0) begin : g_chk_out
    $error("OUT_DEPTH must be a power of two >= 4");
  end

  typedef enum logic [4:0] {
    T_IDLE, T_CLEAR, T_LOAD, T_COMMIT, T_CFIN, T_LOADED, T_RUN,
    T_OINIT, T_OPUSH, T_OLAST, T_OFIN,
    T_AINIT, T_APUSH, T_ALAST, T_AFIN,
    T_DONE, T_ERR
  } tst_e;

  tst_e st_q;

  // ---- core -------------------------------------------------------------------
  logic        begin_fire, zero_fire, commit_fire, run_fire, accept;
  logic        core_init, core_done;
  logic [31:0] core_entry;
  logic [7:0]  core_caps_i, core_caps;
  logic [63:0] core_max_cycles;
  logic [31:0] core_max_out;
  logic [15:0] core_max_pages;
  logic [1:0]  core_exit;
  logic [15:0] core_fkind;
  logic [31:0] core_fpay, core_pc, core_out_len, core_mem_bytes;
  logic [63:0] core_cycles;
  logic [15:0] core_hw;

  logic [31:0] if_addr, if_data, rd_addr, rd_data, wr_addr, wr_data;
  logic        wr_en;
  logic [3:0]  wr_be;
  logic              core_out_we;
  logic [OUT_AW-1:0] core_out_waddr;
  logic [7:0]        core_out_wdata;

  logic [15:0] core_tariff_i;

  bil_bilisa_core #(.OUT_AW(OUT_AW)) u_core (
      .clk(clk), .rst_n(rst_n),
      .init_i(core_init), .entry_i(core_entry), .caps_i(core_caps_i),
      .tariff_i(core_tariff_i),
      .max_cycles_i(core_max_cycles), .max_out_i(core_max_out), .max_pages_i(core_max_pages),
      .run_i(run_fire),
      .done_o(core_done), .exit_kind_o(core_exit), .fault_kind_o(core_fkind),
      .fault_payload_o(core_fpay), .cycles_o(core_cycles), .hw_o(core_hw),
      .caps_o(core_caps), .pc_o(core_pc), .out_len_o(core_out_len),
      .mem_bytes_o(core_mem_bytes),
      .dbg_reg_i(dbg_reg_i), .dbg_reg_o(dbg_reg_o),
      .if_addr_o(if_addr), .if_data_i(if_data), .rd_addr_o(rd_addr), .rd_data_i(rd_data),
      .wr_en_o(wr_en), .wr_addr_o(wr_addr), .wr_data_o(wr_data), .wr_be_o(wr_be),
      .out_we_o(core_out_we), .out_waddr_o(core_out_waddr), .out_wdata_o(core_out_wdata)
  );

  // ---- SHA-256 ------------------------------------------------------------------
  logic         sha_init, sha_valid, sha_last, sha_ready, sha_done;
  logic [7:0]   sha_data;
  logic [255:0] sha_digest;

  bil_sha256 u_sha (
      .clk(clk), .rst_n(rst_n),
      .init_i(sha_init), .data_valid_i(sha_valid), .data_i(sha_data), .last_i(sha_last),
      .ready_o(sha_ready), .done_o(sha_done), .digest_o(sha_digest)
  );

  // ---- memories -----------------------------------------------------------------
  logic [7:0] mem  [0:MEM_BYTES-1];
  logic [7:0] outb [0:OUT_DEPTH-1];

  always_comb begin
    for (int i = 0; i < 4; i++) begin
      if_data[8*i +: 8] = mem[RAM_AW'(if_addr + 32'(i))];
      rd_data[8*i +: 8] = mem[RAM_AW'(rd_addr + 32'(i))];
    end
  end

  assign dbg_mem_o = mem[dbg_mem_addr_i[RAM_AW-1:0]];
  assign dbg_out_o = outb[dbg_out_addr_i[OUT_AW-1:0]];
  assign dbg_pc_o  = core_pc;

  // ---- controller datapath ----------------------------------------------------------
  logic [31:0]  clr_cnt_q, clr_n_q, ld_cnt_q, idx_q;
  logic         zeroizing_q;
  logic [15:0]  err_q, tariff_q;
  logic [255:0] code_digest_q, out_digest_q, art_digest_q;
  logic [31:0]  entry_q;
  logic [7:0]   caps_cfg_q;

  assign accept = (st_q == T_IDLE) || (st_q == T_LOAD) || (st_q == T_LOADED) ||
                  (st_q == T_DONE) || (st_q == T_ERR);
  assign begin_fire  = begin_i && accept;
  assign zero_fire   = zeroize_i && accept && !begin_i;
  assign commit_fire = commit_i && (st_q == T_LOAD);
  assign run_fire    = run_i && (st_q == T_LOADED);

  assign core_init       = begin_fire || zero_fire;
  assign core_entry      = zero_fire ? 32'h0 : entry_i;
  assign core_caps_i     = zero_fire ? 8'h0 : caps_i;
  assign core_tariff_i   = zero_fire ? 16'd1 : tariff_i;
  assign core_max_cycles = zero_fire ? 64'h0 : max_cycles_i;
  assign core_max_out    = zero_fire ? 32'h0 : max_out_i;
  assign core_max_pages  = zero_fire ? 16'h0 : max_pages_i;

  // begin-time validation (C `bil_bilisa_init_tariff` order: tariff, pages)
  logic [15:0] begin_err;
  always_comb begin
    begin_err = 16'h0;
    if (tariff_i != 16'd1 && tariff_i != 16'd2)                begin_err = 16'h102;
    else if (max_pages_i == 16'd0 || max_pages_i > 16'd256)    begin_err = 16'd3;
    else if (32'(max_pages_i) > 32'(MAX_PAGES) || max_out_i > 32'(OUT_DEPTH))
                                                               begin_err = 16'h100;
  end

  // commit-time validation (C order: entry<len, len<=mem, alignment, caps)
  logic [15:0] commit_err;
  always_comb begin
    commit_err = 16'h0;
    if (ld_cnt_q != 32'h0 && entry_q >= ld_cnt_q)  commit_err = 16'd2;
    else if (ld_cnt_q > core_mem_bytes)            commit_err = 16'd3;
    else if (entry_q[1:0] != 2'b00)                commit_err = 16'd2;
    else if (caps_cfg_q > 8'd2)                    commit_err = 16'h101;
  end

  // ---- BKART2 header bytes (30) -------------------------------------------------------
  logic [15:0] art_fault;
  assign art_fault = (core_exit == 2'd2) ? core_fkind : 16'h0;

  function automatic logic [7:0] hdr_byte(input logic [4:0] i);
    unique case (i)
      5'd0:  return 8'h42;  // 'B'
      5'd1:  return 8'h4B;  // 'K'
      5'd2:  return 8'h41;  // 'A'
      5'd3:  return 8'h52;  // 'R'
      5'd4:  return 8'h54;  // 'T'
      5'd5:  return 8'h32;  // '2'
      5'd6:  return 8'h00;
      5'd7:  return 8'h02;  // isa_id u32 LE = 2
      5'd8, 5'd9, 5'd10: return 8'h00;
      5'd11: return 8'h02;  // isa_version u16 = 2
      5'd12: return 8'h00;
      5'd13: return tariff_q[7:0];
      5'd14: return tariff_q[15:8];
      5'd15: return art_fault[7:0];
      5'd16: return art_fault[15:8];
      5'd17: return {6'b0, core_exit};
      5'd18, 5'd19, 5'd20, 5'd21, 5'd22, 5'd23, 5'd24, 5'd25:
             return core_cycles[8*(int'(i) - 18) +: 8];
      default: return core_out_len[8*(int'(i) - 26) +: 8]; // 26..29
    endcase
  endfunction

  // ---- SHA feed ------------------------------------------------------------------------
  logic [31:0] a_total, a_off1, a_off2;
  logic [7:0]  a_byte;
  logic [31:0] a_rel;
  assign a_off1  = 32'd30 + core_out_len;
  assign a_off2  = a_off1 + 32'd32;
  assign a_total = a_off2 + 32'd32;

  always_comb begin
    a_rel  = 32'h0;
    a_byte = 8'h00;
    if (idx_q < 32'd30) begin
      a_byte = hdr_byte(idx_q[4:0]);
    end else if (idx_q < a_off1) begin
      a_byte = outb[OUT_AW'(idx_q - 32'd30)];
    end else if (idx_q < a_off2) begin
      a_rel  = idx_q - a_off1;
      a_byte = code_digest_q[8*(31 - int'(a_rel[4:0])) +: 8];
    end else begin
      a_rel  = idx_q - a_off2;
      a_byte = out_digest_q[8*(31 - int'(a_rel[4:0])) +: 8];
    end
  end

  always_comb begin
    sha_init  = begin_fire || (st_q == T_OINIT) || (st_q == T_AINIT);
    sha_valid = 1'b0;
    sha_last  = 1'b0;
    sha_data  = 8'h00;
    unique case (st_q)
      T_LOAD:   begin sha_valid = ld_valid_i && sha_ready && !commit_i; sha_data = ld_data_i; end
      T_COMMIT: sha_last = sha_ready;
      T_OPUSH:  begin sha_valid = sha_ready && (idx_q < core_out_len);
                      sha_data = outb[OUT_AW'(idx_q)]; end
      T_OLAST:  sha_last = sha_ready;
      T_APUSH:  begin sha_valid = sha_ready && (idx_q < a_total); sha_data = a_byte; end
      T_ALAST:  sha_last = sha_ready;
      default: ;
    endcase
  end

  assign ld_ready_o = (st_q == T_LOAD) && sha_ready && !commit_i;

  // ---- memory write arbitration ---------------------------------------------------------
  wire clr_active  = (st_q == T_CLEAR);
  wire clr_mem_we  = clr_active && (clr_cnt_q < 32'(MEM_BYTES));
  wire clr_out_we  = clr_active && (clr_cnt_q < 32'(OUT_DEPTH));
  wire ld_we       = ld_valid_i && ld_ready_o && (ld_cnt_q < core_mem_bytes) &&
                     (ld_cnt_q < 32'(MEM_BYTES));

  always_ff @(posedge clk) begin
    if (clr_mem_we) begin
      mem[RAM_AW'(clr_cnt_q)] <= 8'h00;
    end else if (ld_we) begin
      mem[RAM_AW'(ld_cnt_q)] <= ld_data_i;
    end else if (wr_en) begin
      for (int i = 0; i < 4; i++)
        if (wr_be[i]) mem[RAM_AW'(wr_addr + 32'(i))] <= wr_data[8*i +: 8];
    end
    if (clr_out_we)       outb[OUT_AW'(clr_cnt_q)] <= 8'h00;
    else if (core_out_we) outb[core_out_waddr]     <= core_out_wdata;
  end

  // ---- controller FSM ----------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q <= T_IDLE;
      clr_cnt_q <= '0; clr_n_q <= '0; ld_cnt_q <= '0; idx_q <= '0;
      zeroizing_q <= 1'b0;
      err_q <= '0; tariff_q <= 16'd1;
      code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
      entry_q <= '0; caps_cfg_q <= '0;
    end else if (begin_fire) begin
      err_q <= begin_err;
      tariff_q <= tariff_i;
      entry_q <= entry_i;
      caps_cfg_q <= caps_i;
      ld_cnt_q <= '0; idx_q <= '0; clr_cnt_q <= '0;
      code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
      zeroizing_q <= 1'b0;
      if (begin_err != 16'h0) begin
        st_q <= T_ERR;
      end else begin
        clr_n_q <= (32'(max_pages_i) << 12) > 32'(OUT_DEPTH) ? (32'(max_pages_i) << 12)
                                                              : 32'(OUT_DEPTH);
        st_q <= T_CLEAR;
      end
    end else if (zero_fire) begin
      err_q <= '0;
      ld_cnt_q <= '0; idx_q <= '0; clr_cnt_q <= '0;
      code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
      entry_q <= '0; caps_cfg_q <= '0;
      zeroizing_q <= 1'b1;
      clr_n_q <= (core_mem_bytes > 32'(OUT_DEPTH)) ? core_mem_bytes : 32'(OUT_DEPTH);
      st_q <= T_CLEAR;
    end else begin
      unique case (st_q)
        T_IDLE: ;

        T_CLEAR: begin
          clr_cnt_q <= clr_cnt_q + 32'd1;
          if (clr_cnt_q + 32'd1 >= clr_n_q) st_q <= zeroizing_q ? T_IDLE : T_LOAD;
        end

        T_LOAD: begin
          if (commit_fire) begin
            if (commit_err != 16'h0) begin
              err_q <= commit_err;
              st_q  <= T_ERR;
            end else begin
              st_q <= T_COMMIT;
            end
          end else if (ld_valid_i && ld_ready_o) begin
            ld_cnt_q <= ld_cnt_q + 32'd1;
          end
        end

        T_COMMIT: if (sha_ready) st_q <= T_CFIN;
        T_CFIN: if (sha_done) begin
          code_digest_q <= sha_digest;
          st_q <= T_LOADED;
        end

        T_LOADED: if (run_fire) st_q <= T_RUN;

        T_RUN: if (core_done) begin
          idx_q <= '0;
          st_q  <= T_OINIT;
        end

        T_OINIT: st_q <= T_OPUSH;
        T_OPUSH: begin
          if (idx_q < core_out_len) begin
            if (sha_ready) idx_q <= idx_q + 32'd1;
          end else begin
            st_q <= T_OLAST;
          end
        end
        T_OLAST: if (sha_ready) st_q <= T_OFIN;
        T_OFIN: if (sha_done) begin
          out_digest_q <= sha_digest;
          idx_q <= '0;
          st_q  <= T_AINIT;
        end

        T_AINIT: st_q <= T_APUSH;
        T_APUSH: begin
          if (idx_q < a_total) begin
            if (sha_ready) idx_q <= idx_q + 32'd1;
          end else begin
            st_q <= T_ALAST;
          end
        end
        T_ALAST: if (sha_ready) st_q <= T_AFIN;
        T_AFIN: if (sha_done) begin
          art_digest_q <= sha_digest;
          st_q <= T_DONE;
        end

        T_DONE, T_ERR: ;
        default: st_q <= T_IDLE;
      endcase
    end
  end

  // ---- outputs ------------------------------------------------------------------------------
  always_comb begin
    unique case (st_q)
      T_IDLE:  state_o = ST_IDLE;
      T_CLEAR: state_o = ST_CLEAR;
      T_LOAD:  state_o = ST_LOAD;
      T_COMMIT, T_CFIN: state_o = ST_COMMIT;
      T_LOADED: state_o = ST_LOADED;
      T_RUN:   state_o = ST_RUN;
      T_OINIT, T_OPUSH, T_OLAST, T_OFIN, T_AINIT, T_APUSH, T_ALAST, T_AFIN: state_o = ST_DIGEST;
      T_DONE:  state_o = ST_DONE;
      default: state_o = ST_ERR;
    endcase
  end

  assign busy_o  = (st_q == T_CLEAR) || (st_q == T_COMMIT) || (st_q == T_CFIN) ||
                   (st_q == T_RUN) || (state_o == ST_DIGEST);
  assign done_o  = (st_q == T_DONE);
  assign err_o   = err_q;

  assign exit_kind_o       = core_exit;
  assign fault_kind_o      = art_fault;
  assign fault_payload_o   = core_fpay;
  assign cycles_o          = core_cycles;
  assign mem_hw_o          = core_hw;
  assign caps_at_exit_o    = core_caps;
  assign tariff_o          = tariff_q;
  assign out_len_o         = core_out_len;
  assign code_digest_o     = code_digest_q;
  assign out_digest_o      = out_digest_q;
  assign artifact_digest_o = art_digest_q;

endmodule
