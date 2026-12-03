// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Wishbone-protocol checks for rtl/bil_wb_slave.sv, driven directly on the wb_* pins of
// bil_softcpu_wb (SoftISA MMIO map). Parity digests are NOT checked here (that is
// `make -C sim wb-parity` / `bilisa-wb-parity`); this covers what the parity harnesses
// cannot: back-to-back strobes, single-cycle ack, partial-lane write -> wb_err, read with
// any sel, idle cyc/stb gating.
//
//   Vbil_softcpu_wb

#include "Vbil_softcpu_wb.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

namespace {

Vbil_softcpu_wb* top = nullptr;
int g_fail = 0, g_checks = 0;
uint64_t g_clk = 0;

constexpr uint32_t kMagic = 0x314C4942u, kVersion = 0x00010000u;
constexpr uint16_t kOffMagic = 0x0000, kOffVersion = 0x0004, kOffHwCaps = 0x0008,
                   kOffStatus = 0x000C, kOffCmd = 0x0010, kOffImgLen = 0x0018;
enum : uint32_t { CMD_BEGIN = 1, ST_IDLE = 0, ST_LOADING = 1 };

#define CHECK(cond, ...)                      \
  do {                                        \
    ++g_checks;                               \
    if (!(cond)) {                            \
      ++g_fail;                               \
      std::printf("FAIL: " __VA_ARGS__);      \
      std::printf("\n");                      \
    }                                         \
  } while (0)

// One full clock; returns after the rising edge (signals settled at clk=1).
void tick() {
  top->clk = 0;
  top->eval();
  top->clk = 1;
  top->eval();
  ++g_clk;
}

void reset() {
  top->rst_n = 0;
  top->wb_cyc = top->wb_stb = top->wb_we = 0;
  top->wb_sel = 0xF;
  top->wb_adr = 0;
  top->wb_dat_w = 0;
  for (int i = 0; i < 4; ++i) tick();
  top->rst_n = 1;
  tick();
}

struct Resp {
  bool ack, err;
  uint32_t data;
  int cycles;
};

// Classic Wishbone master transfer. Request is presented, held until ack/err (sampled at
// clk=1 after the edge, i.e. the cycle in which the slave drives it), then the master
// advances one edge with stb STILL asserted when `hold_stb` (back-to-back style) or drops
// it after that edge.
Resp xfer(uint16_t byte_addr, bool we, uint32_t wdata, uint8_t sel = 0xF, bool hold_stb = false) {
  top->wb_cyc = top->wb_stb = 1;
  top->wb_we = we;
  top->wb_sel = sel;
  top->wb_adr = byte_addr >> 2;
  top->wb_dat_w = wdata;
  top->eval();
  Resp r{false, false, 0, 0};
  while (!top->wb_ack && !top->wb_err) {
    if (++r.cycles > 100000) { std::printf("FAIL: wb timeout @0x%x\n", byte_addr); ++g_fail; std::exit(2); }
    tick();
  }
  r.ack = top->wb_ack;
  r.err = top->wb_err;
  r.data = top->wb_dat_r;
  tick();  // master sees ack at this edge
  if (!hold_stb) {
    top->wb_cyc = top->wb_stb = 0;
    top->wb_we = 0;
    tick();
  }
  return r;
}

uint32_t rd(uint16_t a) { return xfer(a, false, 0).data; }
void wr(uint16_t a, uint32_t v) { xfer(a, true, v); }

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  top = new Vbil_softcpu_wb;
  reset();

  // 1. Basic reads, ack, data.
  {
    Resp r = xfer(kOffMagic, false, 0);
    CHECK(r.ack && !r.err && r.data == kMagic, "MAGIC ack=%d err=%d data=0x%x", r.ack, r.err, r.data);
    CHECK(r.cycles >= 2, "ack latency %d < 2 extra cycles (registered request)", r.cycles);
    CHECK(rd(kOffVersion) == kVersion, "VERSION");
  }

