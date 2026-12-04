// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Harness for the VexRiscv chamber guest (soc/vex-chamber-fw on soc/litex_bil_vex.py). The guest
// drives both devices through BEGIN/RUN/digest/ZEROIZE and checks the goldens itself; this
// harness does NOT trust that verdict. It captures the raw values the guest streamed through the
// mailbox LOG port and checks them against the .vec files it parses itself (tools/gen_vex_fw_vectors.py
// output is not used here), including its own SHA-256 recomputes of out/code/artifact digests.
//
//   Vlitex_bil_vex_soc --vectors tb/vectors --bilisa-vectors tb/bilisa_vectors [--max-cycles N]
//   run 1: MODE=0 -> every record clean, RESULT 0xBE12C0DE
//   run 2: MODE=1 -> negative control: the guest's expected out digest of SoftISA vector 0 and
//          BilISA vector 0 is corrupted. Exactly 3 records (SoftISA 0 RUN+STEP, BilISA 0) must
//          report only the out-digest bit, RESULT 0xBE12F003; raw values must still match.
// Sim only; no board, no BIOS. Record layout: soc/vex-chamber-fw/main.c header comment.

#include "Vlitex_bil_vex_soc.h"
#include "verilated.h"

#include "bilisa_vec.h"

#include <algorithm>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

using namespace bilvec;

