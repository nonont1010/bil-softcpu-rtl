// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Verilator harness for the BilISA `bilisa/2` device (bil_bilisa_top).
//
//   Vbil_bilisa_top --vectors tb/bilisa_vectors [--filter SUBSTR] [-v]
//
// Per case (drives only the device's command / image-stream ports):
//   zeroize -> residue probe -> begin -> stream image -> commit -> run -> compare
// and compares against the bilkrnl-pinned goldens (tools/gen_bilisa_vectors.py):
//   * exit_tag / fault_code / cycles
//   * code_digest / out_digest / artifact_digest (BKART2) computed IN RTL
//   * architectural end-state digest (x0..x31, pc, SHA(mem)) read via debug ports
//     and hashed here (bilkrnl `bil_bilisa_state_digest`)
// plus a handful of init-validation checks (bad tariff / pages / entry / caps).
//
// Built with -DBIL_LOCKSTEP (`make -C sim bilisa-dpi`) the same run additionally links the real
// bilkrnl C oracle (softcpu/qemu/bil_bilisa.c) and, for EVERY architectural retire, calls
// bil_bilisa_step() and compares RTL vs C: pc, cycles, x0..x31, out_len, caps, mem high-water,
// guest-RAM / out-buffer bytes written by the retire, and (terminal retire) exit / fault kind /
// fault payload. At end of case the C state digest is compared to the RTL-derived one. This is a
// direct C-linkage lockstep (no SystemVerilog `import "DPI-C"`).

#include "Vbil_bilisa_top.h"
#include "verilated.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#ifdef BIL_LOCKSTEP
extern "C" {
#include "bil_bilisa.h"
}
#endif

