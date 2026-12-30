// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Verilator harness for the BilISA registered-request CSR bridge
// (rtl/bil_bilisa_req_bridge.sv). Same cases and goldens as bilisa_main.cpp, but the
// device is driven ONLY through the host_* word bus (docs/bilisa-host-bridge.md):
//
//   Vbil_bilisa_req_bridge [--vectors tb/bilisa_vectors] [--filter SUBSTR]
//                          [--subset all|chamber7|named|corpusN] [-v]
//
// No --vectors: bridge smoke only (MAGIC / CSR RW / registered-request / LD drop; no parity).
// Subsets (default `all` = init checks + every named .vec + directed + full corpus):
//   chamber7  the seven pass/fail-paired v2_* programs (cmp4, lenN, pack2, policy, rev4,
//             rot4, sum4, 14 vectors) + init checks. Fast CI-style cut.
//   named     all named .vec (v2_*, v2t2_*) + init checks + directed (no corpus)

#if defined(BIL_WB_TB)
// BilISA behind the Wishbone slave adapter (tb_bilisa_wb_top -> bil_bilisa_wb). Same cases,
// same goldens; xfer() models a classic Wishbone master (see below).
#include "Vtb_bilisa_wb_top.h"
using BilDut = Vtb_bilisa_wb_top;
#else
#include "Vbil_bilisa_req_bridge.h"
using BilDut = Vbil_bilisa_req_bridge;
#endif
#include "verilated.h"
#include "bilisa_vec.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