namespace {
constexpr uint32_t RESULT_PASS = 0xBE12C0DEu, RESULT_FAIL = 0xBE12F000u;
constexpr uint32_t SOFT_MASK_OUTD = 1u << 10, BIL_MASK_OUTD = 1u << 8;

struct SoftVec {
  std::string name;
  uint32_t exit_kind = 0, fault = 0, mem_hw = 0, caps = 0;
  uint64_t cycles = 0;
  Bytes out, code_d, out_d, art_d;
};

bool load_soft(const std::filesystem::path& p, SoftVec& v) {
  std::ifstream f(p);
  if (!f) return false;
  std::map<std::string, std::string> kv;
  std::string line;
  while (std::getline(f, line)) {
    if (line.empty() || line[0] == '#') continue;
    const auto eq = line.find('=');
    if (eq != std::string::npos) kv[line.substr(0, eq)] = line.substr(eq + 1);
  }
  for (const char* k : {"name", "exit_kind", "fault_detail", "cycles", "mem_high_water",
                        "caps_at_exit", "code_digest", "out_digest", "artifact_digest"})
    if (!kv.count(k)) return false;
  auto u = [&](const char* k) { return std::stoull(kv[k], nullptr, 0); };
  v.name = kv["name"];
  v.exit_kind = static_cast<uint32_t>(u("exit_kind"));
  v.fault = static_cast<uint32_t>(u("fault_detail"));
  v.cycles = u("cycles");
  v.mem_hw = static_cast<uint32_t>(u("mem_high_water"));
  v.caps = static_cast<uint32_t>(u("caps_at_exit"));
  v.out = unhex(kv["out"]);
  v.code_d = unhex(kv["code_digest"]);
  v.out_d = unhex(kv["out_digest"]);
  v.art_d = unhex(kv["artifact_digest"]);
  return true;
}

std::vector<std::filesystem::path> vec_files(const std::string& dir) {
  std::vector<std::filesystem::path> files;
  for (const auto& e : std::filesystem::directory_iterator(dir))
    if (e.path().extension() == ".vec") files.push_back(e.path());
  std::sort(files.begin(), files.end());  // same order as tools/gen_vex_fw_vectors.py
  return files;
}

// Raw device words -> digest bytes (SoftISA: LE within a word; BilISA: BE).
Bytes words_to_bytes(const uint32_t* w, bool big) {
  Bytes b;
  for (int i = 0; i < 8; ++i)
    for (int j = 0; j < 4; ++j) b.push_back(static_cast<uint8_t>(big ? w[i] >> (24 - 8 * j) : w[i] >> (8 * j)));
  return b;
}
void put_le(Bytes& b, uint64_t v, int n) { for (int i = 0; i < n; ++i) b.push_back(static_cast<uint8_t>(v >> (8 * i))); }

struct Checker {
  int fail = 0, checks = 0;
  std::string who;
  void operator()(bool ok, const char* fmt, ...) {
    ++checks;
    if (ok) return;
    ++fail;
    std::printf("FAIL: %s: ", who.c_str());
    va_list ap;
    va_start(ap, fmt);
    std::vprintf(fmt, ap);
    va_end(ap);
    std::printf("\n");
  }
};

// Sequential reader over the captured LOG stream.
struct Stream {
  const std::vector<uint32_t>& w;
  size_t i = 0;
  bool overrun = false;
  uint32_t next() { if (i < w.size()) return w[i++]; overrun = true; return 0xDEADBEEFu; }
  void next8(uint32_t* d) { for (int k = 0; k < 8; ++k) d[k] = next(); }
};

struct Rec {
  uint32_t hdr, exit, fault, clo, chi, olen, extra, mask;
  Bytes out;
  uint32_t cd[8], od[8], ad[8];
};

Rec read_rec(Stream& s) {
  Rec r;
  r.hdr = s.next(); r.exit = s.next(); r.fault = s.next(); r.clo = s.next(); r.chi = s.next();
  r.olen = s.next();
  const uint32_t n = std::min<uint32_t>(r.olen, 256);
  for (uint32_t i = 0; i < n; i += 4) {
    const uint32_t w = s.next();
    for (uint32_t j = 0; j < 4 && i + j < n; ++j) r.out.push_back(static_cast<uint8_t>(w >> (8 * j)));
  }
  s.next8(r.cd); s.next8(r.od); s.next8(r.ad);
  r.extra = s.next(); r.mask = s.next();
  return r;
}

int run(uint32_t mode, const std::vector<SoftVec>& sv, const std::vector<Vec>& bv, long max_cycles) {
  auto* top = new Vlitex_bil_vex_soc;
  top->mbox_mode = mode;
  top->sys_rst = 1;
  std::vector<uint32_t> log;
  auto tick = [&] {
    top->sys_clk = 0; top->eval(); top->sys_clk = 1; top->eval();
    if (top->mbox_log_valid) log.push_back(top->mbox_log_data);
  };
  for (int i = 0; i < 8; ++i) tick();
  top->sys_rst = 0;
  long cyc = 0;
  while (!top->mbox_done && cyc < max_cycles) { tick(); ++cyc; }
  for (int i = 0; i < 16; ++i) tick();

  Checker check;
  check.who = "mode=" + std::to_string(mode);
  check(top->mbox_done, "guest never reached DONE (timeout after %ld clocks)", cyc);

  Stream s{log};
  int guest_failed = 0;
  const bool neg = mode == 1;
  for (size_t i = 0; i < sv.size(); ++i) {
    for (uint32_t step = 0; step < 2; ++step) {
      const SoftVec& v = sv[i];
      const Rec r = read_rec(s);
      check.who = "mode=" + std::to_string(mode) + " soft/" + v.name + (step ? "/step" : "/run");
      check(r.hdr == (0xC0DE0000u | 1u << 12 | step << 8 | i), "record header 0x%08x", r.hdr);
      check(r.exit == v.exit_kind, "exit %u != %u", r.exit, v.exit_kind);
      check(r.fault == v.fault, "fault 0x%x != 0x%x", r.fault, v.fault);
      const uint64_t cycles = r.clo | (uint64_t(r.chi) << 32);
      check(cycles == v.cycles, "cycles %llu != %llu", (unsigned long long)cycles, (unsigned long long)v.cycles);
      check((r.extra & 0xFFFF) == v.mem_hw && ((r.extra >> 16) & 0xFF) == v.caps, "MEM_HW word 0x%x", r.extra);
      check(r.olen == v.out.size() && r.out == v.out, "out %s != %s", hex(r.out).c_str(), hex(v.out).c_str());
      const Bytes cd = words_to_bytes(r.cd, false), od = words_to_bytes(r.od, false),
                  ad = words_to_bytes(r.ad, false);
      check(cd == v.code_d, "code_digest %s", hex(cd).c_str());
      check(od == v.out_d, "out_digest %s", hex(od).c_str());
      check(sha256(r.out) == od, "out_digest != SHA-256(out read by guest)");
      check(ad == v.art_d, "guest artifact_digest %s != %s", hex(ad).c_str(), hex(v.art_d).c_str());
      Bytes art;
      art.push_back(static_cast<uint8_t>(r.exit));
      put_le(art, cycles, 8);
      put_le(art, r.olen, 4);
      art.insert(art.end(), r.out.begin(), r.out.end());
      art.insert(art.end(), cd.begin(), cd.end());
      art.insert(art.end(), od.begin(), od.end());
      check(sha256(art) == v.art_d, "harness artifact recompute from guest-read values != golden");
      const uint32_t want_mask = (neg && i == 0) ? SOFT_MASK_OUTD : 0;
      check(r.mask == want_mask, "guest fail mask 0x%x, want 0x%x", r.mask, want_mask);
      guest_failed += r.mask != 0;
    }
  }
  for (size_t i = 0; i < bv.size(); ++i) {
    const Vec& v = bv[i];
    const Rec r = read_rec(s);
    check.who = "mode=" + std::to_string(mode) + " bilisa/" + v.name;
    check(r.hdr == (0xC0DE0000u | 2u << 12 | i), "record header 0x%08x", r.hdr);
    check(r.exit == v.exit_tag, "exit_tag %u != %u", r.exit, v.exit_tag);
    check(r.fault == v.fault_code, "fault %u != %u", r.fault, v.fault_code);
    const uint64_t cycles = r.clo | (uint64_t(r.chi) << 32);
    check(cycles == v.cycles, "cycles %llu != %llu", (unsigned long long)cycles, (unsigned long long)v.cycles);
    check(r.extra == v.tariff, "tariff_o %u != %u", r.extra, v.tariff);
    check(r.olen == r.out.size(), "out_len %u > guest buffer", r.olen);
    const Bytes cd = words_to_bytes(r.cd, true), od = words_to_bytes(r.od, true),
                ad = words_to_bytes(r.ad, true);
    check(hex(cd) == v.code_digest && cd == sha256(v.code), "code_digest %s", hex(cd).c_str());
    check(hex(od) == v.out_digest && od == sha256(r.out), "out_digest %s", hex(od).c_str());
    check(hex(ad) == v.artifact_digest, "artifact_digest %s", hex(ad).c_str());
    Bytes art = {'B', 'K', 'A', 'R', 'T', '2', 0, 2, 0, 0, 0, 2, 0};
    put_le(art, v.tariff, 2);
    put_le(art, r.fault, 2);
    art.push_back(static_cast<uint8_t>(r.exit));
    put_le(art, cycles, 8);
    put_le(art, r.out.size(), 4);
    art.insert(art.end(), r.out.begin(), r.out.end());
    art.insert(art.end(), cd.begin(), cd.end());
    art.insert(art.end(), od.begin(), od.end());
    check(hex(sha256(art)) == v.artifact_digest, "harness BKART2 recompute from guest-read values != golden");
    const uint32_t want_mask = (neg && i == 0) ? BIL_MASK_OUTD : 0;
    check(r.mask == want_mask, "guest fail mask 0x%x, want 0x%x", r.mask, want_mask);
    guest_failed += r.mask != 0;
  }
  check.who = "mode=" + std::to_string(mode);
  check(s.next() == 0xC0DEFFFFu, "missing trailer");
  const uint32_t guest_count = s.next();
  check(guest_count == static_cast<uint32_t>(guest_failed), "guest failed count %u != %d", guest_count, guest_failed);
  check(!s.overrun && s.i == log.size(), "log length %zu words, parsed %zu", log.size(), s.i);
  const uint32_t want_result = neg ? (RESULT_FAIL | 3u) : RESULT_PASS;
  check(top->mbox_result == want_result, "RESULT 0x%08x != 0x%08x", (unsigned)top->mbox_result, want_result);

  std::printf("mode=%u: clocks=%ld log=%zu words records=%zu guest_failed=%d result=0x%08X checks=%d %s\n",
              mode, cyc, log.size(), 2 * sv.size() + bv.size(), guest_failed,
              (unsigned)top->mbox_result, check.checks, check.fail ? "FAIL" : "ok");
  top->final();
  delete top;
  return check.fail;
}
}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  long max_cycles = 400000000;
  std::string vdir, bdir;
  for (int i = 1; i < argc; ++i) {
    if (!std::strcmp(argv[i], "--max-cycles") && i + 1 < argc) max_cycles = std::atol(argv[++i]);
    else if (!std::strcmp(argv[i], "--vectors") && i + 1 < argc) vdir = argv[++i];
    else if (!std::strcmp(argv[i], "--bilisa-vectors") && i + 1 < argc) bdir = argv[++i];
  }
  if (vdir.empty() || bdir.empty()) {
    std::fprintf(stderr, "usage: %s --vectors DIR --bilisa-vectors DIR [--max-cycles N]\n", argv[0]);
    return 2;
  }
  std::vector<SoftVec> sv;
  for (const auto& p : vec_files(vdir)) {
    SoftVec v;
    if (!load_soft(p, v)) { std::printf("FAIL: cannot parse %s\n", p.c_str()); return 1; }
    sv.push_back(std::move(v));
  }
  std::vector<Vec> bv;
  for (const auto& p : vec_files(bdir)) {
    Vec v;
    if (!load_vec(p, v) || v.code_digest.empty() || v.out_digest.empty() || v.artifact_digest.empty()) {
      std::printf("FAIL: cannot parse %s\n", p.c_str());
      return 1;
    }
    bv.push_back(std::move(v));
  }
  if (sv.empty() || bv.empty()) { std::printf("FAIL: no vectors\n"); return 1; }

  int fail = run(0, sv, bv, max_cycles);
  fail += run(1, sv, bv, max_cycles);  // negative control: guest must report exactly 3 failures
  if (fail) { std::printf("LITEX VEXRISCV CHAMBER FAILED (%d)\n", fail); return 1; }
  std::printf("LITEX VEXRISCV CHAMBER OK (rv32i guest: SoftISA %zu vectors RUN+STEP + BilISA %zu "
              "vectors, BEGIN/RUN/digest/ZEROIZE vs goldens; harness re-checked raw values; "
              "negative control reports FAIL)\n", sv.size(), bv.size());
  return 0;
}