  // 2. Idle bus: no ack/err without cyc&stb; stb without cyc is ignored.
  {
    top->wb_cyc = 0; top->wb_stb = 1; top->wb_adr = 0; top->wb_we = 0;
    for (int i = 0; i < 10; ++i) {
      tick();
      CHECK(!top->wb_ack && !top->wb_err, "ack/err with stb but no cyc");
    }
    top->wb_cyc = 1; top->wb_stb = 0;
    for (int i = 0; i < 10; ++i) {
      tick();
      CHECK(!top->wb_ack && !top->wb_err, "ack/err with cyc but no stb");
    }
    top->wb_cyc = top->wb_stb = 0;
    tick(); tick();
  }

  // 3. Back-to-back strobes: stb stays high across the ack edge and the address changes
  //    immediately (as a pipelined CPU/crossbar would). Each must be a distinct transfer
  //    and ack must be a single-cycle pulse.
  {
    const uint16_t seq[] = {kOffMagic, kOffVersion, kOffMagic, kOffHwCaps, kOffVersion, kOffMagic};
    const uint32_t want[] = {kMagic, kVersion, kMagic, 0, kVersion, kMagic};
    int acks = 0;
    for (size_t i = 0; i < sizeof(seq) / sizeof(seq[0]); ++i) {
      Resp r = xfer(seq[i], false, 0, 0xF, /*hold_stb=*/true);
      ++acks;
      if (seq[i] != kOffHwCaps)
        CHECK(r.ack && r.data == want[i], "b2b[%zu] addr 0x%x data 0x%x want 0x%x", i, seq[i], r.data, want[i]);
      else
        CHECK(r.ack, "b2b[%zu] HW_CAPS ack", i);
      // After the ack edge (stb still high) the slave must NOT ack again that cycle.
      CHECK(!top->wb_ack && !top->wb_err, "b2b[%zu] ack held >1 cycle", i);
    }
    top->wb_cyc = top->wb_stb = 0;
    tick(); tick(); tick();
    CHECK(acks == 6, "b2b count");
  }

  // 4. Reads ignore sel.
  CHECK(xfer(kOffMagic, false, 0, 0x1).data == kMagic, "read sel=0001");
  CHECK(xfer(kOffMagic, false, 0, 0x0).data == kMagic, "read sel=0000");

  // 5. Partial-lane writes: wb_err, NO side effect on the device. A CMD_BEGIN (value 1) sent
  //    as sb/sh must not start a load; the full-word write must.
  {
    CHECK(rd(kOffStatus) == ST_IDLE, "STATUS idle before partial write");
    for (uint8_t sel : {0x1, 0x2, 0x4, 0x8, 0x3, 0xC, 0x7, 0xE, 0x0}) {
      Resp r = xfer(kOffCmd, true, CMD_BEGIN, sel);
      CHECK(r.err && !r.ack, "partial write sel=%x: err=%d ack=%d", sel, r.err, r.ack);
      CHECK(r.cycles == 0, "partial write sel=%x should err in the request cycle", sel);
    }
    CHECK(rd(kOffStatus) == ST_IDLE, "partial write leaked into the device (BEGIN executed)");
    Resp r = xfer(kOffCmd, true, CMD_BEGIN, 0xF);
    CHECK(r.ack && !r.err, "full-word write ack");
    CHECK(rd(kOffStatus) == ST_LOADING, "full-word BEGIN not executed");
    // err then immediate full write with stb held (no stuck gating)
    xfer(kOffImgLen, true, 5, 0x1, /*hold_stb=*/true);
    Resp r2 = xfer(kOffImgLen, true, 4, 0xF, /*hold_stb=*/true);
    CHECK(r2.ack, "write after err (stb held)");
    top->wb_cyc = top->wb_stb = 0; tick(); tick();
    CHECK(rd(kOffStatus) == ST_LOADING, "state disturbed by err/ack sequence");
  }

  top->final();
  delete top;
  if (g_fail) {
    std::printf("WB ADAPTER FAILED (%d checks, %d failed)\n", g_checks, g_fail);
    return 1;
  }
  std::printf("WB ADAPTER OK (%d checks, %llu clocks)\n", g_checks, (unsigned long long)g_clk);
  return 0;
}
