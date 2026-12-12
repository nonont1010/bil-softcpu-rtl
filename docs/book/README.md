# Building a Verified Blast-Chamber CPU in RTL

**A Complete Technical Guide to `bil-softcpu-rtl`**

---

## Preface

Most CPU textbooks teach you how to build a tiny RISC processor that prints `"Hello, world"` in simulation and stops there. Most security papers describe enclave threat models at the software or hypervisor layer without showing the flip-flops, block RAMs, and finite state machines underneath.

`bil-softcpu-rtl` lives at the intersection of both worlds. It is a complete, open-source, hardware implementation of **Bounded Invariant Logic (BIL)** execution devices—**SoftISA** (`bil1`) and **BilISA** (`bilisa/2`)—engineered as **Crucible blast chambers**: deterministic, non-speculative sandboxes where untrusted code runs inside strict resource budgets, hashes its own code and output in hardware, and proves it has erased every byte of memory and pipeline residue before accepting the next tenant.

Across **16 SystemVerilog modules** (`4,293` lines of RTL) and **6 zero-dependency Lean 4 formal proof modules** (`1,916` lines of machine-checked mathematics), this repository bridges:
- Cycle-accurate C++ simulation (**Verilator**) and per-retire lockstep differential checking against a C reference oracle (`bil_bilisa.c`),
- Open-source FPGA synthesis and place-and-route (**sv2v → Yosys → nextpnr**) targeting Lattice iCE40 HX8K and ECP5,
- Gate-level netlist parity simulation (`parity-gate`),
- Wishbone and LiteX System-on-Chip integration with a bare-metal VexRiscv host guest, and
- Kernel-checked Lean 4 proofs (`0 sorry`, `0` custom axioms) certifying bit-exact hardware optimizations, systolic tiling, BRAM banking, Burch–Dill pipelining, and asynchronous bus refinement.

Whether you are a **software or security engineer** encountering hardware design for the first time, an **FPGA engineer** studying how formal proofs and deterministic accounting shape microarchitecture, or a **verification engineer** exploring how Verilator lockstep and Lean 4 fit together, this book walks you through the entire design from first principles down to the last wire.

---

## How to Read This Book

| Reader Background | Recommended Path |
| :--- | :--- |
| **New to hardware / RTL** | Start with **Chapter 1** (ground-up RTL primer) → **Chapter 2** → **Chapter 3** → read sequentially through **Chapter 10**. Keep the **Appendix** open as a reference. |
| **Software / Systems / Security Engineer** | Skim **Chapter 1** (focus on clocks, BRAM latency, and ADR-0002), then read **Chapters 2, 5, 6, 8, and 9** to see how blast-chamber isolation, zero-speculation pipelining, Wishbone/LiteX, and C-oracle lockstep work. |
| **FPGA / ASIC RTL Engineer** | Skim **Chapter 1**'s walk-through, then focus on **Chapters 3, 4, 5, 6, 7, and 10** for zero-`blk_q` SHA-256, 4-bank sync-read BRAM rotation, `PIPE_SCALAR=1`, `XL_SYS` weight-stationary systolic arrays, and HX8K/ECP5 synthesis trade-offs. |
| **Formal Methods / Verification Engineer** | Read **Chapters 2, 3, 6, 7, and 9**, following the links directly into `formal/lean/` (`Sha256ZeroBlk`, `OutBufBanking`, `XlArrayTiling`, `XlBramTile`, `PipelinedCoreBurchDill`, `BusIrqRefinement`). |

---

## Table of Contents

