// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Streaming byte-oriented SHA-256 (FIPS 180-4). One compression round per
// clock (64 rounds + 1 fold cycle per 64-byte block). Padding is generated
// internally on `last_i`. Bytes pack directly into `win_q[0:15]` (no separate
// `blk_q[0:63]`; proved bit-exact in `formal/lean/RtlOptProofs/Sha256ZeroBlk.lean`).
//
// Protocol:
//   init_i        1-cycle pulse: reset hash state (any time)
//   data_valid_i  push `data_i` when `ready_o`
//   last_i        1-cycle pulse when `ready_o` and no data_valid: finalize
//   done_o        level; digest_o valid until next init_i
//   digest_o      byte 0 of the digest is digest_o[255:248]

`timescale 1ns / 1ps

module bil_sha256 (
    input  logic         clk,
    input  logic         rst_n,
    input  logic         init_i,
    input  logic         data_valid_i,
    input  logic [7:0]   data_i,
    input  logic         last_i,
    output logic         ready_o,
    output logic         done_o,
    output logic [255:0] digest_o
);

  typedef enum logic [1:0] {
    S_IDLE = 2'd0,  // accepting bytes
    S_COMP = 2'd1,  // compression rounds
    S_PAD  = 2'd2,  // emitting padding bytes
    S_DONE = 2'd3
  } st_e;

  typedef enum logic [1:0] {
    PH_80   = 2'd0,
    PH_ZERO = 2'd1,
    PH_LEN  = 2'd2
  } pad_e;

  localparam logic [31:0] K [0:63] = '{
      32'h428a2f98,
      32'h71374491,
      32'hb5c0fbcf,
      32'he9b5dba5,
      32'h3956c25b,
      32'h59f111f1,
      32'h923f82a4,
      32'hab1c5ed5,
      32'hd807aa98,
      32'h12835b01,
      32'h243185be,
      32'h550c7dc3,
      32'h72be5d74,
      32'h80deb1fe,
      32'h9bdc06a7,
      32'hc19bf174,
      32'he49b69c1,
      32'hefbe4786,
      32'h0fc19dc6,
      32'h240ca1cc,
      32'h2de92c6f,
      32'h4a7484aa,
      32'h5cb0a9dc,
      32'h76f988da,
      32'h983e5152,
      32'ha831c66d,
      32'hb00327c8,
      32'hbf597fc7,
      32'hc6e00bf3,
      32'hd5a79147,
      32'h06ca6351,
      32'h14292967,
      32'h27b70a85,
      32'h2e1b2138,
      32'h4d2c6dfc,
      32'h53380d13,
      32'h650a7354,
      32'h766a0abb,
      32'h81c2c92e,
      32'h92722c85,
      32'ha2bfe8a1,
      32'ha81a664b,
      32'hc24b8b70,
      32'hc76c51a3,
      32'hd192e819,
      32'hd6990624,
      32'hf40e3585,
      32'h106aa070,
      32'h19a4c116,
      32'h1e376c08,
      32'h2748774c,
      32'h34b0bcb5,
      32'h391c0cb3,
      32'h4ed8aa4a,
      32'h5b9cca4f,
      32'h682e6ff3,
      32'h748f82ee,
      32'h78a5636f,
      32'h84c87814,
      32'h8cc70208,
      32'h90befffa,
      32'ha4506ceb,
      32'hbef9a3f7,
      32'hc67178f2
  };

  localparam logic [31:0] IV [0:7] = '{
      32'h6a09e667, 32'hbb67ae85, 32'h3c6ef372, 32'ha54ff53a,
      32'h510e527f, 32'h9b05688c, 32'h1f83d9ab, 32'h5be0cd19
  };

  st_e         st_q;
  pad_e        ph_q;
  logic [2:0]  pidx_q;       // length-byte index in PH_LEN
  logic        padding_q;    // finalizing (padding mode)
  logic        lastblk_q;    // current compression is the final block
  logic [5:0]  cnt_q;
  logic [63:0] len_q;        // message length in bytes
  logic [31:0] h_q [0:7];
  logic [31:0] v_q [0:7];    // working vars a..h
  logic [31:0] win_q [0:15]; // unified block-ingest + message schedule window W[t-16..t-1]
  logic [6:0]  rnd_q;

  assign ready_o = (st_q == S_IDLE);
  assign done_o  = (st_q == S_DONE);
  assign digest_o = {h_q[0], h_q[1], h_q[2], h_q[3], h_q[4], h_q[5], h_q[6], h_q[7]};

  function automatic logic [31:0] rotr(input logic [31:0] x, input int n);
    return (x >> n) | (x << (32 - n));
  endfunction

  // Round datapath (combinational)
  logic [31:0] wt;
  logic [31:0] ss0, ss1, bs0, bs1, chv, majv, t1, t2;
  logic [63:0] len_bits;
  logic [7:0]  pad_byte;

  assign ss0   = rotr(win_q[1], 7) ^ rotr(win_q[1], 18) ^ (win_q[1] >> 3);
  assign ss1   = rotr(win_q[14], 17) ^ rotr(win_q[14], 19) ^ (win_q[14] >> 10);
  // Rounds 0..15 read W[r] from win_q[0] and rotate win_q circularly; after 16
  // rotations win_q[0..15] holds W[0..15] identically to the blk_q design.
  assign wt    = (rnd_q < 7'd16) ? win_q[0] : (ss1 + win_q[9] + ss0 + win_q[0]);
  assign bs1   = rotr(v_q[4], 6) ^ rotr(v_q[4], 11) ^ rotr(v_q[4], 25);
  assign bs0   = rotr(v_q[0], 2) ^ rotr(v_q[0], 13) ^ rotr(v_q[0], 22);
  assign chv   = (v_q[4] & v_q[5]) ^ (~v_q[4] & v_q[6]);
  assign majv  = (v_q[0] & v_q[1]) ^ (v_q[0] & v_q[2]) ^ (v_q[1] & v_q[2]);
  assign t1    = v_q[7] + bs1 + chv + K[rnd_q[5:0]] + wt;
  assign t2    = bs0 + majv;

  assign len_bits = {len_q[60:0], 3'b000};
  always_comb begin
    unique case (ph_q)
      PH_80:   pad_byte = 8'h80;
      PH_ZERO: pad_byte = 8'h00;
      default: pad_byte = len_bits[8*(7-pidx_q) +: 8];
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      st_q      <= S_IDLE;
      ph_q      <= PH_80;
      pidx_q    <= '0;
      padding_q <= 1'b0;
      lastblk_q <= 1'b0;
      cnt_q     <= '0;
      len_q     <= '0;
      rnd_q     <= '0;
      for (int i = 0; i < 8; i++) begin
        h_q[i] <= IV[i];
        v_q[i] <= 32'h0;
      end
      for (int i = 0; i < 16; i++) win_q[i] <= 32'h0;
    end else if (init_i) begin
      st_q      <= S_IDLE;
      ph_q      <= PH_80;
      pidx_q    <= '0;
      padding_q <= 1'b0;
      lastblk_q <= 1'b0;
      cnt_q     <= '0;
      len_q     <= '0;
      rnd_q     <= '0;
      for (int i = 0; i < 8; i++) begin
        h_q[i] <= IV[i];
        v_q[i] <= 32'h0;
      end
      for (int i = 0; i < 16; i++) win_q[i] <= 32'h0;
    end else begin
      unique case (st_q)
        S_IDLE: begin
          if (data_valid_i) begin
            if (cnt_q[1:0] == 2'd0) begin
              for (int i = 0; i < 15; i++) win_q[i] <= win_q[i + 1];
              win_q[15] <= {24'h0, data_i};
            end else begin
              win_q[15] <= {win_q[15][23:0], data_i};
            end
            cnt_q        <= cnt_q + 6'd1;
            len_q        <= len_q + 64'd1;
            if (cnt_q == 6'd63) begin
              st_q  <= S_COMP;
              rnd_q <= '0;
              for (int i = 0; i < 8; i++) v_q[i] <= h_q[i];
            end
          end else if (last_i) begin
            st_q      <= S_PAD;
            ph_q      <= PH_80;
            pidx_q    <= '0;
            padding_q <= 1'b1;
          end
        end

        S_PAD: begin
          if (cnt_q[1:0] == 2'd0) begin
            for (int i = 0; i < 15; i++) win_q[i] <= win_q[i + 1];
            win_q[15] <= {24'h0, pad_byte};
          end else begin
            win_q[15] <= {win_q[15][23:0], pad_byte};
          end
          cnt_q        <= cnt_q + 6'd1;
          unique case (ph_q)
            PH_80: begin
              if (cnt_q == 6'd55) ph_q <= PH_LEN;
              else                ph_q <= PH_ZERO;
            end
            PH_ZERO: begin
              if (cnt_q == 6'd55) ph_q <= PH_LEN;
            end
            default: begin
              pidx_q <= pidx_q + 3'd1;
              if (pidx_q == 3'd7) lastblk_q <= 1'b1;
            end
          endcase
          if (cnt_q == 6'd63) begin
            st_q  <= S_COMP;
            rnd_q <= '0;
            for (int i = 0; i < 8; i++) v_q[i] <= h_q[i];
          end
        end

        S_COMP: begin
          if (rnd_q < 7'd64) begin
            v_q[7] <= v_q[6];
            v_q[6] <= v_q[5];
            v_q[5] <= v_q[4];
            v_q[4] <= v_q[3] + t1;
            v_q[3] <= v_q[2];
            v_q[2] <= v_q[1];
            v_q[1] <= v_q[0];
            v_q[0] <= t1 + t2;
            for (int i = 0; i < 15; i++) win_q[i] <= win_q[i + 1];
            win_q[15] <= wt;
            rnd_q <= rnd_q + 7'd1;
          end else begin
            for (int i = 0; i < 8; i++) h_q[i] <= h_q[i] + v_q[i];
            if (lastblk_q)      st_q <= S_DONE;
            else if (padding_q) st_q <= S_PAD;
            else                st_q <= S_IDLE;
          end
        end

        S_DONE: begin
        end

        default: st_q <= S_IDLE;
      endcase
    end
  end

endmodule
