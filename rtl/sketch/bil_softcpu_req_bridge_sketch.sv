// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Phase C SKETCH — NOT in make -C synth or sim (see docs/bus-registered-request.md).
// Registers the host word bus before bil_softcpu_top.

`timescale 1ns / 1ps

module bil_softcpu_req_bridge_sketch #(
    parameter int OUT_DEPTH = 2048,
    parameter int MAX_PAGES = 2
) (
    input  logic        clk,
    input  logic        rst_n,

    // Host: hold req fields stable while host_valid is asserted until host_ready.
    input  logic        host_valid,
    input  logic        host_write,
    input  logic [15:0] host_addr,
    input  logic [31:0] host_wdata,
    output logic [31:0] host_rdata,
    output logic        host_ready,

    output logic        core_idle_o
);

  typedef enum logic [1:0] { S_IDLE, S_WAIT, S_RESP } state_t;
  state_t      state_q;

  logic        lat_valid, lat_write;
  logic [15:0] lat_addr;
  logic [31:0] lat_wdata;

  logic [31:0] dev_rdata_w;
  logic        dev_ready;

  bil_softcpu_top #(.OUT_DEPTH(OUT_DEPTH), .MAX_PAGES(MAX_PAGES)) u_dev (
      .clk(clk),
      .rst_n(rst_n),
      .req_valid(lat_valid),
      .req_write(lat_write),
      .req_addr(lat_addr),
      .req_wdata(lat_wdata),
      .req_rdata(dev_rdata_w),
      .req_ready(dev_ready),
      .core_idle_o(core_idle_o)
  );

  logic [31:0] rdata_hold_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q      <= S_IDLE;
      lat_valid    <= 1'b0;
      lat_write    <= 1'b0;
      lat_addr     <= '0;
      lat_wdata    <= '0;
      rdata_hold_q <= 32'h0;
    end else begin
      unique case (state_q)
        S_IDLE: begin
          lat_valid <= 1'b0;
          if (host_valid) begin
            lat_valid <= 1'b1;
            lat_write <= host_write;
            lat_addr  <= host_addr;
            lat_wdata <= host_wdata;
            state_q   <= S_WAIT;
          end
        end
        S_WAIT: begin
          if (dev_ready) begin
            rdata_hold_q <= dev_rdata_w;
            lat_valid    <= 1'b0;
            state_q      <= S_RESP;
          end
        end
        S_RESP: begin
          if (!host_valid) state_q <= S_IDLE;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

  assign host_rdata = rdata_hold_q;
  assign host_ready = (state_q == S_RESP);

endmodule