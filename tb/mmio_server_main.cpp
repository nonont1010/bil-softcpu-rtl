// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 bil-softcpu-rtl contributors
//
// Verilator TCP MMIO server: the sim-side endpoint of the QEMU <-> board bridge. A client (the
// bilkrnl `bil_mmio_link` C library, used by the QEMU `bil-softcpu` device `backend=` option)
// connects over TCP and issues 32-bit word reads/writes at device offsets 0x0000..0xFFFC; each
// one is run as a single classic-Wishbone transfer through the Wishbone-wrapped RTL
// (tb_wb_top / tb_bilisa_wb_top). The same wire protocol is what a real board speaks once a
// `litex_server` shim translates it; see docs in bilkrnl (docs/research ... §12) for the plan.
//
// Wire protocol (little-endian, strictly request/response, 8 bytes each way):
//   request : u8 op | u8 rsvd | u16 addr | u32 data       op: 1 READ, 2 WRITE, 3 RESET, 4 BYE
//   response: u8 status | u8 idle | u16 rsvd | u32 data   status: 0 OK, 1 BUS_ERR, 2 BAD_REQ
// addr is a byte offset (word aligned, < 0x10000). `idle` mirrors the core's idle output.
//
// Build flavour: SoftISA (default) or BilISA (-DBIL_SERVER_BILISA). Sim only; no board.
//   mmio_server [--port N] [--once] [--max-pages N]    (port 0 = ephemeral; prints "PORT <n>")

#if defined(BIL_SERVER_BILISA)
#include "Vtb_bilisa_wb_top.h"
using Dut = Vtb_bilisa_wb_top;
#define F_VALID host_valid
#define F_WRITE host_write
#define F_ADDR host_addr
#define F_WDATA host_wdata
#define F_RDATA host_rdata
#define F_READY host_ready
#define F_IDLE idle_o
#else
#include "Vtb_wb_top.h"
using Dut = Vtb_wb_top;
#define F_VALID req_valid
#define F_WRITE req_write
#define F_ADDR req_addr
#define F_WDATA req_wdata
#define F_RDATA req_rdata
#define F_READY req_ready
#define F_IDLE core_idle
#endif
#include "verilated.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {
Dut* top = nullptr;

void tick() {
  top->clk = 0;
  top->eval();
  top->clk = 1;
  top->eval();
}

void reset() {
  top->rst_n = 0;
  top->F_VALID = 0;
  top->F_WRITE = 0;
  top->F_ADDR = 0;
  top->F_WDATA = 0;
  for (int i = 0; i < 4; ++i) tick();
  top->rst_n = 1;
  tick();
}

// Same hand-off as the parity harnesses: hold the request until ready, sample read data in the
// accepting cycle (reads have side effects), then idle one cycle.
bool bus(uint16_t addr, bool write, uint32_t wdata, uint32_t* rdata) {
  top->F_VALID = 1;
  top->F_WRITE = write;
  top->F_ADDR = addr;
  top->F_WDATA = wdata;
  for (uint64_t guard = 0;; ++guard) {
    top->clk = 0;
    top->eval();
    if (top->F_READY) {
      *rdata = top->F_RDATA;
      top->clk = 1;
      top->eval();
      break;
    }
    top->clk = 1;
    top->eval();
    if (guard > 200'000'000ull) {
      top->F_VALID = 0;
      return false;
    }
  }
  top->F_VALID = 0;
  top->F_WRITE = 0;
  tick();
  return true;
}

bool read_full(int fd, void* p, size_t n) {
  auto* b = static_cast<uint8_t*>(p);
  while (n) {
    ssize_t r = ::recv(fd, b, n, 0);
    if (r <= 0) return false;
    b += r;
    n -= static_cast<size_t>(r);
  }
  return true;
}

bool write_full(int fd, const void* p, size_t n) {
  auto* b = static_cast<const uint8_t*>(p);
  while (n) {
    ssize_t r = ::send(fd, b, n, MSG_NOSIGNAL);
    if (r <= 0) return false;
    b += r;
    n -= static_cast<size_t>(r);
  }
  return true;
}

void put32(uint8_t* p, uint32_t v) { for (int i = 0; i < 4; ++i) p[i] = static_cast<uint8_t>(v >> (8 * i)); }
uint32_t get32(const uint8_t* p) { return p[0] | (p[1] << 8) | (p[2] << 16) | (uint32_t(p[3]) << 24); }

// Returns false when the client said BYE or hung up.
bool serve(int fd, uint64_t* nreq) {
  for (;;) {
    uint8_t rq[8], rs[8] = {0};
    if (!read_full(fd, rq, 8)) return false;
    ++*nreq;
    const uint8_t op = rq[0];
    const uint16_t addr = static_cast<uint16_t>(rq[2] | (rq[3] << 8));
    uint32_t data = get32(rq + 4), rdata = 0;
    uint8_t status = 0;
    if (op == 4) return false;
    if (op == 3) {
      reset();
    } else if ((op == 1 || op == 2) && (addr & 3) == 0) {
      if (!bus(addr, op == 2, data, &rdata)) status = 1;
    } else {
      status = 2;
    }
    rs[0] = status;
    rs[1] = top->F_IDLE ? 1 : 0;
    put32(rs + 4, op == 1 ? rdata : 0);
    if (!write_full(fd, rs, 8)) return false;
  }
}
}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  int port = 0;
  bool once = false;
  for (int i = 1; i < argc; ++i) {
    if (!std::strcmp(argv[i], "--port") && i + 1 < argc) port = std::atoi(argv[++i]);
    else if (!std::strcmp(argv[i], "--once")) once = true;
    else if (!std::strcmp(argv[i], "--max-pages") && i + 1 < argc) ++i;  // accepted for Makefile symmetry
  }
  top = new Dut;
  reset();

  int ls = ::socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  ::setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);  // loopback only: sim, no auth
  a.sin_port = htons(static_cast<uint16_t>(port));
  if (::bind(ls, reinterpret_cast<sockaddr*>(&a), sizeof a) || ::listen(ls, 1)) {
    std::perror("bind/listen");
    return 2;
  }
  socklen_t al = sizeof a;
  ::getsockname(ls, reinterpret_cast<sockaddr*>(&a), &al);
  std::printf("PORT %d\n", ntohs(a.sin_port));
  std::fflush(stdout);

  uint64_t nreq = 0;
  do {
    int fd = ::accept(ls, nullptr, nullptr);
    if (fd < 0) break;
    ::setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    reset();  // each connection starts from a clean device (a fresh QEMU boot)
    serve(fd, &nreq);
    ::close(fd);
  } while (!once);
  std::printf("MMIO SERVER DONE (%llu requests)\n", (unsigned long long)nreq);
  top->final();
  delete top;
  return 0;
}
