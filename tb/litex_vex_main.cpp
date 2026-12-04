// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Harness for the VexRiscv LiteX sim SoC (litex_bil_vex_soc): release reset, let the guest
// firmware (soc/vex-magic-fw, baked into the SoC ROM) run, wait for the mailbox DONE, and check
// what the guest read from the two devices. The harness does NOT trust the guest's verdict
// alone: it compares the raw MAGIC values the guest reported against the expected constants.
//
//   Vlitex_bil_vex_soc [--max-cycles N]
//   run 1: MODE=0 -> expect RESULT 0xBE110003, soft=0x314C4942, bil=0x42494C32
//   run 2: MODE=1 -> negative control, guest's SoftISA expectation is corrupted:
//          expect RESULT 0xBE110002 (guest must report FAIL), same raw values.
// Sim only; no board, no BIOS.

#include "Vlitex_bil_vex_soc.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {
constexpr uint32_t SOFT_MAGIC = 0x314C4942u, BILISA_MAGIC = 0x42494C32u;
constexpr uint32_t RESULT_PASS = 0xBE110003u, RESULT_SOFT_BAD = 0xBE110002u;

int run(uint32_t mode, uint32_t want_result, long max_cycles) {
  auto* top = new Vlitex_bil_vex_soc;
  top->mbox_mode = mode;
  top->sys_rst = 1;
  auto tick = [&] { top->sys_clk = 0; top->eval(); top->sys_clk = 1; top->eval(); };
  for (int i = 0; i < 8; ++i) tick();
  top->sys_rst = 0;
  long cyc = 0;
  while (!top->mbox_done && cyc < max_cycles) { tick(); ++cyc; }
  for (int i = 0; i < 16; ++i) tick();  // guest spins after DONE; settle

  int fail = 0;
  auto check = [&](bool ok, const char* what) { if (!ok) { std::printf("FAIL: %s\n", what); ++fail; } };
  check(top->mbox_done, "guest never reached DONE (timeout)");
  std::printf("mode=%u: cycles=%ld result=0x%08X soft=0x%08X bil=0x%08X\n", mode, cyc,
              (unsigned)top->mbox_result, (unsigned)top->mbox_soft, (unsigned)top->mbox_bil);
  check(top->mbox_soft == SOFT_MAGIC, "SoftISA MAGIC read by guest @0x80000000 != 0x314C4942");
  check(top->mbox_bil == BILISA_MAGIC, "BilISA MAGIC read by guest @0x80010000 != 0x42494C32");
  check(top->mbox_result == want_result, "guest RESULT code mismatch");
  check(top->soft_idle && top->bilisa_idle && !top->bilisa_irq, "devices idle after probe");
  top->final();
  delete top;
  return fail;
}
}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  long max_cycles = 2000000;
  for (int i = 1; i < argc; ++i)
    if (!std::strcmp(argv[i], "--max-cycles") && i + 1 < argc) max_cycles = std::atol(argv[++i]);

  int fail = run(0, RESULT_PASS, max_cycles);
  fail += run(1, RESULT_SOFT_BAD, max_cycles);   // negative control: must report FAIL
  if (fail) { std::printf("LITEX VEXRISCV MAGIC PROBE FAILED (%d)\n", fail); return 1; }
  std::printf("LITEX VEXRISCV MAGIC PROBE OK (SoftISA BIL1 + BilISA BIL2 read by rv32i guest; "
              "negative control reports FAIL)\n");
  return 0;
}
