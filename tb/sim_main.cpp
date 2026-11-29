// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Verilator C++ harness: probe MAGIC / VERSION / STATUS (idle) on MMIO stub.

#include "Vtb_smoke_top.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

namespace {

constexpr uint32_t kMagic   = 0x314C4942u;
constexpr uint32_t kVersion = 0x00010000u;
constexpr uint32_t kHwCaps  = 0xFFFF0100u;
constexpr uint32_t kStatusIdle = 0u;

constexpr uint16_t kOffMagic   = 0x0000;
constexpr uint16_t kOffVersion = 0x0004;
constexpr uint16_t kOffHwCaps  = 0x0008;
constexpr uint16_t kOffStatus  = 0x000C;

void tick(Vtb_smoke_top* top) {
  top->clk = 0;
  top->eval();
  top->clk = 1;
  top->eval();
}

uint32_t mmio_read(Vtb_smoke_top* top, uint16_t addr) {
  top->req_valid = 1;
  top->req_write = 0;
  top->req_addr  = addr;
  top->req_wdata = 0;
  tick(top);
  const uint32_t data = top->req_rdata;
  top->req_valid = 0;
  tick(top);
  return data;
}

void fail(const char* msg) {
  std::fprintf(stderr, "FAIL: %s\n", msg);
  std::exit(1);
}

void expect_eq(const char* name, uint32_t got, uint32_t want) {
  if (got != want) {
    std::fprintf(stderr, "FAIL: %s got 0x%08x want 0x%08x\n", name, got, want);
    std::exit(1);
  }
  std::printf("OK: %s = 0x%08x\n", name, got);
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Vtb_smoke_top* top = new Vtb_smoke_top;

  top->rst_n     = 0;
  top->req_valid = 0;
  top->req_write = 0;
  top->req_addr  = 0;
  top->req_wdata = 0;
  for (int i = 0; i < 4; ++i)
    tick(top);
  top->rst_n = 1;
  tick(top);

  expect_eq("MAGIC",   mmio_read(top, kOffMagic),   kMagic);
  expect_eq("VERSION", mmio_read(top, kOffVersion), kVersion);
  expect_eq("HW_CAPS", mmio_read(top, kOffHwCaps),  kHwCaps);
  expect_eq("STATUS",  mmio_read(top, kOffStatus),  kStatusIdle);

  if (!top->core_idle)
    fail("core not idle after reset");
  std::printf("OK: core_idle after reset\n");

  std::printf("PASS: mmio MAGIC/VERSION/STATUS idle smoke\n");
  top->final();
  delete top;
  return 0;
}