namespace {

using Bytes = std::vector<uint8_t>;

// ---- SHA-256 reference (host side) -----------------------------------------------
Bytes sha256(const Bytes& msg) {
  static const uint32_t K[64] = {
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
      0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
      0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
      0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
      0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
      0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
      0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
      0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
      0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
      0xc67178f2};
  auto rotr = [](uint32_t x, int n) { return (x >> n) | (x << (32 - n)); };
  uint32_t h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  Bytes m = msg;
  const uint64_t bits = static_cast<uint64_t>(msg.size()) * 8;
  m.push_back(0x80);
  while (m.size() % 64 != 56) m.push_back(0);
  for (int i = 7; i >= 0; --i) m.push_back(static_cast<uint8_t>(bits >> (8 * i)));
  for (size_t off = 0; off < m.size(); off += 64) {
    uint32_t w[64];
    for (int i = 0; i < 16; ++i)
      w[i] = (uint32_t(m[off + 4 * i]) << 24) | (uint32_t(m[off + 4 * i + 1]) << 16) |
             (uint32_t(m[off + 4 * i + 2]) << 8) | uint32_t(m[off + 4 * i + 3]);
    for (int i = 16; i < 64; ++i) {
      uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; ++i) {
      uint32_t S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      uint32_t ch = (e & f) ^ (~e & g);
      uint32_t t1 = hh + S1 + ch + K[i] + w[i];
      uint32_t S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
      uint32_t t2 = S0 + mj;
      hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
  }
  Bytes out(32);
  for (int i = 0; i < 8; ++i)
    for (int j = 0; j < 4; ++j) out[4 * i + j] = static_cast<uint8_t>(h[i] >> (24 - 8 * j));
  return out;
}

std::string hex(const Bytes& b) {
  static const char* d = "0123456789abcdef";
  std::string s;
  for (uint8_t c : b) { s.push_back(d[c >> 4]); s.push_back(d[c & 15]); }
  return s;
}

Bytes unhex(const std::string& s) {
  Bytes b;
  for (size_t i = 0; i + 1 < s.size(); i += 2)
    b.push_back(static_cast<uint8_t>(std::stoul(s.substr(i, 2), nullptr, 16)));
  return b;
}

// RTL digest port (256 bit, byte 0 in the MSB) -> hex
std::string wide_hex(const VlWide<8>& w) {
  Bytes b(32);
  for (int i = 0; i < 8; ++i) {
    const uint32_t word = w[7 - i];  // VlWide word 0 is the least-significant word
    for (int j = 0; j < 4; ++j) b[4 * i + j] = static_cast<uint8_t>(word >> (24 - 8 * j));
  }
  return hex(b);
}

// ---- vectors ---------------------------------------------------------------------------
struct Vec {
  std::string name, tier;
  uint32_t tariff = 1, caps = 0, max_out = 0, entry = 0, pages = 1;
  uint64_t max_cycles = 0, cycles = 0;
  uint32_t exit_tag = 0, fault_code = 0;
  std::string state_digest, code_digest, out_digest, artifact_digest;  // digests may be empty
  int expect_hw = -1, expect_caps = -1;  // directed cases only (not in bilkrnl goldens)
  Bytes code;
};

bool load_vec(const std::filesystem::path& p, Vec& v) {
  std::ifstream f(p);
  if (!f) return false;
  std::string line;
  while (std::getline(f, line)) {
    if (line.empty() || line[0] == '#') continue;
    const auto eq = line.find('=');
    if (eq == std::string::npos) continue;
    const std::string k = line.substr(0, eq), val = line.substr(eq + 1);
    auto u = [&] { return std::stoull(val, nullptr, 0); };
    if (k == "name") v.name = val;
    else if (k == "tier") v.tier = val;
    else if (k == "tariff") v.tariff = static_cast<uint32_t>(u());
    else if (k == "caps") v.caps = static_cast<uint32_t>(u());
    else if (k == "max_cycles") v.max_cycles = u();
    else if (k == "max_out") v.max_out = static_cast<uint32_t>(u());
    else if (k == "max_pages") v.pages = static_cast<uint32_t>(u());
    else if (k == "entry") v.entry = static_cast<uint32_t>(u());
    else if (k == "exit_tag") v.exit_tag = static_cast<uint32_t>(u());
    else if (k == "fault_code") v.fault_code = static_cast<uint32_t>(u());
    else if (k == "cycles") v.cycles = u();
    else if (k == "state_digest") v.state_digest = val;
    else if (k == "code_digest") v.code_digest = val;
    else if (k == "out_digest") v.out_digest = val;
    else if (k == "artifact_digest") v.artifact_digest = val;
    else if (k == "code") v.code = unhex(val);
  }
  return !v.name.empty();
}

// corpus.txt: caps max_cycles max_out pages exit_tag fault_code cycles artifact_digest
//             state_digest code_hex
void load_corpus(const std::filesystem::path& p, std::vector<Vec>& out) {
  std::ifstream f(p);
  std::string line;
  int n = 0;
  while (std::getline(f, line)) {
    if (line.empty() || line[0] == '#') continue;
    std::istringstream is(line);
    Vec v;
    std::string code_hex;
    is >> v.caps >> v.max_cycles >> v.max_out >> v.pages >> v.exit_tag >> v.fault_code >>
        v.cycles >> v.artifact_digest >> v.state_digest >> code_hex;
    v.name = "corpus_" + std::to_string(n++);
    v.tier = "corpus";
    v.code = unhex(code_hex);
    out.push_back(std::move(v));
  }
}

// ---- harness -----------------------------------------------------------------------------
Vbil_bilisa_top* top = nullptr;
int g_fail = 0, g_checks = 0;
uint64_t g_clocks = 0;
bool g_verbose = false;
uint32_t g_ram_pages = 16;

enum : int { ST_IDLE = 0, ST_CLEAR, ST_LOAD, ST_COMMIT, ST_LOADED, ST_RUN, ST_DIGEST, ST_DONE,
             ST_ERR };

void tick() {
  top->clk = 0;
  top->eval();
  top->clk = 1;
  top->eval();
  ++g_clocks;
}

void settle() { top->eval(); }

void reset() {
  top->rst_n = 0;
  top->begin_i = top->commit_i = top->run_i = top->zeroize_i = 0;
  top->ld_valid_i = 0;
  top->ld_data_i = 0;
  top->dbg_reg_i = 0;
  top->dbg_mem_addr_i = 0;
  top->dbg_out_addr_i = 0;
  top->tariff_i = 1;
  for (int i = 0; i < 4; ++i) tick();
  top->rst_n = 1;
  tick();
}

void pulse(CData& sig) {
  sig = 1;
  tick();
  sig = 0;
}

bool wait_state(std::initializer_list<int> want, uint64_t limit = 20'000'000) {
  for (uint64_t i = 0; i < limit; ++i) {
    settle();
    for (int w : want)
      if (top->state_o == w) return true;
    tick();
  }
  return false;
}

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

void set_cfg(const Vec& v) {
  top->tariff_i = static_cast<uint16_t>(v.tariff);
  top->caps_i = static_cast<uint8_t>(v.caps);
  top->max_cycles_i = v.max_cycles;
  top->max_out_i = v.max_out;
  top->max_pages_i = static_cast<uint16_t>(v.pages);
  top->entry_i = v.entry;
}

// Sync dbg_mem: present address for one clock, then sample.
uint8_t rd_dbg_mem(uint32_t a) {
  top->dbg_mem_addr_i = a;
  tick();
  settle();
  return top->dbg_mem_o;
}

// Dispose and probe the zeroize manifest rows: RAM (previous extent), out buffer, regs, pc.
// Also checks zero_verified_o (M5 dispose readback).
void dispose_and_probe(const std::string& who, uint32_t prev_pages, uint32_t out_depth) {
  pulse(top->zeroize_i);
  bool ok = wait_state({ST_IDLE});
  CHECK(who, ok, "zeroize did not return to IDLE");
  if (!ok) return;
  if (prev_pages > 0)
    CHECK(who, top->zero_verified_o == 1, "zero_verified_o not set after dispose");
  uint32_t bad_mem = 0, bad_out = 0, bad_reg = 0;
  for (uint32_t a = 0; a < prev_pages * 4096; ++a) {
    if (rd_dbg_mem(a) != 0) ++bad_mem;
  }
  for (uint32_t a = 0; a < out_depth; ++a) {
    top->dbg_out_addr_i = a;
    settle();
    if (top->dbg_out_o != 0) ++bad_out;
  }
  for (uint32_t r = 0; r < 32; ++r) {
    top->dbg_reg_i = r;
    settle();
    if (top->dbg_reg_o != 0) ++bad_reg;
  }
  CHECK(who, bad_mem == 0 && bad_out == 0 && bad_reg == 0 && top->dbg_pc_o == 0,
        "residue after dispose: mem=%u out=%u regs=%u pc=0x%x", bad_mem, bad_out, bad_reg,
        top->dbg_pc_o);
}

// Stream the image through the ready/valid port.
void stream_image(const Bytes& code) {
  for (uint8_t b : code) {
    top->ld_valid_i = 1;
    top->ld_data_i = b;
    settle();
    uint64_t guard = 0;
    while (!top->ld_ready_o && guard++ < 1000) {
      tick();
      settle();
    }
    tick();  // accepted at this edge
  }
  top->ld_valid_i = 0;
}

uint32_t g_prev_pages = 0;
const uint32_t kOutDepth = 4096;


#ifdef BIL_LOCKSTEP
// ---- per-retire lockstep vs bil_bilisa_step (C oracle) ---------------------------------------
BilIsaVm g_cvm;
bool g_cvm_live = false;
bool g_lock_diverged = false;  // first divergence seen in this case; end-of-case C compares are moot
uint64_t g_retires = 0, g_lock_cases = 0;
std::map<uint32_t, uint64_t> g_retires_by_tariff;
const int kMaxLockMsgs = 20;  // cap first-divergence spam
int g_lock_msgs = 0;

void cvm_release() {
  if (g_cvm_live) { bil_bilisa_free(&g_cvm); g_cvm_live = false; }
}

// Drive `run`, step the C oracle on every RTL retire pulse. Returns false on timeout / setup fail.
bool lockstep_run(const Vec& v) {
  const std::string& n = v.name;
  cvm_release();
  BilBudget b;
  b.max_cycles = v.max_cycles;
  b.max_out_bytes = v.max_out;
  b.max_mem_pages = static_cast<uint16_t>(v.pages);
  const int rc = bil_bilisa_init_tariff(&g_cvm, v.code.data(), static_cast<uint32_t>(v.code.size()),
                                        v.entry, b, static_cast<uint8_t>(v.caps),
                                        static_cast<uint8_t>(v.tariff));
  CHECK(n, rc == 0, "lockstep: C oracle rejected init (rc=%d) but RTL accepted", rc);
  if (rc != 0) return false;
  g_cvm_live = true;
  ++g_lock_cases;
  g_lock_diverged = false;

  pulse(top->run_i);

  struct W { uint32_t addr; uint8_t byte; };
  std::vector<W> mem_w, out_w;
  uint64_t retire = 0;
  bool c_done = false;
  bool diverged = false;

  auto fail = [&](const char* what, uint64_t rtl, uint64_t c) {
    ++g_fail;
    ++g_checks;
    diverged = true;
    g_lock_diverged = true;
    if (g_lock_msgs++ < kMaxLockMsgs)
      std::printf("FAIL [%s] retire#%llu %s: rtl=0x%llx c=0x%llx\n", n.c_str(),
                  static_cast<unsigned long long>(retire), what,
                  static_cast<unsigned long long>(rtl), static_cast<unsigned long long>(c));
  };
  auto cmp = [&](const char* what, uint64_t rtl, uint64_t c) {
    ++g_checks;
    if (rtl != c) fail(what, rtl, c);
  };

  for (uint64_t i = 0; i < 20'000'000; ++i) {
    settle();
    // pre-edge trace of this clock's writes (belong to the instruction in flight)
    if (top->trc_wr_en_o) {
      const uint32_t a = top->trc_wr_addr_o, d = top->trc_wr_data_o, be = top->trc_wr_be_o;
      for (int k = 0; k < 4; ++k)
        if (be & (1u << k)) mem_w.push_back({a + static_cast<uint32_t>(k), static_cast<uint8_t>(d >> (8 * k))});
    }
    if (top->trc_out_we_o) out_w.push_back({top->trc_out_waddr_o, top->trc_out_wdata_o});

    if (top->retire_o && !c_done) {
      ++retire;
      BilIsaResult r;
      std::memset(&r, 0, sizeof(r));
      const int st = bil_bilisa_step(&g_cvm, &r);
      ++g_retires;
      ++g_retires_by_tariff[v.tariff];

      cmp("pc", top->dbg_pc_o, g_cvm.pc);
      cmp("cycles", top->cycles_o, g_cvm.account.cycles);
      for (uint32_t k = 0; k < 32; ++k) {
        top->dbg_reg_i = static_cast<uint8_t>(k);
        settle();
        if (top->dbg_reg_o != g_cvm.x[k]) {
          char nm[16];
          std::snprintf(nm, sizeof nm, "x%u", k);
          fail(nm, top->dbg_reg_o, g_cvm.x[k]);
        }
        ++g_checks;
      }
      cmp("out_len", top->out_len_o, g_cvm.out_len);
      cmp("caps", top->caps_at_exit_o, g_cvm.caps);
      cmp("mem_hw", top->mem_hw_o, g_cvm.account.mem_high_water_pages);
      for (const auto& w : mem_w) {
        ++g_checks;
        const uint8_t cb = w.addr < g_cvm.mem_bytes ? g_cvm.mem[w.addr] : 0xee;
        if (w.addr >= g_cvm.mem_bytes || cb != w.byte) fail("mem_write", (uint64_t(w.addr) << 8) | w.byte, (uint64_t(w.addr) << 8) | cb);
      }
      for (const auto& w : out_w) {
        ++g_checks;
        const uint8_t cb = w.addr < g_cvm.out_len ? g_cvm.out[w.addr] : 0xee;
        if (w.addr >= g_cvm.out_len || cb != w.byte) fail("out_write", (uint64_t(w.addr) << 8) | w.byte, (uint64_t(w.addr) << 8) | cb);
      }
      mem_w.clear();
      out_w.clear();

      if (st != BIL_STEP_CONTINUE) {
        c_done = true;
        const uint32_t ek = r.exit_kind;
        // RTL terminal state is visible on the retire cycle itself.
        ++g_checks;
        if (top->exit_kind_o != ek) fail("exit_kind", top->exit_kind_o, ek);
        cmp("fault_kind", top->exit_kind_o == 2 ? top->fault_kind_o : 0, r.fault_kind);
        if (ek == BIL_EXIT_FAULT) cmp("fault_payload", top->fault_payload_o, r.fault_payload);
        cmp("step_class", st, ek == BIL_EXIT_FAULT ? BIL_STEP_FAULT : BIL_STEP_EXIT);
      } else {
        // CONTINUE: RTL must not be terminal
        ++g_checks;
        if (top->exit_kind_o != 0 || top->done_o) fail("premature_done", top->exit_kind_o, 0);
      }
      if (diverged) break;  // first divergence only; later state is meaningless
    }
    if (top->state_o == ST_DONE || top->state_o == ST_ERR) break;
    tick();
  }
  if (!c_done && !diverged) {
    ++g_fail; ++g_checks;
    std::printf("FAIL [%s] lockstep: RTL reached DONE/timeout without terminal retire vs C\n", n.c_str());
  }
  if (diverged) {
    // let the RTL finish so the rest of the harness (dispose probe) stays coherent
    wait_state({ST_DONE, ST_ERR});
  }
  return true;
}

// End of case (pre-dispose): C end-state digest vs RTL-derived `st` digest; out bytes.
void lockstep_end(const std::string& n, const Bytes& rtl_state_digest, const Bytes& rtl_out) {
  if (!g_cvm_live || g_lock_diverged) return;
  uint8_t cd[32];
  bil_bilisa_state_digest(&g_cvm, cd);
  CHECK(n, hex(Bytes(cd, cd + 32)) == hex(rtl_state_digest), "lockstep: RTL state digest != C state digest");
  CHECK(n, rtl_out.size() == g_cvm.out_len &&
               (rtl_out.empty() || std::memcmp(rtl_out.data(), g_cvm.out, rtl_out.size()) == 0),
        "lockstep: out buffer != C out buffer (rtl len %zu, c len %u)", rtl_out.size(), g_cvm.out_len);
}
#endif

// Returns true when the case ran through to DONE.
bool run_case(const Vec& v) {
  const std::string& n = v.name;
  dispose_and_probe(n, g_prev_pages, kOutDepth);
  set_cfg(v);
  pulse(top->begin_i);
  if (!wait_state({ST_LOAD, ST_ERR})) { CHECK(n, false, "begin timeout"); return false; }
  CHECK(n, top->state_o == ST_LOAD, "begin rejected err=0x%x", top->err_o);
  if (top->state_o != ST_LOAD) return false;
  g_prev_pages = v.pages;

  stream_image(v.code);
  pulse(top->commit_i);
  if (!wait_state({ST_LOADED, ST_ERR})) { CHECK(n, false, "commit timeout"); return false; }
  CHECK(n, top->state_o == ST_LOADED, "commit rejected err=0x%x", top->err_o);
  if (top->state_o != ST_LOADED) return false;

#ifdef BIL_LOCKSTEP
  lockstep_run(v);
  if (top->state_o != ST_DONE) { CHECK(n, false, "run did not reach DONE (state %d)", top->state_o); return false; }
#else
  pulse(top->run_i);
  if (!wait_state({ST_DONE})) { CHECK(n, false, "run timeout (state %d)", top->state_o); return false; }
#endif
  settle();

  const uint32_t exit_tag = top->exit_kind_o;
  const uint32_t fault = exit_tag == 2 ? top->fault_kind_o : 0;
  CHECK(n, exit_tag == v.exit_tag, "exit_tag %u != %u", exit_tag, v.exit_tag);
  CHECK(n, fault == v.fault_code, "fault_code %u != %u", fault, v.fault_code);
  CHECK(n, top->cycles_o == v.cycles, "cycles %llu != %llu",
        static_cast<unsigned long long>(top->cycles_o),
        static_cast<unsigned long long>(v.cycles));
  if (!v.code_digest.empty()) {
    CHECK(n, wide_hex(top->code_digest_o) == v.code_digest, "code_digest %s != %s",
          wide_hex(top->code_digest_o).c_str(), v.code_digest.c_str());
  } else {
    CHECK(n, wide_hex(top->code_digest_o) == hex(sha256(v.code)), "code_digest != SHA(code)");
  }
  if (!v.out_digest.empty())
    CHECK(n, wide_hex(top->out_digest_o) == v.out_digest, "out_digest %s != %s",
          wide_hex(top->out_digest_o).c_str(), v.out_digest.c_str());
  if (!v.artifact_digest.empty())
    CHECK(n, wide_hex(top->artifact_digest_o) == v.artifact_digest, "artifact_digest %s != %s",
          wide_hex(top->artifact_digest_o).c_str(), v.artifact_digest.c_str());
  if (v.expect_hw >= 0) CHECK(n, top->mem_hw_o == v.expect_hw, "mem_hw %u != %d", top->mem_hw_o, v.expect_hw);
  if (v.expect_caps >= 0)
    CHECK(n, top->caps_at_exit_o == v.expect_caps, "caps_at_exit %u != %d", top->caps_at_exit_o,
          v.expect_caps);
  CHECK(n, top->tariff_o == v.tariff, "tariff_o %u != %u", top->tariff_o, v.tariff);

  // out bytes vs out_digest, and BKART2 framing, recomputed on the host from RTL outputs
  {
    Bytes ob;
    for (uint32_t i = 0; i < top->out_len_o; ++i) {
      top->dbg_out_addr_i = i;
      settle();
      ob.push_back(top->dbg_out_o);
    }
    const Bytes od = sha256(ob);
    CHECK(n, hex(od) == wide_hex(top->out_digest_o), "out_digest does not match SHA(out buffer)");
    Bytes art = {'B', 'K', 'A', 'R', 'T', '2', 0, 2, 0, 0, 0, 2, 0,
                 static_cast<uint8_t>(v.tariff), static_cast<uint8_t>(v.tariff >> 8),
                 static_cast<uint8_t>(fault), static_cast<uint8_t>(fault >> 8),
                 static_cast<uint8_t>(exit_tag)};
    for (int j = 0; j < 8; ++j) art.push_back(static_cast<uint8_t>(top->cycles_o >> (8 * j)));
    for (int j = 0; j < 4; ++j) art.push_back(static_cast<uint8_t>(ob.size() >> (8 * j)));
    art.insert(art.end(), ob.begin(), ob.end());
    const Bytes cd = sha256(v.code);
    art.insert(art.end(), cd.begin(), cd.end());
    art.insert(art.end(), od.begin(), od.end());
    CHECK(n, hex(sha256(art)) == wide_hex(top->artifact_digest_o),
          "artifact_digest does not match host BKART2 recompute");
  }

  // architectural end-state digest (pre-dispose)
  Bytes st;
  for (uint32_t r = 0; r < 32; ++r) {
    top->dbg_reg_i = r;
    settle();
    const uint32_t x = top->dbg_reg_o;
    for (int j = 0; j < 4; ++j) st.push_back(static_cast<uint8_t>(x >> (8 * j)));
  }
  const uint32_t pc = top->dbg_pc_o;
  for (int j = 0; j < 4; ++j) st.push_back(static_cast<uint8_t>(pc >> (8 * j)));
  Bytes mem(v.pages * 4096);
  for (uint32_t a = 0; a < mem.size(); ++a) mem[a] = rd_dbg_mem(a);
  const Bytes md = sha256(mem);
  st.insert(st.end(), md.begin(), md.end());
#ifdef BIL_LOCKSTEP
  {
    Bytes ob;
    for (uint32_t i = 0; i < top->out_len_o; ++i) {
      top->dbg_out_addr_i = i;
      settle();
      ob.push_back(top->dbg_out_o);
    }
    lockstep_end(n, sha256(st), ob);
  }
#endif
  if (!v.state_digest.empty())
    CHECK(n, hex(sha256(st)) == v.state_digest, "state_digest %s != %s", hex(sha256(st)).c_str(),
          v.state_digest.c_str());

  if (g_verbose)
    std::printf("  %-34s exit=%u fault=%u cycles=%llu hw=%u\n", n.c_str(), exit_tag, fault,
                static_cast<unsigned long long>(top->cycles_o), top->mem_hw_o);
  return true;
}

// begin / commit validation (no run)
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
    pulse(top->begin_i);
    wait_state({ST_LOAD, ST_ERR});
    CHECK(n, top->state_o == ST_ERR && top->err_o == want, "%s: state=%d err=0x%x want 0x%x", what,
          top->state_o, top->err_o, want);
  };
  Vec t0 = v; t0.tariff = 0;
  begin_err(t0, 0x102, "tariff 0");
  Vec t3 = v; t3.tariff = 3;
  begin_err(t3, 0x102, "tariff 3");
  // tariff 2 is accepted at begin (XL pulse); exercised by v2t2_* vectors
  {
    dispose_and_probe(n, g_prev_pages, kOutDepth);
    g_prev_pages = 0;
    Vec t2 = v; t2.tariff = 2;
    set_cfg(t2);
    pulse(top->begin_i);
    wait_state({ST_LOAD, ST_ERR});
    CHECK(n, top->state_o == ST_LOAD, "tariff 2 rejected err=0x%x", top->err_o);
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
    pulse(top->begin_i);
    wait_state({ST_LOAD, ST_ERR});
    g_prev_pages = x.pages;
    stream_image(x.code);
    pulse(top->commit_i);
    wait_state({ST_LOADED, ST_ERR});
    CHECK(n, top->state_o == ST_ERR && top->err_o == want, "%s: state=%d err=0x%x want 0x%x", what,
          top->state_o, top->err_o, want);
  };
  Vec unal = v; unal.entry = 2;
  commit_err(unal, 2, "unaligned entry");
  Vec past = v; past.entry = 8;
  commit_err(past, 2, "entry >= code_len");
  Vec caps3 = v; caps3.caps = 3;
  commit_err(caps3, 0x101, "caps 3");
  Vec toolong = v; toolong.code.assign(4097, 0);
  commit_err(toolong, 3, "code_len > mem");
  // empty image is legal: first fetch faults? entry 0 with len 0 passes init; PC_OOB only if mem < 4
  Vec ok = v;
  dispose_and_probe(n, g_prev_pages, kOutDepth);
  set_cfg(ok);
  pulse(top->begin_i);
  wait_state({ST_LOAD, ST_ERR});
  g_prev_pages = ok.pages;
  stream_image(ok.code);
  pulse(top->commit_i);
  wait_state({ST_LOADED, ST_ERR});
  CHECK(n, top->state_o == ST_LOADED, "valid image rejected err=0x%x", top->err_o);
}

