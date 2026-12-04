/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Copyright (C) 2026 bil-softcpu-rtl contributors
 *
 * Bare-metal rv32i guest for the VexRiscv sim SoC (soc/litex_bil_vex.py): drive both devices
 * through a full chamber cycle over Wishbone and check every result against the committed goldens
 * (vectors.h, generated from tb/vectors + tb/bilisa_vectors by tools/gen_vex_fw_vectors.py).
 *
 *   SoftISA (0x8000_0000), each of N_SOFT vectors, RUN then STEP:
 *     BEGIN_LOAD -> IMG_LEN -> IMG_FIFO -> COMMIT -> RUN | STEP* -> results -> OUT drain ->
 *     digests -> guest SHA-256(out) and artifact_digest recompute -> RESET_ZEROIZE + zero checks
 *   BilISA (0x8001_0000), each of N_BIL vectors:
 *     ZERO -> cfg -> BEGIN -> LD_DATA -> COMMIT -> RUN -> results -> digests (code/out/BKART2
 *     artifact on device) -> guest SHA-256(code), SHA-256(out), BKART2 recompute
 *
 * Every record is also streamed raw to the mailbox LOG port (+0x10) so the C++ harness can check
 * the values against the .vec files itself (tb/litex_vex_chamber_main.cpp), independent of the
 * guest's verdict. Record layout (32-bit words, in order):
 *   hdr = 0xC0DE0000 | dev<<12 | step<<8 | idx    (dev 1 = SoftISA, 2 = BilISA)
 *   exit, fault, cycles_lo, cycles_hi, out_len, ceil(out_len/4) out words (LE-packed bytes),
 *   code_d[8], out_d[8], art_d[8] (raw device words; SoftISA art_d = guest-computed, packed in the
 *   SoftISA digest word order), extra (SoftISA MEM_HW word | BilISA TARIFF_O), fail_mask
 * then a trailer 0xC0DEFFFF, total_fail_records.
 *
 * MODE (mailbox +0xC) = 1 is the negative control: the guest's expected out digest of SoftISA
 * vector 0 and BilISA vector 0 is corrupted; exactly three records (SoftISA 0 RUN + STEP, BilISA
 * 0) must fail, with only the out-digest bit set, while the raw values stay correct.
 * RESULT = 0xBE12C0DE on full pass, else 0xBE12F000 | failed_records.
 * Sim only (docs/litex-sim.md). No BIOS, no libc, no data/bss, no interrupts.
 */
#include "vectors.h"

#define SOFT 0x80000000u
#define BIL  0x80010000u
#define MBOX 0x90000000u

#define RESULT_PASS 0xBE12C0DEu
#define RESULT_FAIL 0xBE12F000u

/* SoftISA DEVICE.md */
enum { S_STATUS = 0x0C, S_CMD = 0x10, S_LOADERR = 0x14, S_IMGLEN = 0x18, S_IMGFIFO = 0x1C,
       S_EXIT = 0x20, S_FAULT = 0x24, S_CYCLO = 0x28, S_CYCHI = 0x2C, S_MEMHW = 0x30,
       S_OUTLEN = 0x34, S_OUTIDX = 0x38, S_OUTDATA = 0x3C, S_CODED = 0x40, S_OUTD = 0x60,
       S_ZERO = 0x80 };
enum { SST_IDLE = 0, SST_LOADING, SST_LOADED, SST_RUNNING, SST_DONE, SST_FAULTED, SST_DISPOSED };
enum { SCMD_BEGIN = 1, SCMD_COMMIT = 2, SCMD_STEP = 3, SCMD_RUN = 4, SCMD_ZERO = 5 };

/* BilISA docs/bilisa-host-bridge.md */
enum { B_STATUS = 0x0C, B_CTRL = 0x08, B_ERR = 0x10, B_TARIFF = 0x14, B_CAPS = 0x18,
       B_ENTRY = 0x1C, B_MAXCYC_LO = 0x20, B_MAXCYC_HI = 0x24, B_MAX_OUT = 0x28,
       B_MAX_PAGES = 0x2C, B_LD_DATA = 0x30, B_EXIT = 0x40, B_FAULT = 0x44, B_CYC_LO = 0x4C,
       B_CYC_HI = 0x50, B_TARIFF_O = 0x5C, B_OUT_LEN = 0x60, B_PC = 0x64, B_CODED = 0x80,
       B_OUTD = 0xA0, B_ARTD = 0xC0, B_DBG_OUT_ADDR = 0x110, B_DBG_OUT_DATA = 0x114 };
