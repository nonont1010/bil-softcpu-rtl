// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// MMIO register file + device lifecycle controller for bilkrnl
// softcpu/DEVICE.md (1C draft offsets). Behaviour follows the QEMU device
// `softcpu/qemu/bil-softcpu.c` (LOAD_ERR codes, STATUS transitions, ignored
// commands, result-window clearing) with these RTL-specific points:
//
//   * Bus: single-beat, 32-bit LE word access. `req_ready` is LOW while the
//     engine is busy (commit hashing, run, out hashing, zeroize sweep). The
//     host never observes an intermediate STATUS: every request simply waits,
//     which keeps the synchronous behaviour of the QEMU model. A real bus
//     wrapper maps this to wait states (open decision: bus / poll variant).
//   * IMG_FIFO bytes stream into linear RAM as they arrive (header into a
//     32-byte register file); COMMIT_LOAD validates, hashes `code`, and
//     zero-fills the tail of the mapped pages.
//   * Out buffer depth is `OUT_DEPTH` bytes (HW cap; the C model grows up to
//     `max_out_bytes`). An `Out` past that depth faults OutOverflow.
//   * 32-bit read of 0x0030 packs {8'b0, CAPS_AT_EXIT, MEM_HIGH_WATER}
//     (little-endian view of the u16 @0x30 + u8 @0x32).
//   * 32-bit read of OUT_DATA returns the next four out bytes (LE packed,
//     zero-padded past OUT_LEN) and advances the cursor by the number of
//     valid bytes.

