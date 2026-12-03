// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Memory-map smoke on the LiteX-generated SoC (litex_bil_soc): both devices are live behind
// the same interconnect, decoded at their regions, with independent state. Per-device digest
// parity runs separately (`litex-sim` also runs tb/sim_main.cpp and tb/bilisa_bridge_main.cpp
// against this same SoC). Master is a classic Wishbone master (BYTE address 0x8000_0000...).

#include "Vlitex_bil_soc.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>

namespace {
Vlitex_bil_soc* top;
int g_fail = 0, g_checks = 0;

constexpr uint32_t SOFT = 0x80000000u, BILISA = 0x80010000u;

#define CHECK(c, ...)                                        \
  do { ++g_checks; if (!(c)) { ++g_fail; std::printf("FAIL: " __VA_ARGS__); std::printf("\n"); } } while (0)

void tick() { top->sys_clk = 0; top->eval(); top->sys_clk = 1; top->eval(); }

uint32_t xfer(uint32_t byte_addr, bool we, uint32_t wd, bool* err = nullptr) {
  top->wb_master_cyc = top->wb_master_stb = 1;
  top->wb_master_we = we;
  top->wb_master_sel = 0xF;
  top->wb_master_adr = byte_addr >> 2;
  top->wb_master_dat_w = wd;
  top->eval();
  for (int i = 0; !top->wb_master_ack && !top->wb_master_err; ++i) {
    if (i > 100000) { std::printf("FAIL: timeout @0x%08x\n", byte_addr); std::exit(2); }
    tick();
  }
  const uint32_t r = top->wb_master_dat_r;
  if (err) *err = top->wb_master_err;
  tick();
  top->wb_master_cyc = top->wb_master_stb = 0;
  tick();
  return r;
}
}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  top = new Vlitex_bil_soc;
  top->sys_rst = 1;
  top->wb_master_cyc = top->wb_master_stb = 0;
  for (int i = 0; i < 4; ++i) tick();
  top->sys_rst = 0;
  tick();

  CHECK(xfer(SOFT + 0x00, false, 0) == 0x314C4942u, "SoftISA MAGIC at 0x80000000");
  CHECK(xfer(SOFT + 0x04, false, 0) == 0x00010000u, "SoftISA VERSION");
  CHECK(xfer(BILISA + 0x00, false, 0) == 0x42494C32u, "BilISA MAGIC at 0x80010000");
  CHECK(xfer(BILISA + 0x04, false, 0) == 1u, "BilISA CSR map VERSION");
  CHECK(top->soft_idle && top->bilisa_idle && !top->bilisa_irq, "idle/irq after reset");

  // Independent state: poke BilISA TARIFF, SoftISA unaffected; then SoftISA BEGIN_LOAD,
  // BilISA unaffected.
  xfer(BILISA + 0x14, true, 2);
  CHECK(xfer(BILISA + 0x14, false, 0) == 2u, "BilISA TARIFF RW");
  CHECK(xfer(SOFT + 0x0C, false, 0) == 0u, "SoftISA STATUS idle");
  xfer(SOFT + 0x10, true, 1);  // CMD_BEGIN
  CHECK(xfer(SOFT + 0x0C, false, 0) == 1u, "SoftISA LOADING");
  CHECK(xfer(BILISA + 0x0C, false, 0) == 0u, "BilISA STATUS still idle");
  CHECK(xfer(BILISA + 0x14, false, 0) == 2u, "BilISA TARIFF unchanged");

  // Partial-lane write through the interconnect -> err, no side effect (BilISA TARIFF).
  top->wb_master_sel = 0x1;
  top->wb_master_cyc = top->wb_master_stb = 1;
  top->wb_master_we = 1;
  top->wb_master_adr = (BILISA + 0x14) >> 2;
  top->wb_master_dat_w = 3;
  top->eval();
  CHECK(top->wb_master_err && !top->wb_master_ack, "partial write: err expected through LiteX bus");
  tick();
  top->wb_master_cyc = top->wb_master_stb = 0;
  top->wb_master_sel = 0xF;
  tick(); tick();
  CHECK(xfer(BILISA + 0x14, false, 0) == 2u, "partial write leaked");

  top->final();
  delete top;
  if (g_fail) { std::printf("LITEX SOC SMOKE FAILED (%d checks, %d failed)\n", g_checks, g_fail); return 1; }
  std::printf("LITEX SOC SMOKE OK (%d checks)\n", g_checks);
  return 0;
}