enum { BST_IDLE = 0, BST_LOAD = 2, BST_LOADED = 4, BST_DONE = 7, BST_ERR = 8 };
enum { BCTRL_BEGIN = 1, BCTRL_COMMIT = 2, BCTRL_RUN = 4, BCTRL_ZERO = 8 };

#define OUT_MAX 256u
#define POLL_MAX 1000000u

static inline unsigned rd(unsigned a) { return *(volatile unsigned *)a; }
static inline void wr(unsigned a, unsigned v) { *(volatile unsigned *)a = v; }
static inline void logw(unsigned v) { wr(MBOX + 0x10, v); }

/* gcc may emit these for struct/array copies even with -ffreestanding. */
void *memset(void *d, int c, unsigned n) { unsigned char *p = d; while (n--) *p++ = (unsigned char)c; return d; }
void *memcpy(void *d, const void *s, unsigned n) { unsigned char *p = d; const unsigned char *q = s; while (n--) *p++ = *q++; return d; }

/* ---- SHA-256 (FIPS 180-4), streaming, no multiplies ------------------------------------- */
typedef struct { unsigned h[8]; unsigned char buf[64]; unsigned blen, total; } sha_t;

static const unsigned K[64] = {
  0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
  0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
  0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
  0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
  0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
  0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
  0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
  0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};

static inline unsigned ror(unsigned x, int n) { return (x >> n) | (x << (32 - n)); }

