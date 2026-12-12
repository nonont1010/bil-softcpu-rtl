# Chapter 9: Layered Verification — Verilator Lockstep, Gate-Level Netlists, and Lean 4

Hardware bugs are notoriously expensive: a single mis-indexed carry bit or off-by-one forwarding bypass can pass a smoke test and silently corrupt an attestation digest on an edge case. `bil-softcpu-rtl` protects against silent failures using **five interlocking verification tiers**, where no single tier is trusted alone.

---

## 9.1 The Five-Tier Verification Architecture

```mermaid
flowchart TB
    T1["Tier 1: Lean 4 Kernel Proofs (formal/lean)\n1,916 LOC · 6 modules · 0 sorry · 17 lake jobs\nUniversal proofs: ∀ M,N,K, ∀ 64B blocks, ∀ n cycles"]
    T2["Tier 2: Verilator RTL Parity (sim/Makefile)\nSoftISA parity-all (28 runs) + BilISA bilisa-parity (292 cases)\n+ bilisa-xl-sweep (18 ragged/max shapes + directed)"]
    T3["Tier 3: Per-Retire C-Oracle Lockstep (bilisa-dpi*)\nLinks unmodified bilkrnl bil_bilisa.c\n4,991 retires · 197,512 checks · pc/cycles/x0..x31/RAM/out"]
    T4["Tier 4: Gate-Level Netlist Parity (parity-gate)\nsv2v -> Yosys synth_ice40 -> ice40_netlist.v + cells_sim.v\nProves synthesis tools did not mis-translate RTL (28/28 PASS)"]
    T5["Tier 5: SoC & Protocol Wrappers (wb-all, litex-sim, litex-vex-chamber)\nWishbone adapter + VexRiscv bare-metal firmware + TCP MMIO shim"]

    T1 --> T2 --> T3 --> T4 --> T5
```

---

## 9.2 Tier 1: Zero-Dependency Lean 4 Formal Proofs

Every Lean 4 module under [`formal/lean/`](../../formal/lean) compiles with `lake build` (`17` jobs, `0 sorry`, `0` custom axioms) using only Lean 4.36.0's core library (`Std.Tactic.BVDecide`, `omega`, `grind`, induction):