// Hand-assembled programs for paths the pinned corpus does not reach (page-boundary access,
// multi-page high-water, bil.weaken strengthen/equal). Expected values follow bil_bilisa.c.
std::vector<Vec> directed_cases() {
  auto words = [](std::initializer_list<uint32_t> w) {
    Bytes b;
    for (uint32_t x : w)
      for (int j = 0; j < 4; ++j) b.push_back(static_cast<uint8_t>(x >> (8 * j)));
    return b;
  };
  const uint32_t LUI_X1_1 = 0x000010b7, ADDI_M4 = 0xffc08093, ADDI_M3 = 0xffd08093,
                 LW = 0x0000a103, LB = 0x00008103, EBREAK = 0x00100073,
                 WEAKEN1 = 0x0210007b, WEAKEN2 = 0x0220007b;
  auto mk = [&](const char* name, uint32_t pages, Bytes code, uint32_t exit_tag, uint32_t fault,
                uint64_t cycles, int hw, int caps) {
    Vec v;
    v.name = std::string("directed_") + name;
    v.tier = "directed";
    v.caps = 2; v.max_cycles = 64; v.max_out = 8; v.pages = pages;
    v.exit_tag = exit_tag; v.fault_code = fault; v.cycles = cycles;
    v.expect_hw = hw; v.expect_caps = caps;
    v.code = std::move(code);
    return v;
  };
  std::vector<Vec> d;
  d.push_back(mk("lw_last_word", 1, words({LUI_X1_1, ADDI_M4, LW, EBREAK}), 0, 0, 4, 1, 2));
  d.push_back(mk("lw_cross_end_oob", 1, words({LUI_X1_1, ADDI_M3, LW, EBREAK}), 2, 3, 3, 1, 2));
  d.push_back(mk("lw_cross_page_ok", 2, words({LUI_X1_1, ADDI_M3, LW, EBREAK}), 0, 0, 4, 2, 2));
  d.push_back(mk("lb_second_page", 2, words({LUI_X1_1, LB, EBREAK}), 0, 0, 3, 2, 2));
  d.push_back(mk("weaken_equal", 1, words({WEAKEN1, WEAKEN1, EBREAK}), 0, 0, 3, 0, 1));
  d.push_back(mk("weaken_strengthen", 1, words({WEAKEN1, WEAKEN2, EBREAK}), 2, 5, 2, 0, 1));
  return d;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::string vecdir, filter;
  for (int i = 1; i < argc; ++i) {
    const std::string a = argv[i];
    if (a == "--vectors" && i + 1 < argc) vecdir = argv[++i];
    else if (a == "--filter" && i + 1 < argc) filter = argv[++i];
    else if (a == "--ram-pages" && i + 1 < argc) g_ram_pages = static_cast<uint32_t>(std::atoi(argv[++i]));
    else if (a == "-v") g_verbose = true;
  }
  top = new Vbil_bilisa_top;
  reset();
  CHECK(std::string("reset"), top->state_o == ST_IDLE && !top->busy_o, "not idle after reset");

  if (vecdir.empty()) {
    std::printf("bilisa smoke: idle OK (no --vectors given; no parity claim)\n");
    delete top;
    return g_fail ? 1 : 0;
  }

  init_checks();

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
  {
    auto d = directed_cases();
    for (auto& v : d) cases.push_back(std::move(v));
  }
  const auto corpus = std::filesystem::path(vecdir) / "corpus.txt";
  size_t corp = 0;
  if (std::filesystem::exists(corpus)) {
    const size_t before = cases.size();
    load_corpus(corpus, cases);
    corp = cases.size() - before;
  }
  if (named == 0) { std::printf("FAIL no .vec files in %s\n", vecdir.c_str()); ++g_fail; }

  size_t ran = 0, passed_before = 0;
  std::map<std::string, std::pair<int, int>> tiers;  // tier -> (ran, ok)
  for (const auto& v : cases) {
    if (!filter.empty() && v.name.find(filter) == std::string::npos) continue;
    const int fail_before = g_fail;
    run_case(v);
    ++ran;
    auto& t = tiers[v.tier];
    ++t.first;
    if (g_fail == fail_before) ++t.second;
    (void)passed_before;
  }
  dispose_and_probe("final", g_prev_pages, kOutDepth);
#ifdef BIL_LOCKSTEP
  cvm_release();
#endif

  std::printf("bilisa-parity: %zu cases run (%zu named + %zu corpus + directed), %llu clocks\n", ran, named, corp,
              static_cast<unsigned long long>(g_clocks));
  for (const auto& [tier, c] : tiers)
    std::printf("  %-14s %d/%d ok\n", tier.c_str(), c.second, c.first);
#ifdef BIL_LOCKSTEP
  std::printf("bilisa-dpi: %llu retires lockstepped vs bil_bilisa_step over %llu cases",
              static_cast<unsigned long long>(g_retires), static_cast<unsigned long long>(g_lock_cases));
  for (const auto& [t, c] : g_retires_by_tariff)
    std::printf(" | tariff %u: %llu", t, static_cast<unsigned long long>(c));
  std::printf("\n");
  std::printf("%s (%d checks, %d failed)\n", g_fail ? "BILISA LOCKSTEP FAILED" : "BILISA LOCKSTEP OK",
              g_checks, g_fail);
#else
  std::printf("%s (%d checks, %d failed)\n", g_fail ? "BILISA PARITY FAILED" : "BILISA PARITY OK",
              g_checks, g_fail);
#endif
  delete top;
  return g_fail ? 1 : 0;
}
