// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Shared host-side BilISA test model: SHA-256 reference, vector/corpus loaders and the
// hand-assembled directed cases. Included by bilisa_main.cpp (direct ports) and
// bilisa_bridge_main.cpp (CSR bridge). Pure C++ (no Verilator types).
#pragma once

#include <cstdint>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace bilvec {

using Bytes = std::vector<uint8_t>;

// ---- SHA-256 reference (host side) -----------------------------------------------
inline Bytes sha256(const Bytes& msg) {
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

inline std::string hex(const Bytes& b) {
  static const char* d = "0123456789abcdef";
  std::string s;
  for (uint8_t c : b) { s.push_back(d[c >> 4]); s.push_back(d[c & 15]); }
  return s;
}

inline Bytes unhex(const std::string& s) {
  Bytes b;
  for (size_t i = 0; i + 1 < s.size(); i += 2)
    b.push_back(static_cast<uint8_t>(std::stoul(s.substr(i, 2), nullptr, 16)));
  return b;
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

inline bool load_vec(const std::filesystem::path& p, Vec& v) {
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
inline void load_corpus(const std::filesystem::path& p, std::vector<Vec>& out) {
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

// Hand-assembled programs for paths the pinned corpus does not reach (page-boundary access,
// multi-page high-water, bil.weaken strengthen/equal). Expected values follow bil_bilisa.c.
inline std::vector<Vec> directed_cases() {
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
  // Phase 3 pipeline-hazard directed cases (forwarding, load-use stall, WAW, SMC [pc+4, pc+8)).
  d.push_back(mk("pipe_alu_fwd", 1,
                 words({0x00a00093, 0x00508113, 0x002081b3, 0x06300013, 0x00300233, 0x00100073}),
                 0, 0, 6, 0, 2));
  d.push_back(mk("pipe_load_use_alu", 1,
                 words({0x01400093, 0x0000a103, 0x00110193, 0x0401807b, 0x00100073, 0x00100073}),
                 0, 0, 5, 1, 2));
  d.push_back(mk("pipe_indep_loads_waw", 1,
                 words({0x02400513, 0x00052083, 0x00452103, 0x00108193, 0x00052203, 0x02000213,
                        0x00052003, 0x004002b3, 0x00100073, 0x11223344, 0x55667788}),
                 0, 0, 9, 1, 2));
  d.push_back(mk("pipe_smc_sw_next_pc", 1,
                 words({0x01800093, 0x0000a083, 0x01000113, 0x00112023, 0x06300193, 0x00100073,
                        0x00100073}),
                 0, 0, 5, 1, 2));
  d.push_back(mk("pipe_smc_sb_overlap", 1,
                 words({0x00700093, 0x01000113, 0x00000193, 0x00110123, 0x00100193, 0x0401807b,
                        0x00100073}),
                 0, 0, 7, 1, 2));
  d.push_back(mk("pipe_lw_then_ebreak", 1,
                 words({0x00c00513, 0x00052083, 0x00100073, 0xcafebabe}), 0, 0, 3, 1, 2));
  return d;
}


}  // namespace bilvec
