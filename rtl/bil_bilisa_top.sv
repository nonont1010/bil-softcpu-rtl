// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// BilISA `bilisa/2` device (3A M4 + M5 FPGA path). Parallel to — and
// independent of — the SoftISA MMIO device (`bil_softcpu_top`): shares only
// `bil_sha256`. Lifecycle (hardware twin of the C `bil_bilisa_init/run/zeroize`
// plus the host-side BKART2 digest):
//
//   begin_i    validate budget, zeroize RAM + out buffer, load cfg into the core
//   ld_*       stream the code image (also fed to SHA-256 -> code_digest)
//   commit_i   validate image (entry/len/align/caps), finalize code_digest
//   run_i      retire until Halt / BudgetExceeded / Fault
//   (auto)     out_digest = SHA(out bytes); artifact_digest = SHA(BKART2 framing)
//   zeroize_i  dispose: dirty-page RAM clear + out clear + readback verify
//
// M5: guest RAM is banked BRAM (`bil_bilisa_mem`, 1-cycle sync read). Out buffer
// stays a byte array (combo read; sized small for synth). `zero_verified_o` is
// set after a successful dispose verify. Base-and-bound remains the acct
// `max_pages` / `mem_bytes` check (no MMU).
//
// `err_o` codes: BKART2 fault codes (2 PC_OOB, 3 MEM_OOB) for a bad image,
// plus RTL-only 0x100 (config exceeds MAX_PAGES/OUT_DEPTH), 0x101 (bad caps),
// 0x102 (unsupported tariff).