namespace {

using namespace bilvec;

// ---- CSR map (docs/bilisa-host-bridge.md) ----------------------------------------------
enum : uint16_t {
  A_MAGIC = 0x00, A_VERSION = 0x04, A_CTRL = 0x08, A_STATUS = 0x0C, A_ERR = 0x10,
  A_TARIFF = 0x14, A_CAPS = 0x18, A_ENTRY = 0x1C, A_MAXCYC_LO = 0x20, A_MAXCYC_HI = 0x24,
  A_MAX_OUT = 0x28, A_MAX_PAGES = 0x2C, A_LD_DATA = 0x30,
  A_EXIT_KIND = 0x40, A_FAULT = 0x44, A_FPAYLOAD = 0x48, A_CYC_LO = 0x4C, A_CYC_HI = 0x50,
  A_MEM_HW = 0x54, A_CAPS_EXIT = 0x58, A_TARIFF_O = 0x5C, A_OUT_LEN = 0x60, A_PC = 0x64,
  A_CODE_DIG = 0x80, A_OUT_DIG = 0xA0, A_ART_DIG = 0xC0,
  A_DBG_REG_SEL = 0x100, A_DBG_REG_DATA = 0x104, A_DBG_MEM_ADDR = 0x108,
  A_DBG_MEM_DATA = 0x10C, A_DBG_OUT_ADDR = 0x110, A_DBG_OUT_DATA = 0x114,
};
enum : uint32_t { CTRL_BEGIN = 1, CTRL_COMMIT = 2, CTRL_RUN = 4, CTRL_ZERO = 8 };
enum : int { ST_IDLE = 0, ST_CLEAR, ST_LOAD, ST_COMMIT, ST_LOADED, ST_RUN, ST_DIGEST, ST_DONE,
             ST_ERR };

BilDut* top = nullptr;
int g_fail = 0, g_checks = 0;
uint64_t g_clocks = 0, g_xfers = 0;
bool g_verbose = false;
uint32_t g_ram_pages = 16;
uint32_t g_prev_pages = 0;
const uint32_t kOutDepth = 4096;
#if defined(BIL_WB_TB)
const char* const kTarget = "bilisa-wb-parity", *kBanner = "BILISA WB";
#else
const char* const kTarget = "bilisa-bridge-parity", *kBanner = "BILISA BRIDGE";
#endif

#define CHECK(name, cond, ...)                                       \
  do {                                                               \
    ++g_checks;                                                      \
    if (!(cond)) {                                                   \
      ++g_fail;                                                      \
      std::printf("FAIL [%s] ", (name).c_str());                     \
      std::printf(__VA_ARGS__);                                      \
      std::printf("\n");                                             \
    }                                                                \
  } while (0)

void tick() {
  top->clk = 0;
  top->eval();
  top->clk = 1;
  top->eval();
  ++g_clocks;
}

void reset() {
  top->rst_n = 0;
  top->host_valid = 0;
  top->host_write = 0;
  top->host_addr = 0;
  top->host_wdata = 0;
  for (int i = 0; i < 4; ++i) tick();
  top->rst_n = 1;
  tick();
}

// One registered-request transaction: hold host_* until host_ready, sample rdata, drop valid
// and wait for the bridge to return to IDLE. Returns rdata; *waits = cycles until ready.
uint32_t xfer(bool write, uint16_t addr, uint32_t wdata, uint64_t* waits = nullptr,
              uint64_t limit = 1'000'000) {
  top->host_valid = 1;
  top->host_write = write;
  top->host_addr = addr;
  top->host_wdata = write ? wdata : 0;
  uint64_t n = 0;
  top->eval();
  while (!top->host_ready) {
    if (++n > limit) {
      std::printf("FAIL bus timeout addr=0x%x write=%d\n", addr, write);
      ++g_fail;
      top->host_valid = 0;
      return 0xDEADBEEF;
    }
    tick();
  }
  const uint32_t rd = top->host_rdata;
#if defined(BIL_WB_TB)
  // Classic Wishbone master: ack is sampled at an edge with cyc/stb still asserted; only
  // afterwards does the master drop them. (Exercises the adapter's ack_q/done gating.)
  tick();
  top->host_valid = 0;
  tick();  // bridge RESP -> IDLE
#else
  top->host_valid = 0;
  tick();  // RESP -> IDLE
#endif
  ++g_xfers;
  if (waits) *waits = n;
  return rd;
}

uint32_t rd32(uint16_t a) { return xfer(false, a, 0); }
void wr32(uint16_t a, uint32_t v) { xfer(true, a, v); }
int state() { return static_cast<int>(rd32(A_STATUS) & 0xF); }
uint32_t status() { return rd32(A_STATUS); }

bool wait_state(std::initializer_list<int> want, uint64_t limit = 5'000'000) {
  for (uint64_t i = 0; i < limit; ++i) {
    const int s = state();
    for (int w : want)
      if (s == w) return true;
  }
  return false;
}

// 256-bit digest read as 8 big-endian words -> hex (same byte order as RTL digest ports).
std::string rd_digest(uint16_t base) {
  Bytes b;
  for (int i = 0; i < 8; ++i) {
    const uint32_t w = rd32(static_cast<uint16_t>(base + 4 * i));
    for (int j = 0; j < 4; ++j) b.push_back(static_cast<uint8_t>(w >> (24 - 8 * j)));
  }
  return hex(b);
}

uint64_t rd64(uint16_t lo) { return rd32(lo) | (static_cast<uint64_t>(rd32(lo + 4)) << 32); }

void set_cfg(const Vec& v) {
  wr32(A_TARIFF, v.tariff);
  wr32(A_CAPS, v.caps);
  wr32(A_MAXCYC_LO, static_cast<uint32_t>(v.max_cycles));
  wr32(A_MAXCYC_HI, static_cast<uint32_t>(v.max_cycles >> 32));
  wr32(A_MAX_OUT, v.max_out);
  wr32(A_MAX_PAGES, v.pages);
  wr32(A_ENTRY, v.entry);
}

Bytes rd_mem(uint32_t n) {
  Bytes m;
  m.reserve(n);
  wr32(A_DBG_MEM_ADDR, 0);
  for (uint32_t i = 0; i < n; ++i) m.push_back(static_cast<uint8_t>(rd32(A_DBG_MEM_DATA)));
  return m;
}

Bytes rd_out(uint32_t n) {
  Bytes m;
  m.reserve(n);
  wr32(A_DBG_OUT_ADDR, 0);
  for (uint32_t i = 0; i < n; ++i) m.push_back(static_cast<uint8_t>(rd32(A_DBG_OUT_DATA)));
  return m;
}

uint32_t rd_reg(uint32_t r) {
  wr32(A_DBG_REG_SEL, r);
  return rd32(A_DBG_REG_DATA);
}

void dispose_and_probe(const std::string& who, uint32_t prev_pages, uint32_t out_depth) {
  wr32(A_CTRL, CTRL_ZERO);
  bool ok = wait_state({ST_IDLE});
  CHECK(who, ok, "zeroize did not return to IDLE");
  if (!ok) return;
  if (prev_pages > 0)
    CHECK(who, (status() >> 6) & 1, "zero_verified not set after dispose");
  CHECK(who, rd32(A_PC) == 0, "pc residue after dispose");
  uint32_t bad_mem = 0, bad_out = 0, bad_reg = 0;
  for (uint8_t b : rd_mem(prev_pages * 4096)) bad_mem += (b != 0);
  for (uint8_t b : rd_out(out_depth)) bad_out += (b != 0);
  for (uint32_t r = 0; r < 32; ++r) bad_reg += (rd_reg(r) != 0);
  CHECK(who, bad_mem == 0 && bad_out == 0 && bad_reg == 0,
        "residue after dispose: mem=%u out=%u regs=%u", bad_mem, bad_out, bad_reg);
}

void stream_image(const Bytes& code) {
  for (uint8_t b : code) wr32(A_LD_DATA, b);
}

bool run_case(const Vec& v) {
  const std::string& n = v.name;
  dispose_and_probe(n, g_prev_pages, kOutDepth);
  set_cfg(v);
  wr32(A_CTRL, CTRL_BEGIN);
  if (!wait_state({ST_LOAD, ST_ERR})) { CHECK(n, false, "begin timeout"); return false; }
  CHECK(n, state() == ST_LOAD, "begin rejected err=0x%x", rd32(A_ERR));
  if (state() != ST_LOAD) return false;
  g_prev_pages = v.pages;

  stream_image(v.code);
  wr32(A_CTRL, CTRL_COMMIT);
  if (!wait_state({ST_LOADED, ST_ERR})) { CHECK(n, false, "commit timeout"); return false; }
  CHECK(n, state() == ST_LOADED, "commit rejected err=0x%x", rd32(A_ERR));
  if (state() != ST_LOADED) return false;

  CHECK(n, !top->irq_o, "irq_o asserted before run");
  wr32(A_CTRL, CTRL_RUN);
  if (!wait_state({ST_DONE})) { CHECK(n, false, "run timeout (state %d)", state()); return false; }
  CHECK(n, top->irq_o, "irq_o not asserted at DONE");

  const uint32_t exit_tag = rd32(A_EXIT_KIND);
  const uint32_t fault = exit_tag == 2 ? rd32(A_FAULT) : 0;
  const uint64_t cycles = rd64(A_CYC_LO);
  const std::string cdig = rd_digest(A_CODE_DIG), odig = rd_digest(A_OUT_DIG),
                    adig = rd_digest(A_ART_DIG);
  CHECK(n, exit_tag == v.exit_tag, "exit_tag %u != %u", exit_tag, v.exit_tag);
  CHECK(n, fault == v.fault_code, "fault_code %u != %u", fault, v.fault_code);
  CHECK(n, cycles == v.cycles, "cycles %llu != %llu", static_cast<unsigned long long>(cycles),
        static_cast<unsigned long long>(v.cycles));
  if (!v.code_digest.empty())
    CHECK(n, cdig == v.code_digest, "code_digest %s != %s", cdig.c_str(), v.code_digest.c_str());
  else
    CHECK(n, cdig == hex(sha256(v.code)), "code_digest != SHA(code)");
  if (!v.out_digest.empty())
    CHECK(n, odig == v.out_digest, "out_digest %s != %s", odig.c_str(), v.out_digest.c_str());
  if (!v.artifact_digest.empty())
    CHECK(n, adig == v.artifact_digest, "artifact_digest %s != %s", adig.c_str(),
          v.artifact_digest.c_str());
  if (v.expect_hw >= 0)
    CHECK(n, rd32(A_MEM_HW) == static_cast<uint32_t>(v.expect_hw), "mem_hw %u != %d",
          rd32(A_MEM_HW), v.expect_hw);
  if (v.expect_caps >= 0)
    CHECK(n, rd32(A_CAPS_EXIT) == static_cast<uint32_t>(v.expect_caps), "caps_at_exit %u != %d",
          rd32(A_CAPS_EXIT), v.expect_caps);
  CHECK(n, rd32(A_TARIFF_O) == v.tariff, "tariff_o %u != %u", rd32(A_TARIFF_O), v.tariff);

  {
    const uint32_t out_len = rd32(A_OUT_LEN);
    const Bytes ob = rd_out(out_len);
    const Bytes od = sha256(ob);
    CHECK(n, hex(od) == odig, "out_digest does not match SHA(out buffer)");
    Bytes art = {'B', 'K', 'A', 'R', 'T', '2', 0, 2, 0, 0, 0, 2, 0,
                 static_cast<uint8_t>(v.tariff), static_cast<uint8_t>(v.tariff >> 8),
                 static_cast<uint8_t>(fault), static_cast<uint8_t>(fault >> 8),
                 static_cast<uint8_t>(exit_tag)};
    for (int j = 0; j < 8; ++j) art.push_back(static_cast<uint8_t>(cycles >> (8 * j)));
    for (int j = 0; j < 4; ++j) art.push_back(static_cast<uint8_t>(ob.size() >> (8 * j)));
    art.insert(art.end(), ob.begin(), ob.end());
    const Bytes cd = sha256(v.code);
    art.insert(art.end(), cd.begin(), cd.end());
    art.insert(art.end(), od.begin(), od.end());
    CHECK(n, hex(sha256(art)) == adig, "artifact_digest does not match host BKART2 recompute");
  }

  Bytes st;
  for (uint32_t r = 0; r < 32; ++r) {
    const uint32_t x = rd_reg(r);
    for (int j = 0; j < 4; ++j) st.push_back(static_cast<uint8_t>(x >> (8 * j)));
  }
  const uint32_t pc = rd32(A_PC);
  for (int j = 0; j < 4; ++j) st.push_back(static_cast<uint8_t>(pc >> (8 * j)));
  const Bytes md = sha256(rd_mem(v.pages * 4096));
  st.insert(st.end(), md.begin(), md.end());
  if (!v.state_digest.empty())
    CHECK(n, hex(sha256(st)) == v.state_digest, "state_digest %s != %s", hex(sha256(st)).c_str(),
          v.state_digest.c_str());

  if (g_verbose)
    std::printf("  %-34s exit=%u fault=%u cycles=%llu hw=%u\n", n.c_str(), exit_tag, fault,
                static_cast<unsigned long long>(cycles), rd32(A_MEM_HW));
  return true;
}

void init_checks() {
  const std::string n = "init";
  Vec v;
  v.name = n;
  v.caps = 2; v.max_cycles = 64; v.max_out = 8; v.pages = 1; v.tariff = 1;
  v.code = {0x73, 0x00, 0x10, 0x00, 0x13, 0x00, 0x00, 0x00};  // ebreak; nop

  auto begin_err = [&](const Vec& x, uint32_t want, const char* what) {
    dispose_and_probe(n, g_prev_pages, kOutDepth);
    g_prev_pages = 0;
    set_cfg(x);
    wr32(A_CTRL, CTRL_BEGIN);
    wait_state({ST_LOAD, ST_ERR});
    const uint32_t s = status();
    CHECK(n, (s & 0xF) == ST_ERR && rd32(A_ERR) == want && ((s >> 9) & 1) && top->irq_o,
          "%s: status=0x%x err=0x%x want 0x%x", what, s, rd32(A_ERR), want);
  };
  Vec t0 = v; t0.tariff = 0;
  begin_err(t0, 0x102, "tariff 0");
  Vec t3 = v; t3.tariff = 3;
  begin_err(t3, 0x102, "tariff 3");
  {
    dispose_and_probe(n, g_prev_pages, kOutDepth);
    g_prev_pages = 0;
    Vec t2 = v; t2.tariff = 2;
    set_cfg(t2);
    wr32(A_CTRL, CTRL_BEGIN);
    wait_state({ST_LOAD, ST_ERR});
    CHECK(n, state() == ST_LOAD, "tariff 2 rejected err=0x%x", rd32(A_ERR));
  }
  Vec p0 = v; p0.pages = 0;
  begin_err(p0, 3, "pages 0");
  Vec p300 = v; p300.pages = 300;
  begin_err(p300, 3, "pages 300");
  Vec pbig = v; pbig.pages = g_ram_pages * 2;
  begin_err(pbig, 0x100, "pages > MAX_PAGES");
  Vec ob = v; ob.max_out = kOutDepth + 1;
  begin_err(ob, 0x100, "max_out > OUT_DEPTH");

  auto commit_err = [&](const Vec& x, uint32_t want, const char* what) {
    dispose_and_probe(n, g_prev_pages, kOutDepth);
    set_cfg(x);
    wr32(A_CTRL, CTRL_BEGIN);
    wait_state({ST_LOAD, ST_ERR});
    g_prev_pages = x.pages;
    stream_image(x.code);
    wr32(A_CTRL, CTRL_COMMIT);
    wait_state({ST_LOADED, ST_ERR});
    CHECK(n, state() == ST_ERR && rd32(A_ERR) == want, "%s: state=%d err=0x%x want 0x%x", what,
          state(), rd32(A_ERR), want);
  };
  Vec unal = v; unal.entry = 2;
  commit_err(unal, 2, "unaligned entry");
  Vec past = v; past.entry = 8;
  commit_err(past, 2, "entry >= code_len");
  Vec caps3 = v; caps3.caps = 3;
  commit_err(caps3, 0x101, "caps 3");
  Vec toolong = v; toolong.code.assign(4097, 0);
  commit_err(toolong, 3, "code_len > mem");
  Vec ok = v;
  dispose_and_probe(n, g_prev_pages, kOutDepth);
  set_cfg(ok);
  wr32(A_CTRL, CTRL_BEGIN);
  wait_state({ST_LOAD, ST_ERR});
  g_prev_pages = ok.pages;
  stream_image(ok.code);
  wr32(A_CTRL, CTRL_COMMIT);
  wait_state({ST_LOADED, ST_ERR});
  CHECK(n, state() == ST_LOADED, "valid image rejected err=0x%x", rd32(A_ERR));
}

// Bridge-only checks (CSR file, registered-request sampling, LD_DATA backpressure / drop).
void bridge_checks() {
  const std::string n = "bridge";
  CHECK(n, rd32(A_MAGIC) == 0x42494C32, "MAGIC 0x%x", rd32(A_MAGIC));
  CHECK(n, rd32(A_VERSION) == 1, "VERSION %u", rd32(A_VERSION));
  CHECK(n, state() == ST_IDLE && !top->irq_o && top->idle_o, "not idle after reset");
  CHECK(n, rd32(A_TARIFF) == 1, "TARIFF reset value %u", rd32(A_TARIFF));
  CHECK(n, rd32(0x0034) == 0 && rd32(0x01F0) == 0 && rd32(0x8000) == 0, "unmapped read != 0");

  // config RW readback
  wr32(A_TARIFF, 0x12345); wr32(A_CAPS, 0x1FF); wr32(A_ENTRY, 0xA5A5A5A4);
  wr32(A_MAXCYC_LO, 0xDEADBEEF); wr32(A_MAXCYC_HI, 0x00000012);
  wr32(A_MAX_OUT, 0x77); wr32(A_MAX_PAGES, 0x1FFFF);
  CHECK(n, rd32(A_TARIFF) == 0x2345 && rd32(A_CAPS) == 0xFF && rd32(A_ENTRY) == 0xA5A5A5A4,
        "cfg RW readback (tariff/caps/entry)");
  CHECK(n, rd64(A_MAXCYC_LO) == 0x00000012DEADBEEFull && rd32(A_MAX_OUT) == 0x77 &&
           rd32(A_MAX_PAGES) == 0xFFFF,
        "cfg RW readback (maxcyc/out/pages)");
  // read-only words ignore writes
  wr32(A_MAGIC, 0); wr32(A_STATUS, 0xFFFFFFFF); wr32(A_CYC_LO, 5);
  CHECK(n, rd32(A_MAGIC) == 0x42494C32 && state() == ST_IDLE && rd32(A_CYC_LO) == 0,
        "RO write not ignored");

  // Registered request: after the bridge samples (1 edge) the pins may change; the held
  // request is what executes. Write TARIFF=7 then perturb addr/wdata while valid is held.
  top->host_valid = 1; top->host_write = 1; top->host_addr = A_TARIFF; top->host_wdata = 7;
  top->eval();
  tick();                       // IDLE: latch
  top->host_addr = A_CAPS;      // perturb (protocol violation; bridge must not care)
  top->host_wdata = 0x55;
  while (!top->host_ready) tick();
  top->host_valid = 0;
  tick();
  CHECK(n, rd32(A_TARIFF) == 7 && rd32(A_CAPS) == 0xFF, "registered request not honoured");
#if defined(BIL_WB_TB)
  // Wishbone: ack is a ONE-cycle pulse even if the master keeps stb asserted.
  top->host_valid = 1; top->host_write = 0; top->host_addr = A_MAGIC;
  top->eval();
  while (!top->host_ready) tick();
  CHECK(n, top->host_rdata == 0x42494C32, "WB ack rdata");
  tick();                       // edge with stb still high: ack must have been one cycle
  CHECK(n, !top->host_ready, "wb_ack not a single-cycle pulse");
  top->host_valid = 0;
  tick(); tick();
  CHECK(n, !top->host_ready, "wb_ack stuck after stb dropped");
#else
  // host_ready is held until valid drops
  top->host_valid = 1; top->host_write = 0; top->host_addr = A_MAGIC;
  top->eval();
  while (!top->host_ready) tick();
  tick(); tick(); tick();
  CHECK(n, top->host_ready && top->host_rdata == 0x42494C32, "RESP not held while valid");
  top->host_valid = 0;
  tick();
  CHECK(n, !top->host_ready, "host_ready stuck after valid dropped");
  CHECK(n, top->host_rdata == 0, "response data retained after retirement");
#endif

  // LD_DATA outside LOAD: dropped, sticky flag, bus does not hang.
  wr32(A_LD_DATA, 0xAA);
  CHECK(n, (status() >> 8) & 1, "ld_drop flag not set");
  wr32(A_CTRL, CTRL_ZERO);
  wait_state({ST_IDLE});
  CHECK(n, !((status() >> 8) & 1), "ld_drop flag not cleared by zeroize");

  // Backpressure: LD_DATA during LOAD stalls while SHA is busy (ld_ready low) yet completes.
  Vec v;
  v.caps = 2; v.max_cycles = 64; v.max_out = 8; v.pages = 1; v.tariff = 1;
  set_cfg(v);
  wr32(A_CTRL, CTRL_BEGIN);
  wait_state({ST_LOAD});
  g_prev_pages = 1;
  uint64_t maxw = 0, w = 0;
  for (int i = 0; i < 128; ++i) {
    xfer(true, A_LD_DATA, i, &w);
    maxw = std::max(maxw, w);
  }
  CHECK(n, maxw >= 1, "LD_DATA never waited (expected host_ready stall on SHA block boundary)");
  CHECK(n, !((status() >> 8) & 1), "unexpected ld_drop during LOAD");
  if (g_verbose) std::printf("  bridge: LD_DATA max wait %llu cycles\n", (unsigned long long)maxw);
  wr32(A_CTRL, CTRL_ZERO);
  wait_state({ST_IDLE});
  g_prev_pages = 0;
}

// No run's bytes may outlive the next BEGIN or ZEROIZE, whatever MAX_PAGES says. Each case
// leaves a marker in the last RAM page, then takes a path that must not keep it.
void residue_checks() {
  const std::string n = "residue";
  const uint32_t last = (g_ram_pages - 1) * 4096;
  const Bytes mark = {0x53, 0x45, 0x43, 0x52, 0x45, 0x54, 0x21, 0x21};
  Vec v;
  v.caps = 2; v.max_cycles = 64; v.max_out = 8; v.tariff = 1;

  auto begin = [&](uint32_t pages) {
    v.pages = pages;
    set_cfg(v);
    wr32(A_CTRL, CTRL_BEGIN);
    wait_state({ST_LOAD, ST_ERR});
  };
  auto peek = [&]() {
    Bytes m;
    wr32(A_DBG_MEM_ADDR, last);
    for (size_t i = 0; i < mark.size(); ++i)
      m.push_back(static_cast<uint8_t>(rd32(A_DBG_MEM_DATA)));
    return m;
  };
  auto plant = [&]() {
    begin(g_ram_pages);
    Bytes img(last, 0);
    img.insert(img.end(), mark.begin(), mark.end());
    stream_image(img);
    CHECK(n, peek() == mark, "marker not planted");
  };
  const Bytes zero(mark.size(), 0);
  auto zeroize_clean = [&](const char* what) {
    wr32(A_CTRL, CTRL_ZERO);
    wait_state({ST_IDLE});
    CHECK(n, peek() == zero, "%s: last page survives ZEROIZE", what);
    CHECK(n, (status() >> 6) & 1, "%s: zero_verified not set", what);
  };

  plant();
  zeroize_clean("same size");

  plant();
  begin(1);
  CHECK(n, peek() == zero, "smaller BEGIN: previous run readable");
  zeroize_clean("smaller BEGIN");

  plant();
  begin(g_ram_pages * 2);  // rejected: ERR, nothing loaded
  CHECK(n, state() == ST_ERR, "oversize BEGIN accepted");
  zeroize_clean("rejected BEGIN");

  plant();
  begin(g_ram_pages * 2);
  begin(1);
  CHECK(n, peek() == zero, "rejected then smaller BEGIN: previous run readable");

  plant();
  reset();
  zeroize_clean("reset");

  plant();
  reset();
  begin(1);
  CHECK(n, peek() == zero, "reset then smaller BEGIN: previous run readable");
  zeroize_clean("reset then BEGIN");
  g_prev_pages = 0;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string vecdir, filter, subset = "all";
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a == "--vectors" && i + 1 < argc) vecdir = argv[++i];
    else if (a == "--filter" && i + 1 < argc) filter = argv[++i];
    else if (a == "--subset" && i + 1 < argc) subset = argv[++i];
    else if (a == "--ram-pages" && i + 1 < argc) g_ram_pages = static_cast<uint32_t>(std::atoi(argv[++i]));
    else if (a == "-v") g_verbose = true;
  }
  top = new BilDut;
  reset();

  bridge_checks();
  residue_checks();

  if (vecdir.empty()) {
    std::printf("%s %s (%d checks, %d failed) -- smoke only; no parity claim\n", kBanner,
                g_fail ? "SMOKE FAILED" : "smoke: OK", g_checks, g_fail);
    delete top;
    return g_fail ? 1 : 0;
  }

  init_checks();

  static const char* kChamber7[] = {"v2_cmp4_", "v2_lenN_", "v2_pack2_", "v2_policy_",
                                    "v2_rev4_", "v2_rot4_", "v2_sum4_"};
  auto in_subset = [&](const Vec& v) {
    if (subset == "all") return true;
    if (subset == "named") return v.tier != "corpus";
    if (subset == "chamber7") {
      for (const char* p : kChamber7)
        if (v.name.rfind(p, 0) == 0) return true;
      return false;
    }
    return true;
  };

  std::vector<Vec> cases;
  std::vector<std::filesystem::path> files;
  for (const auto& e : std::filesystem::directory_iterator(vecdir))
    if (e.path().extension() == ".vec") files.push_back(e.path());
  std::sort(files.begin(), files.end());
  size_t named = 0;
  for (const auto& p : files) {
    Vec v;
    if (!load_vec(p, v)) { std::printf("FAIL cannot parse %s\n", p.c_str()); ++g_fail; continue; }
    cases.push_back(std::move(v));
    ++named;
  }
  if (subset != "chamber7")
    for (auto& v : directed_cases()) cases.push_back(std::move(v));
  size_t corp = 0;
  const auto corpus = std::filesystem::path(vecdir) / "corpus.txt";
  if (subset == "all" && std::filesystem::exists(corpus)) {
    const size_t before = cases.size();
    load_corpus(corpus, cases);
    corp = cases.size() - before;
  }
  if (named == 0) { std::printf("FAIL no .vec files in %s\n", vecdir.c_str()); ++g_fail; }

  size_t ran = 0;
  std::map<std::string, std::pair<int, int>> tiers;
  for (const auto& v : cases) {
    if (!in_subset(v)) continue;
    if (!filter.empty() && v.name.find(filter) == std::string::npos) continue;
    const int fail_before = g_fail;
    run_case(v);
    ++ran;
    auto& t = tiers[v.tier];
    ++t.first;
    if (g_fail == fail_before) ++t.second;
  }
  dispose_and_probe("final", g_prev_pages, kOutDepth);

  std::printf("%s [%s]: %zu cases run (%zu named in dir + %zu corpus loaded), "
              "%llu bus xfers, %llu clocks\n",
              kTarget, subset.c_str(), ran, named, corp, static_cast<unsigned long long>(g_xfers),
              static_cast<unsigned long long>(g_clocks));
  for (const auto& [tier, c] : tiers)
    std::printf("  %-14s %d/%d ok\n", tier.c_str(), c.second, c.first);
  std::printf("%s PARITY %s (%d checks, %d failed)\n", kBanner, g_fail ? "FAILED" : "OK",
              g_checks, g_fail);
  delete top;
  return g_fail ? 1 : 0;
}