static void sha_block(sha_t *s)
{
  unsigned w[64], a, b, c, d, e, f, g, h, i;
  for (i = 0; i < 16; ++i)
    w[i] = (unsigned)s->buf[4*i] << 24 | (unsigned)s->buf[4*i+1] << 16 |
           (unsigned)s->buf[4*i+2] << 8 | s->buf[4*i+3];
  for (i = 16; i < 64; ++i) {
    unsigned s0 = ror(w[i-15], 7) ^ ror(w[i-15], 18) ^ (w[i-15] >> 3);
    unsigned s1 = ror(w[i-2], 17) ^ ror(w[i-2], 19) ^ (w[i-2] >> 10);
    w[i] = w[i-16] + s0 + w[i-7] + s1;
  }
  a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3];
  e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
  for (i = 0; i < 64; ++i) {
    unsigned t1 = h + (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
    unsigned t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
    h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
  }
  s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d;
  s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

static void sha_init(sha_t *s)
{
  s->h[0] = 0x6a09e667; s->h[1] = 0xbb67ae85; s->h[2] = 0x3c6ef372; s->h[3] = 0xa54ff53a;
  s->h[4] = 0x510e527f; s->h[5] = 0x9b05688c; s->h[6] = 0x1f83d9ab; s->h[7] = 0x5be0cd19;
  s->blen = 0; s->total = 0;
}

static void sha_byte(sha_t *s, unsigned char x)
{
  s->buf[s->blen++] = x; s->total++;
  if (s->blen == 64) { sha_block(s); s->blen = 0; }
}

static void sha_bytes(sha_t *s, const unsigned char *p, unsigned n) { while (n--) sha_byte(s, *p++); }
static void sha_le(sha_t *s, unsigned v, int n) { for (int i = 0; i < n; ++i) sha_byte(s, (unsigned char)(v >> (8 * i))); }

/* Digest as 32 bytes. */
static void sha_final(sha_t *s, unsigned char out[32])
{
  unsigned bits = s->total << 3, hi = s->total >> 29;
  sha_byte(s, 0x80);
  while (s->blen != 56) sha_byte(s, 0);
  for (int i = 3; i >= 0; --i) sha_byte(s, (unsigned char)(hi >> (8 * i)));
  for (int i = 3; i >= 0; --i) sha_byte(s, (unsigned char)(bits >> (8 * i)));
  for (int i = 0; i < 8; ++i)
    for (int j = 0; j < 4; ++j) out[4*i+j] = (unsigned char)(s->h[i] >> (24 - 8 * j));
}

/* Device word i <-> digest bytes 4i..4i+3: SoftISA little-endian, BilISA big-endian. */
static unsigned pack(const unsigned char *b, int big)
{
  return big ? (unsigned)b[0] << 24 | (unsigned)b[1] << 16 | (unsigned)b[2] << 8 | b[3]
             : (unsigned)b[3] << 24 | (unsigned)b[2] << 16 | (unsigned)b[1] << 8 | b[0];
}
static void unpack(unsigned w, unsigned char *b, int big)
{
  for (int j = 0; j < 4; ++j) b[j] = (unsigned char)(big ? w >> (24 - 8 * j) : w >> (8 * j));
}

static void rd_dig(unsigned base, unsigned w[8]) { for (int i = 0; i < 8; ++i) w[i] = rd(base + 4 * i); }
static int eq8(const unsigned *a, const unsigned *b, unsigned flip)
{
  int ok = 1;
  for (int i = 0; i < 8; ++i) ok &= a[i] == (b[i] ^ (i == 0 ? flip : 0));
  return ok;
}
static int is_zero8(const unsigned *a) { unsigned x = 0; for (int i = 0; i < 8; ++i) x |= a[i]; return x == 0; }
static void bytes_to_words(const unsigned char *d, unsigned w[8], int big) { for (int i = 0; i < 8; ++i) w[i] = pack(d + 4 * i, big); }

static void log_record(unsigned hdr, unsigned exit, unsigned fault, unsigned clo, unsigned chi,
                       unsigned olen, const unsigned char *out, const unsigned *cd,
                       const unsigned *od, const unsigned *ad, unsigned extra, unsigned mask)
{
  logw(hdr); logw(exit); logw(fault); logw(clo); logw(chi); logw(olen);
  unsigned n = olen > OUT_MAX ? OUT_MAX : olen;
  for (unsigned i = 0; i < n; i += 4) {
    unsigned w = 0;
    for (unsigned j = 0; j < 4 && i + j < n; ++j) w |= (unsigned)out[i + j] << (8 * j);
    logw(w);
  }
  for (int i = 0; i < 8; ++i) logw(cd[i]);
  for (int i = 0; i < 8; ++i) logw(od[i]);
  for (int i = 0; i < 8; ++i) logw(ad[i]);
  logw(extra); logw(mask);
}

/* ---- SoftISA ------------------------------------------------------------------------------ */
static unsigned soft_status(void) { return rd(SOFT + S_STATUS); }

static unsigned soft_run(const soft_vec_t *v, unsigned idx, int step, unsigned flip)
{
  unsigned mask = 0;
  unsigned cd[8], od[8], ad[8];
  unsigned char out[OUT_MAX];

  wr(SOFT + S_CMD, SCMD_BEGIN);
  if (soft_status() != SST_LOADING) mask |= 1u << 0;
  wr(SOFT + S_IMGLEN, v->img_len);
  for (unsigned i = 0; i < v->img_len; ++i) wr(SOFT + S_IMGFIFO, v->img[i]);
  wr(SOFT + S_CMD, SCMD_COMMIT);
  if (rd(SOFT + S_LOADERR) != 0 || soft_status() != SST_LOADED) mask |= 1u << 0;
  rd_dig(SOFT + S_CODED, cd);
  if (!eq8(cd, v->code_d, 0)) mask |= 1u << 1;

  unsigned steps = 0;
  if (step) {
    for (;;) {
      wr(SOFT + S_CMD, SCMD_STEP);
      ++steps;
      unsigned st = soft_status();
      if (st == SST_DONE || st == SST_FAULTED) break;
      if (st != SST_RUNNING || steps > POLL_MAX) { mask |= 1u << 14; break; }
    }
    if (steps != v->cycles) mask |= 1u << 14;
  } else {
    wr(SOFT + S_CMD, SCMD_RUN);
  }

  unsigned want_st = v->exit_kind == 2 ? SST_FAULTED : SST_DONE;
  if (soft_status() != want_st) mask |= 1u << 2;
  unsigned exit = rd(SOFT + S_EXIT), fault = rd(SOFT + S_FAULT);
  unsigned clo = rd(SOFT + S_CYCLO), chi = rd(SOFT + S_CYCHI);
  unsigned mh = rd(SOFT + S_MEMHW), olen = rd(SOFT + S_OUTLEN);
  if (exit != v->exit_kind) mask |= 1u << 3;
  if (fault != v->fault) mask |= 1u << 4;
  if (clo != v->cycles || chi != 0) mask |= 1u << 5;
  if ((mh & 0xFFFF) != v->mem_hw || ((mh >> 16) & 0xFF) != v->caps) mask |= 1u << 6;
  if (olen != v->out_len || olen > OUT_MAX) mask |= 1u << 7;

  unsigned n = olen > OUT_MAX ? OUT_MAX : olen;
  wr(SOFT + S_OUTIDX, 0);
  for (unsigned i = 0; i < n; i += 4) {
    unsigned w = rd(SOFT + S_OUTDATA);
    for (unsigned j = 0; j < 4 && i + j < n; ++j) out[i + j] = (unsigned char)(w >> (8 * j));
  }
  if (rd(SOFT + S_OUTIDX) != n) mask |= 1u << 8;
  for (unsigned i = 0; i < n && i < v->out_len; ++i) if (out[i] != v->out[i]) mask |= 1u << 8;

  rd_dig(SOFT + S_CODED, cd);
  rd_dig(SOFT + S_OUTD, od);
  if (!eq8(cd, v->code_d, 0)) mask |= 1u << 9;
  if (!eq8(od, v->out_d, flip)) mask |= 1u << 10;

  /* Guest SHA-256: out_digest == sha256(out); artifact_digest per bilkrnl-core enclave. */
  sha_t s;
  unsigned char d[32], w[8];
  unsigned tmp[8];
  sha_init(&s); sha_bytes(&s, out, n); sha_final(&s, d);
  bytes_to_words(d, tmp, 0);
  if (!eq8(tmp, od, 0)) mask |= 1u << 11;

  sha_init(&s);
  sha_byte(&s, (unsigned char)exit);
  sha_le(&s, clo, 4); sha_le(&s, chi, 4);
  sha_le(&s, olen, 4);
  sha_bytes(&s, out, n);
  for (int i = 0; i < 8; ++i) { unpack(cd[i], w, 0); sha_bytes(&s, w, 4); }
  for (int i = 0; i < 8; ++i) { unpack(od[i], w, 0); sha_bytes(&s, w, 4); }
  sha_final(&s, d);
  bytes_to_words(d, ad, 0);
  if (!eq8(ad, v->art_d, 0)) mask |= 1u << 12;

  /* Dispose: everything readable must be zero. */
  wr(SOFT + S_CMD, SCMD_ZERO);
  unsigned z[8], zz[8];
  rd_dig(SOFT + S_CODED, z); rd_dig(SOFT + S_OUTD, zz);
  if (soft_status() != SST_DISPOSED || rd(SOFT + S_ZERO) != 1 || !is_zero8(z) || !is_zero8(zz) ||
      rd(SOFT + S_OUTLEN) || rd(SOFT + S_OUTDATA) || rd(SOFT + S_EXIT) || rd(SOFT + S_FAULT) ||
      rd(SOFT + S_CYCLO) || rd(SOFT + S_MEMHW))
    mask |= 1u << 13;

  log_record(0xC0DE0000u | 1u << 12 | (unsigned)step << 8 | idx, exit, fault, clo, chi, olen,
             out, cd, od, ad, mh, mask);
  return mask;
}

/* ---- BilISA ------------------------------------------------------------------------------- */
static unsigned bil_state(void) { return rd(BIL + B_STATUS) & 0xF; }
static int bil_wait(unsigned a, unsigned b)
{
  for (unsigned i = 0; i < POLL_MAX; ++i) { unsigned s = bil_state(); if (s == a || s == b) return (int)s; }
  return -1;
}

static unsigned bil_run(const bil_vec_t *v, unsigned idx, unsigned prev_pages, unsigned flip)
{
  unsigned mask = 0;
  unsigned cd[8], od[8], ad[8];
  unsigned char out[OUT_MAX];

  wr(BIL + B_CTRL, BCTRL_ZERO);
  if (bil_wait(BST_IDLE, BST_IDLE) != BST_IDLE ||
      (prev_pages && !((rd(BIL + B_STATUS) >> 6) & 1)) || rd(BIL + B_PC) != 0)
    mask |= 1u << 13;

  wr(BIL + B_TARIFF, v->tariff);
  wr(BIL + B_CAPS, v->caps);
  wr(BIL + B_MAXCYC_LO, v->max_cycles_lo);
  wr(BIL + B_MAXCYC_HI, v->max_cycles_hi);
  wr(BIL + B_MAX_OUT, v->max_out);
  wr(BIL + B_MAX_PAGES, v->pages);
  wr(BIL + B_ENTRY, v->entry);
  wr(BIL + B_CTRL, BCTRL_BEGIN);
  if (bil_wait(BST_LOAD, BST_ERR) != BST_LOAD) mask |= 1u << 0;
  for (unsigned i = 0; i < v->code_len; ++i) wr(BIL + B_LD_DATA, v->code[i]);
  wr(BIL + B_CTRL, BCTRL_COMMIT);
  if (bil_wait(BST_LOADED, BST_ERR) != BST_LOADED) mask |= 1u << 1;
  wr(BIL + B_CTRL, BCTRL_RUN);
  if (bil_wait(BST_DONE, BST_ERR) != BST_DONE) mask |= 1u << 2;

  unsigned exit = rd(BIL + B_EXIT);
  unsigned fault = exit == 2 ? rd(BIL + B_FAULT) : 0;
  unsigned clo = rd(BIL + B_CYC_LO), chi = rd(BIL + B_CYC_HI);
  unsigned tar = rd(BIL + B_TARIFF_O), olen = rd(BIL + B_OUT_LEN);
  if (exit != v->exit_tag) mask |= 1u << 3;
  if (fault != v->fault) mask |= 1u << 4;
  if (clo != v->cycles || chi != 0) mask |= 1u << 5;
  if (tar != v->tariff) mask |= 1u << 6;
  rd_dig(BIL + B_CODED, cd);
  rd_dig(BIL + B_OUTD, od);
  rd_dig(BIL + B_ARTD, ad);
  if (!eq8(cd, v->code_d, 0)) mask |= 1u << 7;
  if (!eq8(od, v->out_d, flip)) mask |= 1u << 8;
  if (!eq8(ad, v->art_d, 0)) mask |= 1u << 9;

  unsigned n = olen > OUT_MAX ? OUT_MAX : olen;
  if (olen > OUT_MAX) mask |= 1u << 10;
  wr(BIL + B_DBG_OUT_ADDR, 0);
  for (unsigned i = 0; i < n; ++i) out[i] = (unsigned char)rd(BIL + B_DBG_OUT_DATA);

  sha_t s;
  unsigned char dc[32], dout[32], d[32];
  unsigned tmp[8];
  sha_init(&s); sha_bytes(&s, out, n); sha_final(&s, dout);
  bytes_to_words(dout, tmp, 1);
  if (!eq8(tmp, od, 0)) mask |= 1u << 10;
  sha_init(&s); sha_bytes(&s, v->code, v->code_len); sha_final(&s, dc);
  bytes_to_words(dc, tmp, 1);
  if (!eq8(tmp, cd, 0)) mask |= 1u << 11;

  /* BKART2 (bilkrnl softcpu/qemu/bil_bilisa.c; tb/bilisa_bridge_main.cpp host recompute). */
  static const unsigned char hdr[13] = {'B','K','A','R','T','2',0,2,0,0,0,2,0};
  sha_init(&s);
  sha_bytes(&s, hdr, 13);
  sha_le(&s, v->tariff, 2); sha_le(&s, fault, 2); sha_byte(&s, (unsigned char)exit);
  sha_le(&s, clo, 4); sha_le(&s, chi, 4); sha_le(&s, n, 4);
  sha_bytes(&s, out, n);
  sha_bytes(&s, dc, 32); sha_bytes(&s, dout, 32);
  sha_final(&s, d);
  bytes_to_words(d, tmp, 1);
  if (!eq8(tmp, ad, 0)) mask |= 1u << 12;

  log_record(0xC0DE0000u | 2u << 12 | idx, exit, fault, clo, chi, olen, out, cd, od, ad, tar, mask);
  return mask;
}

int main(void)
{
  unsigned mode = rd(MBOX + 0xC);
  unsigned flip = mode == 1 ? 1u : 0u;
  unsigned failed = 0, prev_pages = 0;

  for (unsigned i = 0; i < N_SOFT; ++i)
    for (int step = 0; step < 2; ++step)
      failed += soft_run(&soft_vecs[i], i, step, i == 0 ? flip : 0) != 0;
  for (unsigned i = 0; i < N_BIL; ++i) {
    failed += bil_run(&bil_vecs[i], i, prev_pages, i == 0 ? flip : 0) != 0;
    prev_pages = bil_vecs[i].pages;
  }
  logw(0xC0DEFFFFu);
  logw(failed);

  unsigned res = failed ? (RESULT_FAIL | failed) : RESULT_PASS;
  wr(MBOX + 0x0, res);
  /* Same discipline as vex-magic-fw: a dependent load before the spin, or the posted store is
   * starved by ibus prefetch on LiteX's shared interconnect (docs/litex-sim.md). */
  while (rd(MBOX + 0x0) != res) { }
  for (;;) { }
}