`timescale 1ns / 1ps

module bil_bilisa_top #(
    // Defaults match synth (Yosys elaborates at parse). Sim overrides via -G.
    parameter int MAX_PAGES = 1,
    parameter int OUT_DEPTH = 256,
    parameter int XL_M_MAX  = 2,
    parameter int XL_N_MAX  = 2,
    parameter int XL_K_MAX  = 8,
    parameter int XL_ARRAY  = 0,
    parameter int XL_BRAM   = 0,
    parameter int XL_PE_R   = 4,
    parameter int XL_PE_C   = 4,
    parameter int PIPE_SCALAR = 0
) (
    input  logic         clk,
    input  logic         rst_n,

    input  logic [15:0]  tariff_i,
    input  logic [7:0]   caps_i,
    input  logic [63:0]  max_cycles_i,
    input  logic [31:0]  max_out_i,
    input  logic [15:0]  max_pages_i,
    input  logic [31:0]  entry_i,

    input  logic         begin_i,
    input  logic         commit_i,
    input  logic         run_i,
    input  logic         zeroize_i,

    input  logic         ld_valid_i,
    input  logic [7:0]   ld_data_i,
    output logic         ld_ready_o,

    output logic [3:0]   state_o,
    output logic         busy_o,
    output logic         done_o,
    output logic [15:0]  err_o,
    output logic         zero_verified_o,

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

    input  logic [4:0]   dbg_reg_i,
    output logic [31:0]  dbg_reg_o,
    output logic [31:0]  dbg_pc_o,
    input  logic [31:0]  dbg_mem_addr_i,
    output logic [7:0]   dbg_mem_o,
    input  logic [31:0]  dbg_out_addr_i,
    output logic [7:0]   dbg_out_o,

    // Retire / store trace (observation only; used by `make -C sim bilisa-dpi`).
    // retire_o: one clock per architectural retire (see bil_bilisa_core).
    // trc_*: the core's guest-RAM write and out-buffer write strobes, valid in the
    // clock BEFORE the edge that commits them (sample pre-posedge).
    output logic         retire_o,
    output logic         trc_wr_en_o,
    output logic [31:0]  trc_wr_addr_o,
    output logic [31:0]  trc_wr_data_o,
    output logic [3:0]   trc_wr_be_o,
    output logic         trc_out_we_o,
    output logic [31:0]  trc_out_waddr_o,
    output logic [7:0]   trc_out_wdata_o
);

  localparam logic [3:0] ST_IDLE = 4'd0, ST_CLEAR = 4'd1, ST_LOAD = 4'd2, ST_COMMIT = 4'd3,
                         ST_LOADED = 4'd4, ST_RUN = 4'd5, ST_DIGEST = 4'd6, ST_DONE = 4'd7,
                         ST_ERR = 4'd8;

  localparam int MEM_BYTES = MAX_PAGES * 4096;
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
    T_VREQ, T_VCHK,
    T_DONE, T_ERR
  } tst_e;

  tst_e st_q;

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

  // Even with no dirty RAM pages, sweep every row of each tile bank.
  // A 2x2 PE array at 16x16x64 has 512 rows, versus 256 output bytes.
  localparam int MB = (XL_M_MAX + XL_PE_R - 1) / XL_PE_R;
  localparam int NB = (XL_N_MAX + XL_PE_C - 1) / XL_PE_C;
  localparam int AB_ROWS = ((MB > NB) ? MB : NB) * XL_K_MAX;
  localparam int TILE_ROWS = (AB_ROWS > MB * NB) ? AB_ROWS : MB * NB;
  localparam int CLEAR_ROWS = (XL_BRAM != 0 && TILE_ROWS > OUT_DEPTH) ? TILE_ROWS : OUT_DEPTH;
  logic [31:0] clr_cnt_q;
  logic        clr_out_phase_q;

  bil_bilisa_core #(
      .OUT_AW(OUT_AW), .XL_M_MAX(XL_M_MAX), .XL_N_MAX(XL_N_MAX), .XL_K_MAX(XL_K_MAX),
      .XL_ARRAY(XL_ARRAY), .XL_BRAM(XL_BRAM), .XL_PE_R(XL_PE_R), .XL_PE_C(XL_PE_C),
      .PIPE_SCALAR(PIPE_SCALAR)
  ) u_core (
      .clk(clk), .rst_n(rst_n),
      .scrub_i((st_q == T_CLEAR) && clr_out_phase_q), .scrub_row_i(clr_cnt_q),
      .init_i(core_init), .entry_i(core_entry), .caps_i(core_caps_i),
      .tariff_i(core_tariff_i),
      .max_cycles_i(core_max_cycles), .max_out_i(core_max_out), .max_pages_i(core_max_pages),
      .run_i(run_fire),
      .done_o(core_done), .retire_o(retire_o), .exit_kind_o(core_exit), .fault_kind_o(core_fkind),
      .fault_payload_o(core_fpay), .cycles_o(core_cycles), .hw_o(core_hw),
      .caps_o(core_caps), .pc_o(core_pc), .out_len_o(core_out_len),
      .mem_bytes_o(core_mem_bytes),
      .dbg_reg_i(dbg_reg_i), .dbg_reg_o(dbg_reg_o),
      .if_addr_o(if_addr), .if_data_i(if_data), .rd_addr_o(rd_addr), .rd_data_i(rd_data),
      .wr_en_o(wr_en), .wr_addr_o(wr_addr), .wr_data_o(wr_data), .wr_be_o(wr_be),
      .out_we_o(core_out_we), .out_waddr_o(core_out_waddr), .out_wdata_o(core_out_wdata)
  );

  logic         sha_init, sha_valid, sha_last, sha_ready, sha_done;
  logic [7:0]   sha_data;
  logic [255:0] sha_digest;

  bil_sha256 u_sha (
      .clk(clk), .rst_n(rst_n),
      .init_i(sha_init), .data_valid_i(sha_valid), .data_i(sha_data), .last_i(sha_last),
      .ready_o(sha_ready), .done_o(sha_done), .digest_o(sha_digest)
  );

  // ---- guest RAM (banked BRAM) + dirty pages ------------------------------------
  logic        clr_mem_we, ld_we;
  logic        dirty_set_all_q, dirty_clr_page_q, dirty_clr_all_q;
  logic [7:0]  dirty_clr_idx_q;
  logic [15:0] dirty_pages_cfg_q;
  logic [31:0] clr_addr, ld_addr, ver_addr;
  logic [7:0]  ver_data;
  logic [MAX_PAGES-1:0] dirty_bits;

  bil_bilisa_mem #(.MAX_PAGES(MAX_PAGES)) u_mem (
      .clk(clk), .rst_n(rst_n),
      .if_addr_i(if_addr), .if_data_o(if_data),
      .rd_addr_i(rd_addr), .rd_data_o(rd_data),
      .wr_en_i(wr_en && (st_q == T_RUN)), .wr_addr_i(wr_addr), .wr_data_i(wr_data), .wr_be_i(wr_be),
      .ld_we_i(ld_we), .ld_addr_i(ld_addr), .ld_data_i(ld_data_i),
      .clr_we_i(clr_mem_we), .clr_addr_i(clr_addr),
      .ver_addr_i(ver_addr), .ver_data_o(ver_data),
      .dbg_addr_i(dbg_mem_addr_i), .dbg_data_o(dbg_mem_o),
      .dirty_set_all_i(dirty_set_all_q), .dirty_pages_i(dirty_pages_cfg_q),
      .dirty_clr_page_i(dirty_clr_page_q), .dirty_clr_idx_i(dirty_clr_idx_q),
      .dirty_clr_all_i(dirty_clr_all_q), .dirty_o(dirty_bits)
  );

  assign dbg_pc_o = core_pc;

  assign trc_wr_en_o     = wr_en && (st_q == T_RUN);
  assign trc_wr_addr_o   = wr_addr;
  assign trc_wr_data_o   = wr_data;
  assign trc_wr_be_o     = wr_be;
  assign trc_out_we_o    = core_out_we;
  assign trc_out_waddr_o = 32'(core_out_waddr);
  assign trc_out_wdata_o = core_out_wdata;

  // ---- out buffer (balanced binary mux tree; avoids O(N) chain & sv2v sens) ---
  logic [7:0] outb [0:OUT_DEPTH-1];
  logic       clr_out_we;
  logic [OUT_AW-1:0] out_raddr;
  logic [7:0]        out_rdata;

  /* verilator lint_off UNOPTFLAT */
  logic [7:0] rd_node [1:2*OUT_DEPTH-1];
  /* verilator lint_on UNOPTFLAT */
  genvar gi;
  generate
    for (gi = 0; gi < OUT_DEPTH; gi++) begin : g_outb_leaf
      assign rd_node[OUT_DEPTH + gi] = outb[gi];
    end
    for (gi = 1; gi < OUT_DEPTH; gi++) begin : g_outb_mux
      localparam int LVL = $clog2(gi + 1) - 1;
      localparam int BIT = OUT_AW - 1 - LVL;
      assign rd_node[gi] = out_raddr[BIT] ? rd_node[2 * gi + 1] : rd_node[2 * gi];
    end
  endgenerate
  assign out_rdata = rd_node[1];
  assign dbg_out_o = out_rdata;

  always_ff @(posedge clk) begin
    if (clr_out_we)       outb[OUT_AW'(clr_addr)] <= 8'h00;
    else if (core_out_we) outb[core_out_waddr]    <= core_out_wdata;
  end

  // ---- controller ---------------------------------------------------------------
  logic [31:0]  ld_cnt_q, idx_q;
  logic         zeroizing_q, zfail_q, zero_verified_q;
  logic [15:0]  err_q, tariff_q;
  logic [255:0] code_digest_q, out_digest_q, art_digest_q;
  logic [31:0]  entry_q;
  logic [7:0]   caps_cfg_q;
  logic [7:0]   zpage_q;
  logic [MAX_PAGES-1:0] zdirty_q;
  logic [31:0]  zmem_q;

  assign zero_verified_o = zero_verified_q;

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

  logic [15:0] begin_err;
  always_comb begin
    begin_err = 16'h0;
    if (tariff_i != 16'd1 && tariff_i != 16'd2)                begin_err = 16'h102;
    else if (max_pages_i == 16'd0 || max_pages_i > 16'd256)    begin_err = 16'd3;
    else if (32'(max_pages_i) > 32'(MAX_PAGES) || max_out_i > 32'(OUT_DEPTH))
                                                               begin_err = 16'h100;
  end

  logic [15:0] commit_err;
  always_comb begin
    commit_err = 16'h0;
    if (ld_cnt_q != 32'h0 && entry_q >= ld_cnt_q)  commit_err = 16'd2;
    else if (ld_cnt_q > core_mem_bytes)            commit_err = 16'd3;
    else if (entry_q[1:0] != 2'b00)                commit_err = 16'd2;
    else if (caps_cfg_q > 8'd2)                    commit_err = 16'h101;
  end

  logic [15:0] art_fault;
  assign art_fault = (core_exit == 2'd2) ? core_fkind : 16'h0;

  function automatic logic [7:0] hdr_byte(input logic [4:0] i);
    unique case (i)
      5'd0:  return 8'h42;
      5'd1:  return 8'h4B;
      5'd2:  return 8'h41;
      5'd3:  return 8'h52;
      5'd4:  return 8'h54;
      5'd5:  return 8'h32;
      5'd6:  return 8'h00;
      5'd7:  return 8'h02;
      5'd8, 5'd9, 5'd10: return 8'h00;
      5'd11: return 8'h02;
      5'd12: return 8'h00;
      5'd13: return tariff_q[7:0];
      5'd14: return tariff_q[15:8];
      5'd15: return art_fault[7:0];
      5'd16: return art_fault[15:8];
      5'd17: return {6'b0, core_exit};
      5'd18, 5'd19, 5'd20, 5'd21, 5'd22, 5'd23, 5'd24, 5'd25:
             return core_cycles[8*(int'(i) - 18) +: 8];
      default: return core_out_len[8*(int'(i) - 26) +: 8];
    endcase
  endfunction

  // Registered to keep the adders off the out_raddr / a_byte paths (FPGA timing).
  // core_out_len is stable from core_done, long before T_APUSH reads these.
  logic [31:0] a_total, a_off1, a_off2;
  logic [7:0]  a_byte;
  logic [31:0] a_rel;
  always_ff @(posedge clk) begin
    a_off1  <= core_out_len + 32'd30;
    a_off2  <= core_out_len + 32'd62;
    a_total <= core_out_len + 32'd94;
  end

  // Zeroize verify: decide in T_VREQ (idx_q is stable into T_VCHK) so the 32-bit
  // compares are not in the same cycle as the read-data check. zmem_q is fixed
  // for the whole sweep.
  logic [31:0] zlast_q;
  logic        v_in_ram_q, v_last_q;
  always_ff @(posedge clk) begin
    zlast_q <= zmem_q + 32'(OUT_DEPTH) - 32'd1;
    if (st_q == T_VREQ) begin
      v_in_ram_q <= (idx_q < zmem_q);
      v_last_q   <= (idx_q >= zlast_q);
    end
  end

  always_comb begin
    a_rel  = 32'h0;
    a_byte = 8'h00;
    if (idx_q < 32'd30) begin
      a_byte = hdr_byte(idx_q[4:0]);
    end else if (idx_q < a_off1) begin
      a_byte = out_rdata;
    end else if (idx_q < a_off2) begin
      a_rel  = idx_q - a_off1;
      a_byte = code_digest_q[8*(31 - int'(a_rel[4:0])) +: 8];
    end else begin
      a_rel  = idx_q - a_off2;
      a_byte = out_digest_q[8*(31 - int'(a_rel[4:0])) +: 8];
    end
  end

  always_comb begin
    sha_init  = begin_fire || zero_fire || (st_q == T_OINIT) || (st_q == T_AINIT);
    sha_valid = 1'b0;
    sha_last  = 1'b0;
    sha_data  = 8'h00;
    unique case (st_q)
      T_LOAD:   begin sha_valid = ld_valid_i && sha_ready && !commit_i; sha_data = ld_data_i; end
      T_COMMIT: sha_last = sha_ready;
      T_OPUSH:  begin sha_valid = sha_ready && (idx_q < core_out_len); sha_data = out_rdata; end
      T_OLAST:  sha_last = sha_ready;
      T_APUSH:  begin sha_valid = sha_ready && (idx_q < a_total); sha_data = a_byte; end
      T_ALAST:  sha_last = sha_ready;
      default: ;
    endcase
  end

  assign ld_ready_o = (st_q == T_LOAD) && sha_ready && !commit_i;
  assign ld_addr    = ld_cnt_q;

  function automatic logic [7:0] lowest_dirty(input logic [MAX_PAGES-1:0] d);
    lowest_dirty = 8'hFF;
    for (int p = 0; p < MAX_PAGES; p++)
      if (d[p] && lowest_dirty == 8'hFF) lowest_dirty = 8'(p);
  endfunction

  // Bytes from 0 up to the end of the highest page that may still hold data.
  function automatic logic [31:0] dirty_extent(input logic [MAX_PAGES-1:0] d);
    dirty_extent = 32'h0;
    for (int p = 0; p < MAX_PAGES; p++)
      if (d[p]) dirty_extent = 32'(p + 1) << 12;
  endfunction

  function automatic logic [31:0] max32(input logic [31:0] a, input logic [31:0] b);
    max32 = (a > b) ? a : b;
  endfunction

  function automatic logic [31:0] min32(input logic [31:0] a, input logic [31:0] b);
    min32 = (a < b) ? a : b;
  endfunction

  always_comb begin
    clr_mem_we = 1'b0;
    clr_out_we = 1'b0;
    clr_addr   = 32'h0;
    ld_we      = 1'b0;
    ver_addr   = idx_q;
    out_raddr  = dbg_out_addr_i[OUT_AW-1:0];

    if (st_q == T_CLEAR) begin
      if (!clr_out_phase_q) begin
        if (zeroizing_q) begin
          clr_addr   = {12'h0, zpage_q, clr_cnt_q[11:0]};
          clr_mem_we = (clr_cnt_q < 32'd4096) && (zdirty_q != '0);
        end else begin
          clr_addr   = clr_cnt_q;
          clr_mem_we = (clr_cnt_q < zmem_q);
        end
      end else begin
        clr_addr   = clr_cnt_q;
        clr_out_we = (clr_cnt_q < 32'(OUT_DEPTH));
      end
    end

    if (st_q == T_LOAD)
      ld_we = ld_valid_i && ld_ready_o && (ld_cnt_q < core_mem_bytes) &&
              (ld_cnt_q < 32'(MEM_BYTES));

    if (st_q == T_OPUSH || st_q == T_OINIT)
      out_raddr = OUT_AW'(idx_q);
    else if (st_q == T_APUSH && idx_q >= 32'd30 && idx_q < a_off1)
      out_raddr = OUT_AW'(idx_q - 32'd30);
    else if ((st_q == T_VREQ || st_q == T_VCHK) && idx_q >= zmem_q)
      out_raddr = OUT_AW'(idx_q - zmem_q);
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q <= T_IDLE;
      clr_cnt_q <= '0; ld_cnt_q <= '0; idx_q <= '0;
      zeroizing_q <= 1'b0; zfail_q <= 1'b0; zero_verified_q <= 1'b0;
      err_q <= '0; tariff_q <= 16'd1;
      code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
      entry_q <= '0; caps_cfg_q <= '0;
      zpage_q <= 8'hFF; zdirty_q <= '0; zmem_q <= '0; clr_out_phase_q <= 1'b0;
      dirty_set_all_q <= 1'b0; dirty_clr_page_q <= 1'b0; dirty_clr_all_q <= 1'b0;
      dirty_clr_idx_q <= '0; dirty_pages_cfg_q <= '0;
    end else begin
      dirty_set_all_q <= 1'b0;
      dirty_clr_page_q <= 1'b0;
      dirty_clr_all_q <= 1'b0;

      if (begin_fire) begin
        err_q <= begin_err;
        tariff_q <= tariff_i;
        entry_q <= entry_i;
        caps_cfg_q <= caps_i;
        ld_cnt_q <= '0; idx_q <= '0; clr_cnt_q <= '0;
        code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
        zeroizing_q <= 1'b0; zfail_q <= 1'b0; zero_verified_q <= 1'b0;
        clr_out_phase_q <= 1'b0;
        zmem_q <= max32(32'(max_pages_i) << 12, dirty_extent(dirty_bits));
        if (begin_err != 16'h0) begin
          st_q <= T_ERR;
        end else begin
          st_q <= T_CLEAR;
        end
      end else if (zero_fire) begin
        err_q <= '0;
        ld_cnt_q <= '0; idx_q <= '0; clr_cnt_q <= '0;
        code_digest_q <= '0; out_digest_q <= '0; art_digest_q <= '0;
        entry_q <= '0; caps_cfg_q <= '0;
        zeroizing_q <= 1'b1; zfail_q <= 1'b0; zero_verified_q <= 1'b0;
        zdirty_q <= dirty_bits;
        // Verify the run's pages and any older dirty ones; a rejected BEGIN can leave
        // core_mem_bytes larger than the RAM or smaller than what is dirty.
        zmem_q <= min32(max32(core_mem_bytes, dirty_extent(dirty_bits)), 32'(MEM_BYTES));
        zpage_q <= lowest_dirty(dirty_bits);
        clr_out_phase_q <= (dirty_bits == '0);
        st_q <= T_CLEAR;
      end else begin
        unique case (st_q)
          T_IDLE: ;

          T_CLEAR: begin
            if (!clr_out_phase_q) begin
              if (zeroizing_q) begin
                if (clr_cnt_q + 32'd1 >= 32'd4096) begin
                  dirty_clr_page_q <= 1'b1;
                  dirty_clr_idx_q  <= zpage_q;
                  zdirty_q[zpage_q] <= 1'b0;
                  clr_cnt_q <= '0;
                  begin
                    logic [MAX_PAGES-1:0] remain;
                    logic [7:0] np;
                    remain = zdirty_q;
                    remain[zpage_q] = 1'b0;
                    np = lowest_dirty(remain);
                    // Test the set, not np: page 255 shares its index with "none".
                    if (remain == '0) clr_out_phase_q <= 1'b1;
                    else              zpage_q <= np;
                  end
                end else begin
                  clr_cnt_q <= clr_cnt_q + 32'd1;
                end
              end else begin
                if (clr_cnt_q + 32'd1 >= zmem_q) begin
                  clr_cnt_q <= '0;
                  clr_out_phase_q <= 1'b1;
                  dirty_clr_all_q <= 1'b1;
                end else begin
                  clr_cnt_q <= clr_cnt_q + 32'd1;
                end
              end
            end else begin
              if (clr_cnt_q + 32'd1 >= 32'(CLEAR_ROWS)) begin
                clr_cnt_q <= '0;
                if (zeroizing_q) begin
                  idx_q <= '0;
                  st_q  <= T_VREQ;
                end else begin
                  st_q <= T_LOAD;
                end
              end else begin
                clr_cnt_q <= clr_cnt_q + 32'd1;
              end
            end
          end

          T_VREQ: st_q <= T_VCHK;
          T_VCHK: begin
            begin
              logic bad;
              if (v_in_ram_q) bad = (ver_data != 8'h00);
              else            bad = (out_rdata != 8'h00);
              if (bad) zfail_q <= 1'b1;
              if (v_last_q) begin
                zero_verified_q <= !(zfail_q || bad);
                dirty_clr_all_q <= 1'b1;
                st_q <= T_IDLE;
              end else begin
                idx_q <= idx_q + 32'd1;
                st_q  <= T_VREQ;
              end
            end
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
  end

  always_comb begin
    unique case (st_q)
      T_IDLE:  state_o = ST_IDLE;
      T_CLEAR, T_VREQ, T_VCHK: state_o = ST_CLEAR;
      T_LOAD:  state_o = ST_LOAD;
      T_COMMIT, T_CFIN: state_o = ST_COMMIT;
      T_LOADED: state_o = ST_LOADED;
      T_RUN:   state_o = ST_RUN;
      T_OINIT, T_OPUSH, T_OLAST, T_OFIN, T_AINIT, T_APUSH, T_ALAST, T_AFIN: state_o = ST_DIGEST;
      T_DONE:  state_o = ST_DONE;
      default: state_o = ST_ERR;
    endcase
  end

  assign busy_o  = (st_q == T_CLEAR) || (st_q == T_VREQ) || (st_q == T_VCHK) ||
                   (st_q == T_COMMIT) || (st_q == T_CFIN) ||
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