`timescale 1ns / 1ps

module bil_softcpu_mmio #(
    parameter int OUT_DEPTH = 4096,
    parameter int MAX_PAGES = 256   // HW_CAPS.max_pages (1..256); phase B may reduce
) (
    input  logic        clk,
    input  logic        rst_n,
    // Host bus: byte address in the 64 KiB aperture, 32-bit LE words
    input  logic        req_valid,
    input  logic        req_write,
    input  logic [15:0] req_addr,
    input  logic [31:0] req_wdata,
    output logic [31:0] req_rdata,
    output logic        req_ready,
    // SoftISA core control
    output logic        core_clear_o,
    output logic        core_init_o,
    output logic [31:0] core_entry_o,
    output logic [7:0]  core_caps_o,
    output logic [63:0] core_max_cycles_o,
    output logic [31:0] core_max_out_o,
    output logic [15:0] core_max_pages_o,
    output logic        core_step_o,
    output logic        core_run_o,
    input  logic        core_ready_i,
    input  logic        core_done_i,
    input  logic [31:0] core_exit_kind_i,
    input  logic [31:0] core_fault_i,
    input  logic [63:0] core_cycles_i,
    input  logic [15:0] core_hw_i,
    input  logic [7:0]  core_caps_i,
    input  logic [31:0] core_out_len_i,
    output logic        core_grant_o,       // core owns the RAM port
    // Linear RAM controller port (byte-wide, 1-cycle sync read)
    output logic [19:0] mem_addr_o,
    output logic        mem_we_o,
    output logic [7:0]  mem_wdata_o,
    input  logic [7:0]  mem_rdata_i,
    // Out buffer (synchronous read of 4 consecutive bytes, clear port).
    // `outb_rdata_i` is the 4-byte window at the address `outb_raddr_o` had in
    // the PREVIOUS cycle. While idle, `outb_raddr_o` is the next value of
    // OUT_READ_IDX, so the window for the current OUT_READ_IDX is always ready.
    output logic [$clog2(OUT_DEPTH)-1:0] outb_raddr_o,
    input  logic [31:0] outb_rdata_i,
    output logic        outb_clr_we_o,
    output logic [$clog2(OUT_DEPTH)-1:0] outb_clr_addr_o
);

  localparam int AW = $clog2(OUT_DEPTH);

  // ---- DEVICE.md constants -------------------------------------------------
  localparam logic [31:0] MAGIC_VAL   = 32'h314C_4942; // "BIL1" LE
  localparam logic [31:0] VERSION_VAL = 32'h0001_0000; // 1C draft
  // HW_CAPS: pages[15:0] = MAX_PAGES (256 by default), max_code[31:16] =
  // min(65535, MAX_PAGES*4096). Default build reads back 0xFFFF_0100.
  localparam int          MAX_CODE_CAP = (MAX_PAGES * 4096 < 65535) ? (MAX_PAGES * 4096) : 65535;
  localparam logic [31:0] HW_CAPS_VAL = {16'(MAX_CODE_CAP), 16'(MAX_PAGES)};
  localparam logic [31:0] RAM_BYTES   = 32'(MAX_PAGES * 4096);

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
  localparam logic [15:0] OFF_CODE_DIGEST    = 16'h0040; // ..0x005F
  localparam logic [15:0] OFF_OUT_DIGEST     = 16'h0060; // ..0x007F
  localparam logic [15:0] OFF_ZERO_VERIFIED  = 16'h0080;

  localparam logic [31:0] STATUS_IDLE     = 32'd0;
  localparam logic [31:0] STATUS_LOADING  = 32'd1;
  localparam logic [31:0] STATUS_LOADED   = 32'd2;
  localparam logic [31:0] STATUS_RUNNING  = 32'd3;
  localparam logic [31:0] STATUS_DONE     = 32'd4;
  localparam logic [31:0] STATUS_FAULTED  = 32'd5;
  localparam logic [31:0] STATUS_DISPOSED = 32'd6;

  localparam logic [31:0] CMD_BEGIN_LOAD    = 32'd1;
  localparam logic [31:0] CMD_COMMIT_LOAD   = 32'd2;
  localparam logic [31:0] CMD_STEP          = 32'd3;
  localparam logic [31:0] CMD_RUN           = 32'd4;
  localparam logic [31:0] CMD_RESET_ZEROIZE = 32'd5;

  localparam logic [31:0] LERR_OK      = 32'd0;
  localparam logic [31:0] LERR_IMAGE   = 32'd1;
  localparam logic [31:0] LERR_VM_INIT = 32'd2;
  localparam logic [31:0] LERR_BUSY    = 32'd3;
  localparam logic [31:0] LERR_LEN     = 32'd4;
  localparam logic [31:0] LERR_PAGES   = 32'd5;

  localparam int HDR_LEN      = 32;
  localparam int MAX_CODE_LEN = 64 * 1024;
  localparam int STAGE_CAP    = HDR_LEN + MAX_CODE_LEN;

  typedef enum logic [4:0] {
    E_IDLE,
    E_CH_INIT, E_CH_REQ, E_CH_PUSH, E_CH_LAST, E_CH_FIN, E_TAIL, E_CORE_INIT,
    E_RUN,
    E_OH_INIT, E_OH_REQ, E_OH_PUSH, E_OH_LAST, E_OH_FIN,
    E_Z_CLR, E_Z_REQ, E_Z_CHK
  } eng_e;

  // ---- architectural / bookkeeping state ----------------------------------
  logic [31:0] status_q;
  logic [31:0] load_err_q;
  logic [31:0] img_len_q;
  logic [31:0] fifo_len_q;           // "staging_len"
  logic [7:0]  hdr_q [0:HDR_LEN-1];
  logic [31:0] exit_kind_q;
  logic [31:0] fault_detail_q;
  logic [63:0] cycles_q;
  logic [15:0] mem_hw_q;
  logic [7:0]  caps_exit_q;
  logic [31:0] out_len_q;
  logic [31:0] out_read_idx_q;
  logic [255:0] code_digest_q;
  logic [255:0] out_digest_q;
  logic [31:0] zero_verified_q;

  eng_e        eng_q;
  logic [31:0] idx_q;
  logic [31:0] zmem_q;               // bytes to sweep on zeroize
  logic        zfail_q;             // sticky through retry until a complete clean check
  logic        attempt_bad_q;       // readback fault in the current sweep
  logic        run_mode_q;          // RUN (free-running) vs STEP in flight

  // SHA-256 instance (shared: code digest at commit, out digest at finish)
  logic         sha_init, sha_valid, sha_last, sha_ready, sha_done;
  logic [7:0]   sha_data;
  logic [255:0] sha_digest;

  bil_sha256 u_sha (
      .clk(clk), .rst_n(rst_n),
      .init_i(sha_init), .data_valid_i(sha_valid), .data_i(sha_data), .last_i(sha_last),
      .ready_o(sha_ready), .done_o(sha_done), .digest_o(sha_digest)
  );

  // ---- header fields -------------------------------------------------------
  wire [31:0] h_entry = {hdr_q[7], hdr_q[6], hdr_q[5], hdr_q[4]};
  wire [31:0] h_clen  = {hdr_q[11], hdr_q[10], hdr_q[9], hdr_q[8]};
  wire [7:0]  h_caps  = hdr_q[12];
  wire [63:0] h_mcyc  = {hdr_q[23], hdr_q[22], hdr_q[21], hdr_q[20],
                         hdr_q[19], hdr_q[18], hdr_q[17], hdr_q[16]};
  wire [31:0] h_mout  = {hdr_q[27], hdr_q[26], hdr_q[25], hdr_q[24]};
  wire [15:0] h_pages = {hdr_q[29], hdr_q[28]};
  wire        h_magic = (hdr_q[0] == "B") && (hdr_q[1] == "I") &&
                        (hdr_q[2] == "L") && (hdr_q[3] == "1");
  wire [31:0] h_membytes = {4'b0, h_pages, 12'h000};

  // bil_image_decode + page check + bil_vm_init (see bil-softcpu.c cmd_commit_load)
  wire dec_ok = (fifo_len_q >= HDR_LEN) && h_magic && (h_caps <= 8'd2) &&
                (h_pages != 16'd0) && (h_clen <= MAX_CODE_LEN) &&
                ({1'b0, fifo_len_q} >= ({1'b0, h_clen} + 33'd32)) &&
                !((h_clen != 0) && (h_entry >= h_clen));
  wire pages_ok = ({16'b0, h_pages} <= MAX_PAGES);
  wire vm_ok    = (h_clen <= h_membytes);

  // ---- bus decode ----------------------------------------------------------
  wire        eng_busy = (eng_q != E_IDLE);
  assign req_ready = !eng_busy;
  wire        acc_w = req_valid && req_write && req_ready;
  wire        acc_r = req_valid && !req_write && req_ready;
  wire [15:0] word_off = {req_addr[15:2], 2'b00};

  wire cmd_wr   = acc_w && (word_off == OFF_CMD);
  wire c_begin  = cmd_wr && (req_wdata == CMD_BEGIN_LOAD)  &&
                  (status_q == STATUS_IDLE || status_q == STATUS_DISPOSED);
  wire c_commit = cmd_wr && (req_wdata == CMD_COMMIT_LOAD) && (status_q == STATUS_LOADING);
  wire c_step   = cmd_wr && (req_wdata == CMD_STEP) &&
                  (status_q == STATUS_LOADED || status_q == STATUS_RUNNING);
  wire c_run    = cmd_wr && (req_wdata == CMD_RUN)   && (status_q == STATUS_LOADED);
  wire c_zero   = cmd_wr && (req_wdata == CMD_RESET_ZEROIZE) &&
                  (status_q == STATUS_LOADED || status_q == STATUS_DONE ||
                   status_q == STATUS_FAULTED || status_q == STATUS_DISPOSED);

  wire fifo_wr  = acc_w && (word_off == OFF_IMG_FIFO) && (status_q == STATUS_LOADING);

  assign core_clear_o      = c_begin || c_zero;
  assign core_init_o       = (eng_q == E_CORE_INIT);
  assign core_entry_o      = h_entry;
  assign core_caps_o       = h_caps;
  assign core_max_cycles_o = h_mcyc;
  assign core_max_out_o    = h_mout;
  assign core_max_pages_o  = h_pages;
  assign core_step_o       = c_step;
  assign core_run_o        = c_run;
  assign core_grant_o      = (status_q == STATUS_RUNNING);

  // ---- OUT_DATA word read --------------------------------------------------
  logic [7:0]  ob [0:3];
  logic [2:0]  ob_n;
  logic [31:0] oridx_d;                 // next value of out_read_idx_q
  always_comb begin
    ob_n = 3'd0;
    for (int i = 0; i < 4; i++) begin
      if ({1'b0, out_read_idx_q} + 33'(i) < {1'b0, out_len_q}) begin
        ob[i] = outb_rdata_i[8*i +: 8];
        ob_n  = ob_n + 3'd1;
      end else begin
        ob[i] = 8'h00;
      end
    end
  end

  // Single source of truth for out_read_idx_q's next state; it is also the
  // out-buffer read address while idle (sync read => window ready next cycle).
  always_comb begin
    oridx_d = out_read_idx_q;
    if (acc_w && word_off == OFF_OUT_READ_IDX &&
        (status_q == STATUS_DONE || status_q == STATUS_FAULTED))
      oridx_d = req_wdata;
    if (acc_r && word_off == OFF_OUT_DATA)
      oridx_d = out_read_idx_q + {29'b0, ob_n};
    if (c_begin || c_zero || eng_q == E_OH_INIT)
      oridx_d = 32'h0;
  end

  function automatic logic [31:0] dig_word(input logic [255:0] d, input logic [2:0] k);
    // bytes 4k..4k+3 of the digest, little-endian packed
    logic [7:0] b0, b1, b2, b3;
    b0 = d[255 - 32*k -: 8];
    b1 = d[247 - 32*k -: 8];
    b2 = d[239 - 32*k -: 8];
    b3 = d[231 - 32*k -: 8];
    return {b3, b2, b1, b0};
  endfunction

  always_comb begin
    req_rdata = 32'h0;
    if (word_off == OFF_MAGIC)               req_rdata = MAGIC_VAL;
    else if (word_off == OFF_VERSION)        req_rdata = VERSION_VAL;
    else if (word_off == OFF_HW_CAPS)        req_rdata = HW_CAPS_VAL;
    else if (word_off == OFF_STATUS)         req_rdata = status_q;
    else if (word_off == OFF_LOAD_ERR)       req_rdata = load_err_q;
    else if (word_off == OFF_IMG_LEN)        req_rdata = img_len_q;
    else if (word_off == OFF_EXIT_KIND)      req_rdata = exit_kind_q;
    else if (word_off == OFF_FAULT_DETAIL)   req_rdata = fault_detail_q;
    else if (word_off == OFF_CYCLES_LO)      req_rdata = cycles_q[31:0];
    else if (word_off == OFF_CYCLES_HI)      req_rdata = cycles_q[63:32];
    else if (word_off == OFF_MEM_HIGH_WATER) req_rdata = {8'h0, caps_exit_q, mem_hw_q};
    else if (word_off == OFF_OUT_LEN)        req_rdata = out_len_q;
    else if (word_off == OFF_OUT_READ_IDX)   req_rdata = out_read_idx_q;
    else if (word_off == OFF_OUT_DATA)       req_rdata = {ob[3], ob[2], ob[1], ob[0]};
    else if (word_off == OFF_ZERO_VERIFIED)  req_rdata = zero_verified_q;
    else if (word_off >= OFF_CODE_DIGEST && word_off < OFF_CODE_DIGEST + 16'd32)
      req_rdata = dig_word(code_digest_q, 3'((word_off - OFF_CODE_DIGEST) >> 2));
    else if (word_off >= OFF_OUT_DIGEST && word_off < OFF_OUT_DIGEST + 16'd32)
      req_rdata = dig_word(out_digest_q, 3'((word_off - OFF_OUT_DIGEST) >> 2));
  end

  // ---- RAM / out-buffer port muxing ---------------------------------------
  wire [31:0] fifo_ci = fifo_len_q - 32'd32;

  always_comb begin
    mem_addr_o      = idx_q[19:0];
    mem_we_o        = 1'b0;
    mem_wdata_o     = 8'h00;
    outb_raddr_o    = oridx_d[AW-1:0];
    outb_clr_we_o   = 1'b0;
    outb_clr_addr_o = idx_q[AW-1:0];
    unique case (eng_q)
      E_CH_REQ, E_CH_PUSH: mem_addr_o = idx_q[19:0];
      E_TAIL: begin
        mem_we_o = (idx_q < h_membytes);
      end
      E_OH_REQ, E_OH_PUSH: outb_raddr_o = idx_q[AW-1:0];
      E_Z_CLR: begin
        mem_we_o      = (idx_q < zmem_q);
        outb_clr_we_o = (idx_q < OUT_DEPTH);
      end
      E_Z_REQ, E_Z_CHK: begin
        outb_raddr_o = idx_q[AW-1:0];
      end
      E_IDLE: begin
        // IMG_FIFO byte -> RAM[ci] when it lands inside the declared code
        if (fifo_wr && fifo_len_q >= HDR_LEN && fifo_len_q < STAGE_CAP &&
            fifo_ci < h_clen && fifo_ci < RAM_BYTES) begin  // RAM_BYTES: no wrap when MAX_PAGES is reduced
          mem_we_o    = 1'b1;
          mem_addr_o  = fifo_ci[19:0];
          mem_wdata_o = req_wdata[7:0];
        end
      end
      default: ;
    endcase
  end

  // ---- SHA feed ------------------------------------------------------------
  always_comb begin
    sha_init  = c_zero || (eng_q == E_CH_INIT) || (eng_q == E_OH_INIT);
    sha_valid = 1'b0;
    sha_last  = 1'b0;
    sha_data  = 8'h00;
    unique case (eng_q)
      E_CH_PUSH: begin sha_valid = sha_ready; sha_data = mem_rdata_i; end
      E_CH_LAST: sha_last = sha_ready;
      E_OH_PUSH: begin sha_valid = sha_ready; sha_data = outb_rdata_i[7:0]; end
      E_OH_LAST: sha_last = sha_ready;
      default: ;
    endcase
  end

  // ---- main sequential logic ----------------------------------------------
  task automatic clear_result_window();
    exit_kind_q    <= 32'h0;
    fault_detail_q <= 32'h0;
    cycles_q       <= 64'h0;
    mem_hw_q       <= 16'h0;
    caps_exit_q    <= 8'h0;
    out_len_q      <= 32'h0;
    out_read_idx_q <= 32'h0;
    code_digest_q  <= 256'h0;
    out_digest_q   <= 256'h0;
  endtask

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      status_q        <= STATUS_IDLE;
      load_err_q      <= 32'h0;
      img_len_q       <= 32'h0;
      fifo_len_q      <= 32'h0;
      zero_verified_q <= 32'h0;
      eng_q           <= E_IDLE;
      idx_q           <= 32'h0;
      zmem_q          <= 32'h0;
      zfail_q         <= 1'b0;
      attempt_bad_q   <= 1'b0;
      run_mode_q      <= 1'b0;
      for (int i = 0; i < HDR_LEN; i++) hdr_q[i] <= 8'h00;
      clear_result_window();
    end else begin
      // ---------------- bus-side effects ----------------
      if (acc_w) begin
        if (word_off == OFF_IMG_LEN &&
            (status_q == STATUS_IDLE || status_q == STATUS_LOADING ||
             status_q == STATUS_DISPOSED))
          img_len_q <= req_wdata;
      end

      if (fifo_wr && fifo_len_q < STAGE_CAP) begin
        if (fifo_len_q < HDR_LEN) hdr_q[fifo_len_q[4:0]] <= req_wdata[7:0];
        fifo_len_q <= fifo_len_q + 32'd1;
      end

      // ---------------- commands ----------------
      if (cmd_wr && req_wdata == CMD_BEGIN_LOAD && !c_begin) begin
        load_err_q <= LERR_BUSY;
      end
      if (c_begin) begin
        for (int i = 0; i < HDR_LEN; i++) hdr_q[i] <= 8'h00;
        fifo_len_q      <= 32'h0;
        load_err_q      <= LERR_OK;
        zero_verified_q <= 32'h0;
        clear_result_window();
        status_q        <= STATUS_LOADING;
      end

      if (cmd_wr && req_wdata == CMD_COMMIT_LOAD && !c_commit) begin
        load_err_q <= LERR_BUSY;
      end
      if (c_commit) begin
        if (fifo_len_q != img_len_q)  load_err_q <= LERR_LEN;
        else if (!dec_ok)             load_err_q <= LERR_IMAGE;
        else if (!pages_ok)           load_err_q <= LERR_PAGES;
        else if (!vm_ok)              load_err_q <= LERR_VM_INIT;
        else begin
          load_err_q <= LERR_OK;
          eng_q      <= E_CH_INIT;
        end
      end

      if (c_step) begin
        status_q   <= STATUS_RUNNING;
        run_mode_q <= 1'b0;
        eng_q      <= E_RUN;
      end
      if (c_run) begin
        status_q   <= STATUS_RUNNING;
        run_mode_q <= 1'b1;
        eng_q      <= E_RUN;
      end

      if (cmd_wr && req_wdata == CMD_RESET_ZEROIZE) begin
        if (c_zero) begin
          // A previous sweep erased the header. Always cover the configured RAM.
          zmem_q          <= RAM_BYTES;
          for (int i = 0; i < HDR_LEN; i++) hdr_q[i] <= 8'h00;
          fifo_len_q      <= 32'h0;
          img_len_q       <= 32'h0;
          load_err_q      <= LERR_OK;
          attempt_bad_q   <= 1'b0;
          zero_verified_q <= 32'h0;
          idx_q           <= 32'h0;
          clear_result_window();
          eng_q           <= E_Z_CLR;
        end else if (status_q == STATUS_IDLE) begin
          zero_verified_q <= 32'h0;
        end
      end

      // ---------------- engine ----------------
      unique case (eng_q)
        E_IDLE: ;

        // -- COMMIT_LOAD: hash code[0..clen), zero-fill tail, init core --
        E_CH_INIT: begin
          idx_q <= 32'h0;
          eng_q <= (h_clen == 32'h0) ? E_CH_LAST : E_CH_REQ;
        end
        E_CH_REQ: eng_q <= E_CH_PUSH;
        E_CH_PUSH: begin
          if (sha_ready) begin
            idx_q <= idx_q + 32'd1;
            eng_q <= (idx_q + 32'd1 == h_clen) ? E_CH_LAST : E_CH_REQ;
          end
        end
        E_CH_LAST: if (sha_ready) eng_q <= E_CH_FIN;
        E_CH_FIN: begin
          if (sha_done) begin
            code_digest_q <= sha_digest;
            idx_q         <= h_clen;
            eng_q         <= E_TAIL;
          end
        end
        E_TAIL: begin
          if (idx_q >= h_membytes) eng_q <= E_CORE_INIT;
          else                     idx_q <= idx_q + 32'd1;
        end
        E_CORE_INIT: begin
          status_q <= STATUS_LOADED;
          eng_q    <= E_IDLE;
        end

        // -- RUN / STEP in flight --
        E_RUN: begin
          if (core_done_i)       eng_q <= E_OH_INIT;
          else if (core_ready_i && !run_mode_q) eng_q <= E_IDLE;
        end

        // -- result latch + OUT_DIGEST --
        E_OH_INIT: begin
          exit_kind_q    <= core_exit_kind_i;
          fault_detail_q <= core_fault_i;
          cycles_q       <= core_cycles_i;
          mem_hw_q       <= core_hw_i;
          caps_exit_q    <= core_caps_i;
          out_len_q      <= core_out_len_i;
          idx_q          <= 32'h0;
          eng_q          <= (core_out_len_i == 32'h0) ? E_OH_LAST : E_OH_REQ;
        end
        E_OH_REQ: eng_q <= E_OH_PUSH;   // out buffer read is synchronous
        E_OH_PUSH: begin
          if (sha_ready) begin
            idx_q <= idx_q + 32'd1;
            eng_q <= (idx_q + 32'd1 == out_len_q) ? E_OH_LAST : E_OH_REQ;
          end
        end
        E_OH_LAST: if (sha_ready) eng_q <= E_OH_FIN;
        E_OH_FIN: begin
          if (sha_done) begin
            out_digest_q <= sha_digest;
            status_q     <= (exit_kind_q == 32'd2) ? STATUS_FAULTED : STATUS_DONE;
            eng_q        <= E_IDLE;
          end
        end

        // -- RESET_ZEROIZE sweep: write 0, then read back and verify --
        E_Z_CLR: begin
          if (idx_q + 32'd1 >= ((zmem_q > OUT_DEPTH) ? zmem_q : 32'(OUT_DEPTH))) begin
            idx_q <= 32'h0;
            eng_q <= E_Z_REQ;
          end else begin
            idx_q <= idx_q + 32'd1;
          end
        end
        E_Z_REQ: eng_q <= E_Z_CHK;
        E_Z_CHK: begin
          logic bad;
          bad = ((idx_q < zmem_q) && (mem_rdata_i != 8'h00)) ||
                ((idx_q < OUT_DEPTH) && (outb_rdata_i[7:0] != 8'h00));
          if (bad) begin
            zfail_q <= 1'b1;
            attempt_bad_q <= 1'b1;
          end
          if (idx_q + 32'd1 >= ((zmem_q > OUT_DEPTH) ? zmem_q : 32'(OUT_DEPTH))) begin
            zfail_q         <= attempt_bad_q || bad;
            zero_verified_q <= (attempt_bad_q || bad) ? 32'h0 : 32'h1;
            status_q        <= STATUS_DISPOSED;
            eng_q           <= E_IDLE;
          end else begin
            idx_q <= idx_q + 32'd1;
            eng_q <= E_Z_REQ;
          end
        end

        default: eng_q <= E_IDLE;
      endcase

      out_read_idx_q <= oridx_d;   // overrides clear_result_window()'s 0 (same value)
    end
  end

endmodule
