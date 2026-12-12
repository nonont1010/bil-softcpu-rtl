# Chapter 8: Host Buses, Wishbone, LiteX SoC, and the QEMU Bridge

An execution chamber cannot live in a vacuum—a host CPU or FPGA SoC interconnect has to load images, pulse `RUN`, read digests, and trigger `RESET_ZEROIZE`. This chapter explains how `bil-softcpu-rtl` layers **registered-request bridges**, a **Wishbone B4 classic slave adapter**, a **LiteX + VexRiscv SoC simulation**, a **TCP MMIO server**, and a **formal async Poll/IRQ bus contract** cleanly on top of the bare devices without ever changing architectural digests.

---

## 8.1 Registered-Request CSR Bridges (`bil_*_req_bridge.sv`)

Both `bil_softcpu_top.sv` and `bil_bilisa_top.sv` have combinational paths on their bare interfaces (`req_ready` / `req_rdata` in SoftISA; raw `begin_i` / `ld_valid_i` strobes in BilISA). Exposing combinational paths straight to FPGA I/O pins or an external bus hurts timing closure (`<async>` pin-to-pin paths in `nextpnr`).

The registered-request bridges—[`rtl/bil_softcpu_req_bridge.sv`](../../rtl/bil_softcpu_req_bridge.sv) (97 lines) and [`rtl/bil_bilisa_req_bridge.sv`](../../rtl/bil_bilisa_req_bridge.sv) (293 lines)—isolate the device behind a 3-state handshake (`S_IDLE -> S_WAIT -> S_RESP`):
1. **`S_IDLE`:** When `host_valid` rises, capture `host_write`, `host_addr`, and `host_wdata` into flip-flops (never exposing raw input pins to internal logic).
2. **`S_WAIT`:** Wait until the device accepts (or `bil_bilisa_top`'s `ld_ready_o` accepts a streamed `A_LD_DATA` byte at `0x0030`), latching `rdata_hold_q`.
3. **`S_RESP`:** Assert `host_ready = 1` and hold `host_rdata` steady until the host drops `host_valid`.

### BilISA CSR Map (`bil_bilisa_req_bridge.sv`)
Because `bil_bilisa_top.sv` uses direct port wires rather than an internal MMIO decoder, `bil_bilisa_req_bridge.sv` maps those ports onto a 32-bit word-aligned CSR aperture (`docs/bilisa-host-bridge.md`):
- `0x0000` `A_MAGIC` (`0x42494C32` `"BIL2"`), `0x0004` `A_VERSION` (`1`),
- `0x0008` `A_CTRL` (`[0]` begin, `[1]` commit, `[2]` run, `[3]` zeroize), `0x000C` `A_STATUS`, `0x0010` `A_ERR`,
- `0x0014..0x002C` config (`TARIFF`, `CAPS`, `ENTRY`, `MAXCYC_{LO,HI}`, `MAX_OUT`, `MAX_PAGES`),
- `0x0030` `A_LD_DATA` (streams image byte with `ld_ready` backpressure; sets sticky `ld_drop_q` if written outside `ST_LOAD`),
- `0x0040..0x0064` exit/fault/cycles/hw/caps/out_len/pc, `0x0080..0x00DF` 8-word `CODE`/`OUT`/`ART` digests,
- `0x0100..0x0114` debug register/memory/out-buffer inspection ports (auto-incrementing `MEM_ADDR` / `OUT_ADDR` on read),
- `irq_o`: level interrupt asserted on `ST_DONE` or `ST_ERR`.

---

## 8.2 Wishbone Classic Adapter (`bil_wb_slave.sv`)

To plug either bridge into a standard RISC-V SoC interconnect such as **LiteX**, [`rtl/bil_wb_slave.sv`](../../rtl/bil_wb_slave.sv) (69 lines; instantiated by [`bil_softcpu_wb.sv`](../../rtl/bil_softcpu_wb.sv) and [`bil_bilisa_wb.sv`](../../rtl/bil_bilisa_wb.sv)) converts **Wishbone B4 classic** cycles into `host_*` handshakes:
- Converts LiteX word address `wb_adr` to byte offset `{wb_adr, 2'b00}`.
- **Partial-lane write protection:** Only full-word writes (`wb_sel == 4'hF`) reach the bridge; any byte/halfword store (`sb`/`sh`) immediately terminates with `wb_err = 1` and zero side effect so a stray `sb` to `LD_DATA` cannot feed the wrong byte lane.
- **Single-cycle `done_q` guard:** `strobe = wb_cyc & wb_stb & ~done_q` prevents a master holding `stb` across back-to-back transfers from re-triggering the bridge before `host_valid` drops.

---

## 8.3 LiteX SoC, Bare-Metal VexRiscv Guest, and TCP MMIO Shims

The [`soc/`](../../soc) directory proves both devices work behind a real SoC interconnect in simulation (`docs/litex-sim.md`):

```mermaid
flowchart LR
    VEX["VexRiscv rv32i Minimal\n(vex-magic-fw / vex-chamber-fw)\n32 KiB ROM + 8 KiB SRAM"] -->|"Wishbone Master"| IC["LiteX Bus Interconnect\n& Address Decoder"]
    IC -->|"0x8000_0000"| SWB["bil_softcpu_wb\n(SoftISA)"]
    IC -->|"0x8001_0000"| BWB["bil_bilisa_wb\n(BilISA)"]
    IC -->|"0x9000_0000"| MBX["Sim Mailbox Slave\n(RESULT / LOG)"]
```

- **`soc/litex_bil_sim.py` (`make -C sim litex-sim`):** CPU-less LiteX SoC placing SoftISA at `0x8000_0000` and BilISA at `0x8001_0000` behind LiteX's real Wishbone interconnect and decoder.
- **`soc/litex_bil_vex.py` + `soc/vex-magic-fw` / `soc/vex-chamber-fw`:** Adds a real **VexRiscv (`minimal` rv32i)** CPU booting bare-metal C firmware (no libc/BIOS/Linux) that probes both `MAGIC` values (`make -C sim litex-vex-magic`) and drives **all 14 SoftISA vectors (`RUN`+`STEP`) and all 24 named BilISA vectors (`tariff_id` 1 and 2)** from `BEGIN` through `ZEROIZE` (`make -C sim litex-vex-chamber`), independently recomputing SHA-256 and `BKART2` digests!
- **TCP MMIO Server (`mmio-server` / `bilisa-mmio-server`) & `tools/litex_mmio_shim.py`:** Exposes `bil_softcpu_wb` / `bil_bilisa_wb` over loopback TCP so `bilkrnl`'s QEMU `bil-softcpu` backend—or LiteX `RemoteServer`/`RemoteClient` (`make -C sim litex-shim`)—can drive live Verilator RTL over a socket!

---

## 8.4 Formalizing the Open Bus Decision (`BusIrqRefinement.lean`)

As documented in [`docs/open-decisions.md`](../open-decisions.md), SoftISA's bare MMIO interface currently stalls `req_ready` during long operations (`RESET_ZEROIZE` takes ~25k clocks on 2-page HX8K; `RUN` is bounded only by `max_cycles`). On buses that forbid multi-millisecond wait states, the host needs a **non-blocking Poll/IRQ + `RESET_ZEROIZE` protocol**.

To validate that protocol before freezing `DEVICE.md` and `VERSION`, [`formal/lean/BusIrqRefinement.lean`](../../formal/lean/BusIrqRefinement.lean) (346 lines, `0 sorry`) models the asynchronous Poll/IRQ device (`AsyncDevice`) and proves:
1. **`init_inv` / `step_preserves_inv` / `reachable_inv`:** `RatifyAfterZeroize`, `ZeroVerifiedImpliesClean`, and `BusyMatchesActivePhase` hold across arbitrary reachable traces.
2. **`stuttering_refinement`:** Under abstraction `abs : AsyncDevice → SyncDevice`, every async poll, busy tick, or IRQ acknowledgment either stutters (`abs s' = abs s`) or refines an atomic `SyncStep` of the synchronous `DEVICE.md` contract.
3. **`zeroize_terminates`:** For **any** `zeroizeSteps = k` (whether 2 pages or 256 pages), strictly `k + 1` ticks reach `ZeroVerified` with `zeroVerified = true` and `memZero = true`.

---

*← [Chapter 7](07-xl-sys-systolic-array-and-bram-tiles.md) | [Index](README.md) | [Chapter 9: Layered Verification — Verilator Lockstep, Gate-Level Netlists, and Lean 4 →](09-verification-lockstep-and-formal-proofs.md)*
