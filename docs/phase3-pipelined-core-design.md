# Phase 3: Non-Speculative Pipelined Scalar Core Design (`bil_bilisa_core.sv`)

**Status:** RTL Implemented (`PIPE_SCALAR=1`, default `0`) + Formal Burch–Dill Refinement Proof Complete (Verilator/ECP5 runs pending on Linux tool host)  
**Formal Proof:** [`formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean`](../formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean) (Lean 4, 0 `sorry`)  
**Target RTL:** [`rtl/bil_bilisa_core.sv`](../rtl/bil_bilisa_core.sv)

## 1. Motivation

Today, `bil_bilisa_core.sv` retires one scalar RV32I instruction every **2–3 wall clocks** (`C_IF → C_EXEC` for ALU/branches, `C_IF → C_EXEC → C_LD` for loads) because instruction fetch and execution share a single non-overlapped FSM. While bulk matrix throughput lives in post-commit `XL_SYS` (`bil_bilisa_xl_bram.sv` + `bil_bilisa_xl_array.sv`), scalar control loops (descriptor setup, tile orchestration, bounds checks, untrusted parsing) suffer 2–3× unnecessary wall-clock latency.

Under **ADR-0002**, architectural `cycles` in `BKART2` is a pure tariff function of retired instructions, decoupled from wall clocks. Pipelining the scalar core cuts scalar CPI from ~2.2 toward **~1.05** while keeping `BKART2` digests bit-for-bit identical—**provided** we do not introduce speculative side-channel leakage or imprecise faults.

---

## 2. Microarchitecture: Zero-Speculation In-Order Pipeline

```text
  +-----------+       +-------------------+       +-------------------+
  |    IF     | ----> |    EX / COMMIT    | ----> |        WB         |
  | (BRAM rd) | ifEx  |  Decode + FwdMux  | exWb  | Regfile Writeback |
  |           | latch |  ADR-0002 Tariff  | latch |  (x0 hardwired 0) |
  |  fetchPc  |       |  Cap / OOB Check  |       |                   |
  |   (+1)    |       |  ALU / Branch /   |       |  Bypass -> EX     |
  +-----------+       |  Load / Store /   |       +-------------------+
       ^              |  Post-Commit XL   |
       |              +-------------------+
       +--- redirect (taken branch / fault squash; zero speculation!) ---+
```

### Design Invariants (Hard Crucible Rules)

1. **Zero Speculation (No BTB, No Speculative Memory/Cache Effects)**
   - Sequential prefetch (`fetchPc := ifEx.pc + 1`) only reads the read-only guest code BRAM (no data cache, no TLB, no BTB, no speculative loads or stores).
   - Branches (`BEQ/BNE/BLT/...`, `JAL`, `JALR`) resolve in `EX/COMMIT`. A **not-taken** branch flows at 1.0 CPI with zero bubbles; a **taken** branch squashes `ifEx.valid <= 0` and redirects `fetchPc <= target` (1-cycle refill bubble, zero architectural or microarchitectural side effects).
2. **EX/WB → EX Register Forwarding (`fwdRead`)**
   - Back-to-back ALU instructions (`ADDI` → `ADD`) execute at **1.0 CPI** by bypassing `exWb.val` when `exWb.valid && exWb.rd == rs && rs != 0`.
   - Synchronous 1-cycle BRAM loads (`LW`) arm a 1-cycle `loadStall` interlock only when the immediately following instruction reads `exWb.rd` (`usesReg`). Crucially, stall bubbles **do not increment architectural tariff `cycles`**.
3. **Exact ADR-0002 Charge Order at `EX/COMMIT`**
   - Every non-stalled valid `ifEx` checks in strict normative order:
     1. Budget (`cycles >= maxCycles` → `Budget`)
     2. Capability (`!caps.hasCompute` → `MissingCap`)
     3. Code bounds (`ifEx.pc >= codeLen` → `PcOob`)
     4. Decode & data bounds (`IllegalInsn`, `MemOob`, `OutOvf`, `EnvCall`, `Halt`)
   - Any fault or `EBREAK` immediately squashes `ifEx.valid <= 0` and drains `exWb` cleanly, guaranteeing precise architectural state.
