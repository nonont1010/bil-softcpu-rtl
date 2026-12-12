# Chapter 6: Pipelining Without Speculation — The Phase 3 `PIPE_SCALAR=1` Core

Conventional CPUs reach 1.0 CPI (cycles per instruction) by adding **branch predictors, Branch Target Buffers (BTBs), out-of-order execution, and speculative caches**—the very machinery behind Spectre, Meltdown, and MDS side channels. Inside a Crucible blast chamber, speculation is **strictly forbidden** ([`docs/phase3-pipelined-core-design.md`](../phase3-pipelined-core-design.md)).

Yet scalar control loops—descriptor setup, bounds checks, tile indexing—still suffered a 3–4 clock penalty under `PIPE_SCALAR=0`. This chapter explains how `PIPE_SCALAR=1` in [`rtl/bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv) implements a **zero-speculation 3-stage pipeline (`IF -> EX/COMMIT -> WB`)** that delivers a **2.57× scalar wall-clock speedup** at a synthesis cost of just **+74 `LUT4` (+0.5%) and +30 flip-flops** on ECP5, backed by a Lean 4 Burch–Dill refinement proof.

---

## 6.1 The Zero-Speculation 3-Stage Pipeline Architecture

```text
  +-----------+       +-------------------+       +-------------------+
  |    IF     | ----> |    EX / COMMIT    | ----> |        WB         |
  | (BRAM rd) |       |  Decode + FwdMux  |       | Regfile Writeback |
  |           |       |  ADR-0002 Tariff  |       |  (x0 hardwired 0) |
  | next_pc   |       |  Cap / OOB Check  |       |                   |
  | (uncond.) |       |  ALU / Branch /   |       |  Non-load Bypass  |
  +-----------+       |  Load / Store /   |       +-------------------+
       ^              |  Post-Commit XL   |
       |              +-------------------+
       +--- 1-cycle C_IF refill (taken branch / SMC / multi-cycle exit) ---+
```

The secret to overlapping fetch, execute, and writeback **without speculation** lies in four properties of `bil_bilisa_mem.sv` and `bil_bilisa_core.sv`:
1. **Unconditional Sequential Code Prefetch:** While `cst_q == C_EX`, `if_addr_o = next_pc` (`pc_q + 32'd4`). Reading guest code BRAM has **no data cache, no TLB, no BTB, and zero side effects**.
2. **Single Commit Boundary (`EX/COMMIT`):** Every architectural decision—ADR-0002 tariff billing, capability check, `pc_bad`, data `MemOob`, and branch resolution—resolves in `C_EX`. Younger prefetched bytes have **zero** architectural effect unless they actually reach `C_EX`.
3. **Not-Taken Branches Cost 0 Bubbles:** When a conditional branch (`OP_BRANCH`) is not taken (`nx_pc == next_pc`), the next instruction at `next_pc` was *already* prefetched during `C_EX` and executes on the very next clock! Only taken branches, `JAL`, `JALR`, or self-modifying stores branch to `C_IF` for a 1-cycle BRAM refill.
4. **Post-Commit `EX/WB` Register Staging (`wb_*_q`):** Instead of stalling until `x_q[rd]` updates, committed register writes stage into `wb_valid_q`, `wb_is_load_q`, `wb_rd_q`, `wb_val_q`, and `wb_funct3_q`, and drain into `x_q` at the next rising clock edge.

---

## 6.2 Forwarding vs. the Load-Use Interlock (Why BRAM Never Feeds the ALU)

When `I_k` writes register `rd` and `I_{k+1}` reads `rd` on the very next clock, `x_q[rd]` has not been updated yet—the new value is sitting in the `WB` latch (`wb_*_q`). There are two cases:

### Case 1: ALU / JAL / AUIPC / LUI (`!wb_is_load_q`) — **1.0 CPI Bypass**
`wb_val_q` is already sitting in a flip-flop! So the `a` and `b` operand muxes in `bil_bilisa_core.sv` (lines 279–284) simply bypass `wb_val_q`:
```systemverilog
assign a = (rs1 == 5'd0) ? 32'h0 :
           ((PIPE_SCALAR != 0) && wb_valid_q && !wb_is_load_q && (wb_rd_q == rs1)) ? wb_val_q :
           x_q[rs1];
```
Back-to-back dependent `ADDI -> ADD -> SUB` instructions execute at **1.0 CPI**!

### Case 2: Load Instructions (`wb_is_load_q == 1`) — **1-Cycle Load-Use Interlock**
When `LW` / `LH` / `LB` / `LHU` / `LBU` commits in `C_EX`, it presents `ld_addr` to `bil_bilisa_mem`, which outputs `rd_data_i` on the **next** clock cycle (`WB`).
- If `I_{k+1}` does **not** read `wb_rd_q` (even another independent `LW`!), it executes immediately at **1.0 CPI** while `wb_ld_val` drains into `x_q[wb_rd_q]`.
- If `I_{k+1}` **does** read `wb_rd_q` (detected by `ex_uses_rs1` / `ex_uses_rs2` across `JALR`, `LOAD`, `STORE`, `OP_IMM`, `OP`, `BRANCH`, `CUSTOM2`, and `CUSTOM3`), **we intentionally refuse to bypass `rd_data_i` into `EX` combinational paths** (keeping the BRAM-to-ALU path off the clock critical path!).
- Instead, `load_hazard_stall` asserts for 1 cycle:
  1. `always_comb` guards `C_EX` with `cst_q == C_EX && !load_hazard_stall`, suppressing `chg_cyc`, `wr_en_o`, `out_we_o`, and faults (**0 ADR-0002 tariff cost!**).
  2. `always_ff` snapshots the stalled instruction `insn` into `hold_insn_q` (`hold_valid_q <= 1'b1`) because `if_data_i` is simultaneously advancing to `pc_q + 8`.
  3. Meanwhile, the top of `always_ff` drains `wb_val_eff` (`wb_ld_val`) into `x_q[wb_rd_q]` and clears `wb_valid_q <= 0`.
  4. On the next clock, `insn` reads from `hold_insn_q`, `load_hazard_stall` is `0`, `x_q[wb_rd_q]` holds the loaded word, and `if_addr_o = next_pc` re-presents `pc_q + 4` to `bil_bilisa_mem` so the instruction after `I_{k+1}` is ready seamlessly!

---

## 6.3 Subtle Edge Cases: Self-Modifying Code, Debug Views, and Zeroize

Implementing a real RTL pipeline exposes subtle corner cases that abstract diagrams miss:

1. **Self-Modifying Code (`store_hits_if`):**
   Suppose instruction `SW` at `pc_q` writes a new opcode to address `pc_q + 4` (`next_pc`). Because `if_addr_o` was *already* reading the old word at `next_pc` during `C_EX`, `if_data_i` on the next clock would hold the **stale** pre-store instruction!
   `bil_bilisa_core.sv` (lines 690–694) computes exact 33-bit byte-interval overlap:
   ```systemverilog
   wire [32:0] st_end33 = {1'b0, st_addr} + {1'b0, m_len};
   wire [32:0] if_end33 = {1'b0, next_pc} + 33'd4;
   wire store_hits_if = (PIPE_SCALAR != 0) && (cst_q == C_EX) && !load_hazard_stall &&
                        ok_retire && st_en &&
                        ({1'b0, st_addr} < if_end33) && (st_end33 > {1'b0, next_pc});
   ```
   When `store_hits_if` fires (even for a 1-byte `SB` patching inside `[pc+4, pc+8)`), `cst_q` branches to `C_IF` for a 1-cycle re-fetch of the newly written bytes!
2. **Post-WB Observation (`dbg_reg_o`) & `retire_o` Trace Ordering (`bilisa_main.cpp`):**
   In `PIPE_SCALAR=1`, `retire_pipe_q` pulses `retire_o` for 1 clock right after `C_EX` (or at the exit of `C_COPY`/`C_XL_*`). On that exact clock, the just-retired instruction's result is still in `wb_*_q` (about to drain into `x_q`), so `dbg_reg_o` forwards `wb_val_eff` (`flush(s).regs`!).
   Simultaneously, the *next* 1.0-CPI instruction `I_{k+1}` is already in `C_EX` and may drive `trc_wr_en_o` / `trc_out_we_o`! Moving the `if (top->retire_o && !c_done)` check **before** sampling `trc_*` in [`tb/bilisa_main.cpp`](../../tb/bilisa_main.cpp#L240-L305) keeps `I_k`'s write trace cleanly separated from `I_{k+1}`'s.
3. **Inter-Run Forwarding Residue (`RESET_ZEROIZE`):**
   If a pipelined core clears only `x_q` and guest RAM on reset/dispose, stale operands left in `wb_val_q` or `hold_insn_q` could leak into the next tenant! Both `!rst_n` and `init_i` synchronously clear `wb_valid_q`, `wb_is_load_q`, `wb_rd_q`, `wb_val_q`, `wb_funct3_q`, `hold_valid_q`, `hold_insn_q`, and `retire_pipe_q`.

---

## 6.4 Burch–Dill Refinement in Lean 4 & Measured Speedup

[`formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean`](../../formal/lean/RtlOptProofs/PipelinedCoreBurchDill.lean) (648 lines, 0 `sorry`) proves the classic **Burch–Dill commutation diagram** relating the pipelined implementation (`stepImpl`) to the atomic ISA specification (`specStep`) via the flushing abstraction `flush(s) = { s.arch with regs := applyWb s.arch.regs s.exWb }`:
- `fwdRead_eq_applyWb`: EX bypass matches post-WB architectural register reads.
- `pipe_inv_preserved`: Structural in-order PC alignment and zero-speculation halt squash hold inductively on every clock edge.
- `burch_dill_commutes` & `burch_dill_trace`: Over any arbitrary `n` clock ticks, `flush (stepImplN prog n s) = specStepN prog (totalRetires prog n s) (flush s)`—proving bit-identical `pc`, `regs`, `mem`, `cycles` (ADR-0002), `caps`, and `fault`.
- `zeroize_clears_pipeline_latches`: `resetZeroize` zeroes all pipeline latches, forwarding paths, registers, memory, and tariff counter.

### Measured Results (`feature/pipe-scalar-rtl`)
- **Differential C-Oracle CPI (291 cases, 5,061 retires; scalar-only subset `4,759` retires):**
  - `PIPE_SCALAR=0`: `15,123` clocks / `4,759` retires = **`3.178` CPI**
  - `PIPE_SCALAR=1`: `5,880` clocks / `4,759` retires = **`1.236` CPI** (**`2.57×` speedup** with 0 architectural mismatches)
- **Verilator Lockstep (`make -C sim bilisa-parity-pipe bilisa-dpi-pipe`):** **292/292** cases (`4,156` parity checks), **4,991** retires lockstepped vs. `bil_bilisa_step()` (`197,512` checks, `0` failed), **0** new Verilator warnings.
- **ECP5 Yosys Area Overhead (`16×16×64`, `XL_BRAM=1`):** `13,612 -> 13,686` `LUT4` (**+74 LUT4 / +0.5%**), `6,151 -> 6,181` `TRELLIS_FF` (**+30 FFs**), `21 DP16KD` unchanged.

---

*← [Chapter 5](05-bilisa-core-accounting-and-memory.md) | [Index](README.md) | [Chapter 7: `XL_SYS` Matrix Engine — Weight-Stationary PE Array and Banked BRAM Tiles →](07-xl-sys-systolic-array-and-bram-tiles.md)*
