// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Registered-request bridge for Phase C. Wraps `bil_softcpu_top` so fabric-
// facing request inputs are sampled once and held stable until the device
// accepts (`req_ready`). Response data is held until the host drops valid.
// See docs/bus-registered-request.md.
//
// Fabric choice (Wishbone / AXI-Lite / APB) remains TBD; this module presents
// the same plain word-bus protocol as the device, with registered timing at
// the pins. Device combinational `req_rdata`/`req_ready` never reach pads.

`timescale 1ns / 1ps

module bil_softcpu_req_bridge #(
    parameter int OUT_DEPTH = 2048,
    parameter int MAX_PAGES = 2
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

    output logic        core_idle_o
);

  typedef enum logic [1:0] { S_IDLE, S_WAIT, S_RESP } state_t;
  state_t state_q;

  // Latched request toward the device (must include wdata even on reads —
  // OUT_DATA uses req_wdata as OUT_READ_IDX in the same cycle).
  logic        lat_valid, lat_write;
  logic [15:0] lat_addr;
  logic [31:0] lat_wdata;

  logic [31:0] dev_rdata_w;
  logic        dev_ready;
  logic [31:0] rdata_hold_q;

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
          // Hold host_ready until the host deasserts valid (classic handoff).
          if (!host_valid) state_q <= S_IDLE;
        end
        default: state_q <= S_IDLE;
      endcase
    end
  end

  assign host_rdata = rdata_hold_q;
  assign host_ready = (state_q == S_RESP);

endmodule