| Chapter | Title | What You Will Learn |
| :-: | :--- | :--- |
| **1** | **[What Is RTL? Registers, Clocks, and Digital Hardware Foundations](01-introduction-rtl-and-hardware-concepts.md)** | Why RTL stands for **Register-Transfer Level**, parallel hardware semantics, combinational vs. sequential logic, `=` vs. `<=`, Fmax, FSMs, BRAM banking, the EDA/Lean toolchain, ADR-0002, and line-by-line code walk-throughs of real modules. |
| **2** | **[System Architecture, Two ISAs, and the TCB Boundary](02-architecture-and-contracts.md)** | How `bil-softcpu-rtl` relates to `bilkrnl`, why ratification stays host-side, SoftISA vs. BilISA (`bilisa/2`), and the complete 16-module RTL hierarchy. |
| **3** | **[Streaming Hardware SHA-256 and the Zero-`blk_q` Optimization](03-streaming-sha256-and-zero-blkq.md)** | Inside `bil_sha256.sv`: FIPS 180-4 1-round/clock compression, ready/valid byte streaming, and how Lean 4 certified removing 512 flip-flops to drop iCE40 HX8K from 97% to 86% LC. |
| **4** | **[The SoftISA Device: Core FSM, MMIO Controller, and 4-Bank Output Buffer](04-softisa-device-and-banked-memory.md)** | `bil_softisa_core.sv`, the 64 KiB `DEVICE.md` register map in `bil_softcpu_mmio.sv`, and `bil_softcpu_top.sv`'s 4-bank synchronous-read output buffer (`OutBufBanking.lean`). |
| **5** | **[BilISA (`bilisa/2`): RV32I Core, Retire Accounting, and Dirty-Page Zeroize](05-bilisa-core-accounting-and-memory.md)** | Single-cycle retire accounting (`bil_bilisa_acct.sv`), 4-bank guest RAM (`bil_bilisa_mem.sv`), `BKART2` framing & dirty-page extent scrub (`bil_bilisa_top.sv`), and baseline `bil_bilisa_core.sv`. |
| **6** | **[Pipelining Without Speculation: The Phase 3 `PIPE_SCALAR=1` Core](06-phase3-non-speculative-pipeline.md)** | Achieving ~2.57× scalar speedup (`3.178 → 1.236` CPI) at +0.5% ECP5 area with zero BTB/caches, non-load forwarding, 1-cycle load-use interlock, SMC `store_hits_if`, and Burch–Dill refinement. |
| **7** | **[`XL_SYS` Matrix Engine: Weight-Stationary PE Array and Banked BRAM Tiles](07-xl-sys-systolic-array-and-bram-tiles.md)** | `custom-2` tensor instructions (`tariff_id = 2`), `bil_bilisa_xl_array.sv`, replacing 24,576 tile flops with `21 DP16KD` BRAMs (`bil_bilisa_xl_bram.sv`), and parametric `(PE_R, PE_C)` proofs. |
| **8** | **[Host Buses, Wishbone, LiteX SoC, and the QEMU Bridge](08-host-buses-wishbone-litex-and-qemu.md)** | Registered-request CSR bridges, `bil_wb_slave.sv` Wishbone B4 classic adaptation, LiteX SoC + VexRiscv firmware, TCP MMIO shims, and async Poll/IRQ refinement (`BusIrqRefinement.lean`). |
| **9** | **[Layered Verification: Verilator Lockstep, Gate-Level Netlists, and Lean 4](09-verification-lockstep-and-formal-proofs.md)** | How Lean 4, Verilator parity, 4,991-retire C-oracle DPI lockstep, `parity-gate`, and `sim/run-rtl-verify.sh` interlock—and the repository's explicit honesty boundaries. |
| **10** | **[From SystemVerilog to FPGA Silicon: Synthesis, Resource Budgets, and Roadmap](10-fpga-synthesis-place-and-route-and-roadmap.md)** | `sv2v` → `Yosys` → `nextpnr`, `chparam` sizing, measured HX8K & ECP5 resource tables, open bus/board decisions, and next milestones toward dual-chamber silicon. |
| **A** | **[Appendix: Hardware & RTL Glossary + Command Cheat Sheet](appendix-glossary-and-command-reference.md)** | Definitions of every RTL, FPGA, and verification term used in the book, plus a complete `make` and `lake` command reference. |

---

## Codebase Census at a Glance

| Layer | Directory | Count | Total Lines |
| :--- | :--- | :---: | :---: |
| **SystemVerilog RTL** | [`rtl/`](../../rtl) | 16 `.sv` modules | 4,293 |
| **Lean 4 Formal Proofs** | [`formal/lean/`](../../formal/lean) | 6 proof modules | 1,916 |
| **Verification Harnesses & Vectors** | [`tb/`](../../tb), [`sim/`](../../sim), [`tools/`](../../tools) | C++/SV TBs, 14 SoftISA + 24 BilISA `.vec` + 256 corpus + 12 directed | — |
| **LiteX SoC & VexRiscv Firmware** | [`soc/`](../../soc) | 3 Python SoC builders + 2 bare-metal RV32I firmwares | — |
| **Open-Tools Synthesis Flow** | [`synth/`](../../synth) | iCE40 HX8K & ECP5 Makefile + pin stub | — |

---

*Next: [Chapter 1 — What Is RTL? Registers, Clocks, and Digital Hardware Foundations →](01-introduction-rtl-and-hardware-concepts.md)*