| Proof File | Lines | Hardware Target | What It Proves |
| :--- | :---: | :--- | :--- |
| [`Sha256ZeroBlk.lean`](../../formal/lean/RtlOptProofs/Sha256ZeroBlk.lean) | 232 | [`bil_sha256.sv`](../../rtl/bil_sha256.sv) | Unified `win_q` ingest + circular rotation equals `blk_q` for all 64-byte blocks and arbitrary initial state `win0`. |
| [`OutBufBanking.lean`](../../formal/lean/RtlOptProofs/OutBufBanking.lean) | 163 | [`bil_softcpu_top.sv`](../../rtl/bil_softcpu_top.sv) | `bv_decide` (`OUT_DEPTH ∈ {256, 2048, 4096}`) + parametric bijection + write coherence for 4-bank output buffer. |
| [`XlArrayTiling.lean`](../../formal/lean/RtlOptProofs/XlArrayTiling.lean) | 226 | [`bil_bilisa_xl_array.sv`](../../rtl/bil_bilisa_xl_array.sv) | Parametric `(PE_R, PE_C)` `C_XL_PULSE` equivalence, `K ≤ 64 ⇒ |acc| ≤ 2^20`, ADR-0002 tariff invariance, `CapPoset`, `bilisa64` bounds. |
| [`XlBramTile.lean`](../../formal/lean/RtlOptProofs/XlBramTile.lean) | 301 | [`bil_bilisa_xl_bram.sv`](../../rtl/bil_bilisa_xl_bram.sv) | Zero bank aliasing (`aAddr_inj`, `bAddr_inj`, `accAddr_inj`), parallel block read, 2-phase `C_XL_PULSE` equivalence. |
| [`PipelinedCoreBurchDill.lean`](../../formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean) | 648 | [`bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv) | `fwdRead_eq_applyWb`, `pipe_inv_preserved`, single-cycle & `n`-cycle Burch–Dill refinement, `zeroize_clears_pipeline_latches`. |
| [`BusIrqRefinement.lean`](../../formal/lean/BusIrqRefinement.lean) | 346 | Open Poll/IRQ bus | Unbounded stuttering refinement to `DEVICE.md` + `k + 1`-step zeroize termination. |

---

## 9.3 Tier 2 & Tier 3: Verilator Parity & Per-Retire C-Oracle Lockstep

### SoftISA Verification (`tb/sim_main.cpp`)
`make -C sim parity-all` runs 14 `.vec` fixtures (7 chamber workloads + 7 unit/fault cases), each driven **twice** (`CMD_RUN` and single-step `CMD_STEP`, checking `step count == cycles`) through the MMIO bus—first on full parameters (`MAX_PAGES=256, OUT_DEPTH=4096`) and again on synthesis-sized parameters (`parity-small`: `MAX_PAGES=2, OUT_DEPTH=256`), plus protocol error checks (`LOAD_ERR`, out-buffer alignment/rotation, `RESET_ZEROIZE` readback).

### BilISA Parity & Per-Retire Lockstep (`tb/bilisa_main.cpp`, `tb/bilisa_vec.h`)
`make -C sim bilisa-parity` runs **292 test cases**:
- **24 `.vec` fixtures** (`20` `v2_*` under `tariff_id = 1`, `4` `v2t2_*` `XL_SYS` tensor jobs under `tariff_id = 2`),
- **256 randomized RV32I + `custom-3` corpus cases** (`corpus.txt`), and
- **12 directed cases** in [`tb/bilisa_vec.h`](../../tb/bilisa_vec.h) (6 page-boundary / `bil.weaken` checks + 6 Phase 3 pipeline-hazard cases: `pipe_alu_fwd`, `pipe_load_use_alu`, `pipe_indep_loads_waw`, `pipe_smc_sw_next_pc`, `pipe_smc_sb_overlap`, `pipe_lw_then_ebreak`).

When compiled with `-DBIL_LOCKSTEP` (`make -C sim bilisa-dpi` / `bilisa-dpi-pipe` / `bilisa-dpi-pipe-bram`), the testbench compiles `$(BILKRNL_ROOT)/softcpu/qemu/{bil_bilisa,bil_isa,sha256}.c` **unmodified** and steps `bil_bilisa_step()` on **every single `retire_o` pulse**!
- Across all **292 cases** (`4,991` retires: `4,689` under `tariff_id=1`, `302` under `tariff_id=2`), it runs **197,512 lockstep checks** comparing `pc`, `cycles`, `x0..x31`, `out_len`, `caps`, `mem_hw`, every guest-RAM byte write (`trc_wr_*`), every out-buffer byte write (`trc_out_*`), terminal `exit_kind`/`fault_kind`/`fault_payload`, and end-of-case `bil_bilisa_state_digest()`.
- All three configurations (`PIPE_SCALAR=0`, `PIPE_SCALAR=1`, and `PIPE_SCALAR=1 XL_BRAM=1`) pass **197,512 / 197,512** lockstep checks with **0 failures** and **0 new Verilator warnings** in `bil_bilisa_core.sv`.
- Additionally, `make -C sim bilisa-xl-sweep-bram` verifies **18 extra tile shapes** (odd `M/N`, ragged `4×4` edges, `16×16`, `K=33`) + 12 directed cases (`30/30`, `446` checks, `0` failed).

### Portable One-Command Runner (`sim/run-rtl-verify.sh`)
[`sim/run-rtl-verify.sh`](../../sim/run-rtl-verify.sh) bundles SoftISA `parity-all` + `parity-gate` + HX8K synth, BilISA baseline + pipelined + BRAM parity & DPI lockstep, ECP5 Yosys sizing, and `lake build` into a single CI-friendly script (with `--no-sim`, `--no-synth`, `--no-lean` flags).

---

## 9.4 Tier 4: Gate-Level Simulation (`parity-gate`) and Honesty Boundaries

Even if RTL passes Verilator, `sv2v` lowering or Yosys technology mapping could theoretically introduce a synthesis bug. `make -C sim parity-gate` closes that gap by synthesizing SoftISA down to iCE40 primitives (`synth/build/ice40_netlist.v`) and simulating the **gate-level netlist** paired with Yosys's `ice40/cells_sim.v` cell models in Verilator (`28/28` vector runs PASS).

### Explicit Honesty & Scope Boundaries
Every doc in `bil-softcpu-rtl` is disciplined about what is **not** claimed:
1. **`XL_GFX` (`custom-0`) is not implemented in RTL** (decodes as `F_ILLEGAL`).
2. **No physical board bring-up or constrained pin timing:** Synthesis runs use `--pcf-allow-unconstrained` (SoftISA) or pin-folded `bil_bilisa_fpga_top.sv` (`docs/synth-status.md`, `docs/bilisa-m5.md`); no physical FPGA bitstream has been run on hardware.
3. **`nextpnr-ecp5` timing for `PIPE_SCALAR=1`:** Yosys `synth_ecp5` + `check -assert` passed for `16×16×64` `XL_BRAM=1` (`PIPE_SCALAR=0` and `PIPE_SCALAR=1`), while full `nextpnr-ecp5` place-and-route timing awaits a host with `nextpnr-ecp5` on `PATH`.
4. **Formal models vs. silicon:** Lean 4 proves exact equivalence over mathematical state machines (`Sha256ZeroBlk`, `PipelinedCoreBurchDill`, etc.); physical clock-domain crossings, electrical glitches, and board I/O remain outside Lean's scope.

---

*← [Chapter 8](08-host-buses-wishbone-litex-and-qemu.md) | [Index](README.md) | [Chapter 10: From SystemVerilog to FPGA Silicon — Synthesis, Resource Budgets, and Roadmap →](10-fpga-synthesis-place-and-route-and-roadmap.md)*
