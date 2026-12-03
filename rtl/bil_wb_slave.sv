// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Wishbone B4 classic (non-pipelined) slave -> registered-request `host_*` adapter.
// Shared by `bil_softcpu_wb` and `bil_bilisa_wb` (docs/litex-sim.md).
//
//   * `wb_adr` is a WORD address (LiteX convention): host_addr = {wb_adr, 2'b00}.
//   * Reads: `wb_sel` is ignored (a CPU load of any width gets the whole word back).
//   * Writes: only full-word `wb_sel == 4'b1111` is applied. A partial-lane write
//     (sb/sh) is NOT forwarded; it is terminated with `wb_err` and has no side effect
//     (the devices only define 32-bit CSRs; LD_DATA takes wdata[7:0], so a byte store to
//     a non-zero lane would otherwise silently feed the wrong byte).
//   * `wb_ack` / `wb_err` are single-cycle pulses. The request is gated with `~done_q`
//     for the cycle after the termination so a master that holds `stb` for back-to-back
//     transfers does not re-trigger the bridge, which holds `host_ready` until
//     `host_valid` drops (classic hand-off).
//   * A master that drops `cyc`/`stb` before the ack (abort) is not cancelled: a request
//     already latched by the bridge still executes (a write still takes effect).
//
// Latency: >= 3 clocks per access (IDLE latch, WAIT, RESP); LD_DATA may stall longer.
// Reset is active-low `rst_n` (the bridges use an async-assert reset).

`timescale 1ns / 1ps

module bil_wb_slave #(
    parameter int ADR_W = 14           // word-address bits: 2**ADR_W words = 4 * 2**ADR_W bytes
) (
    input  logic             clk,
    input  logic             rst_n,

    // Wishbone slave
    input  logic             wb_cyc,
    input  logic             wb_stb,
    input  logic             wb_we,
    input  logic [3:0]       wb_sel,
    input  logic [ADR_W-1:0] wb_adr,
    input  logic [31:0]      wb_dat_w,
    output logic [31:0]      wb_dat_r,
    output logic             wb_ack,
    output logic             wb_err,

    // Registered-request bridge (see bil_*_req_bridge)
    output logic             host_valid,
    output logic             host_write,
    output logic [15:0]      host_addr,
    output logic [31:0]      host_wdata,
    input  logic [31:0]      host_rdata,
    input  logic             host_ready
);

  logic done_q;                                    // 1 cycle after ack/err
  wire  strobe  = wb_cyc & wb_stb & ~done_q;
  wire  bad_wr  = strobe & wb_we & (wb_sel != 4'hF);
  wire  to_dev  = strobe & ~bad_wr;

  assign host_valid = to_dev;
  assign host_write = wb_we;
  assign host_addr  = 16'(wb_adr) << 2;           // ADR_W <= 14
  assign host_wdata = wb_dat_w;
  assign wb_dat_r   = host_rdata;
  assign wb_ack     = to_dev & host_ready;
  assign wb_err     = bad_wr;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) done_q <= 1'b0;
    else        done_q <= wb_ack | wb_err;
  end

endmodule