4. **Post-Commit `XL_SYS` / `XL_GFX` Dispatch**
   - Descriptor reads, `MemOob`, capability checks, and tariff surcharges complete before commit.
   - Once committed, bulk `XL_SYS` tile pulses (`bil_bilisa_xl_bram` + `bil_bilisa_xl_array`) or `XL_GFX` SIMD ops run deterministically; scalar RAW hazards on tile/output buffers stall `EX/COMMIT` without altering `cycles`.
5. **Crucible `RESET_ZEROIZE` Covers All Pipeline Latches**
   - A subtle zero-trust pitfall in pipelined cores is **inter-run forwarding residue**: stale operands left in `ifEx` or `exWb` latches could leak across chambers if only architectural `regs` and guest SRAM are zeroed.
   - Therefore `RESET_ZEROIZE` synchronously clears `ifEx`, `exWb`, and `loadStall` alongside `regs`, SRAM, and XL tiles before asserting `ZERO_VERIFIED`.

---

## 3. Formal Verification (Burch–Dill Refinement in Lean 4)

[`formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean`](../formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean) models both the atomic architectural ISA (`specStep`) and the pipelined implementation (`stepImpl`) with `fwdRead`, `isHazardStall`, branch squash, fault squash, and ADR-0002 tariff accounting, and proves:

| Theorem | What It Guarantees |
| :--- | :--- |
| `fwdRead_eq_applyWb` | EX-stage forwarding mux is bit-identical to reading the post-WB architectural register file. |
| `pipe_inv_preserved` | Structural pipeline invariant (`PipeInv`: exact PC alignment, zero speculation after stop, clean sequential prefetch) holds inductively on every clock edge. |
| `burch_dill_commutes` | **Single-cycle Burch–Dill diagram:** `flush (stepImpl prog s) = specStepN prog (retireCount prog s) (flush s)` — every clock tick refines `0` (stall/bubble/halted) or `1` (retire) ISA steps with identical `pc`, `regs`, `mem`, `cycles`, `caps`, and `fault`. |
| `burch_dill_trace` | **Multi-cycle trace refinement:** Over arbitrary `n` clocks, `flush (stepImplN prog n s) = specStepN prog (totalRetires prog n s) (flush s)`. |
| `zeroize_clears_pipeline_latches` | `resetZeroize` zeroes all pipeline latches (`ifEx`, `exWb`, `loadStall`), forwarding paths, registers, memory, and tariff counter. |

---

## 4. Implementation & Verification Targets

1. **RTL (`rtl/bil_bilisa_core.sv`):** Pipelined datapath gated behind `parameter int PIPE_SCALAR = 0` (propagated through `bil_bilisa_top.sv` and `bil_bilisa_fpga_top.sv`), preserving `PIPE_SCALAR=0` as the existing multi-cycle baseline FSM.
2. **SMC & Zeroize Hardening:** `store_hits_if` forces a 1-cycle `C_IF` re-fetch whenever a scalar store overlaps `[pc+4, pc+8)`, and `!rst_n` / `init_i` zero all pipeline latches (`wb_*_q`, `hold_*_q`, `retire_pipe_q`).
3. **Lockstep Harness (`tb/bilisa_main.cpp`):** `lockstep_run()` evaluates `retire_o` before sampling `trc_wr_en_o`/`trc_out_we_o` so back-to-back 1.0-CPI stores/`bil.out` instructions do not mix trace strobes across adjacent retires.
4. **Verilator & ECP5 Targets (portable runner [`sim/run-rtl-verify.sh`](../sim/run-rtl-verify.sh)):**
   - `make -C sim bilisa-parity-pipe bilisa-dpi-pipe` (and `*-bram` variants) for per-retire lockstep against `bil_bilisa_step()` and CPI delta measurement.
   - `make -C synth bilisa-ecp5-pipe` (or `bilisa-ecp5-pipe-synth`) for ECP5 LUT/FF/Fmax delta.
   - `./sim/run-rtl-verify.sh` runs the full SoftISA parity/gate/HX8K + BilISA baseline/pipelined/BRAM parity + DPI lockstep + ECP5 Yosys + Lean 4 verification suite.
