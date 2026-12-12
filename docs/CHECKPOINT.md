---
status: COMPLETE — ready for next milestone
next: `git pull --ff-only origin main && ./sim/run-rtl-verify.sh`
depends: [bilkrnl]
---

# Session Checkpoint — bil-softcpu-rtl

**Status:** COMPLETE — PR #18 merged to `main` (`3a90506`); ready to pick up on another machine for ECP5 P&R timing closure and next Phase 3 milestones.

## Done (with evidence)

- **PR #18 merged to `main` (`3a90506`)**, combining two commits:
  - `3b2e13a` — Phase 3 non-speculative 3-stage `IF -> EX/COMMIT -> WB` pipelined scalar core (`PIPE_SCALAR=1`, default `0`) across `rtl/bil_bilisa_core.sv`, `rtl/bil_bilisa_top.sv`, and `rtl/bil_bilisa_fpga_top.sv`; trace sampling fix in `tb/bilisa_main.cpp`; 6 directed pipeline-hazard tests in `tb/bilisa_vec.h` (`pipe_alu_fwd`, `pipe_load_use_alu`, `pipe_indep_loads_waw`, `pipe_smc_sw_next_pc`, `pipe_smc_sb_overlap`, `pipe_lw_then_ebreak`); `sim/Makefile` (`bilisa-parity-pipe`, `bilisa-dpi-pipe`, `bilisa-parity-pipe-bram`, `bilisa-dpi-pipe-bram`) and `synth/Makefile` (`bilisa-ecp5-pipe`, `bilisa-ecp5-pipe-synth`, `check-tools-yosys`) targets; portable verification runner `sim/run-rtl-verify.sh`; and updated `docs/phase3-pipelined-core-design.md`.
  - `11b6184` — Full 10-chapter + appendix RTL technical book under `docs/book/` (12 markdown files, 1,171 lines) linked from `README.md`. Verified: 12 files, 127 relative links resolved, 8 valid Mermaid diagrams, 0 hardcoded local paths or hostnames.
- **Measured verification results (run on `3b2e13a`, Linux EDA host with Verilator 5.054, sv2v 0.0.13, Yosys 0.71+post, nextpnr-ice40):**
  - **SoftISA Verilator** (`make -C sim parity-all` full + small, `make -C sim parity-gate` post-`synth_ice40`): **28/28** vector runs (`RUN+STEP`) PASS.
  - **iCE40 HX8K P&R** (`make -C synth`): `ICESTORM_LC: 6610/7680 (86%)`, `5525 SB_LUT4`, `2590` flops, `20 SB_RAM40_4K`, `42.20 MHz` (`PASS` at `12.00 MHz`).
  - **BilISA Verilator parity & C-oracle DPI lockstep** (`292` cases = `24` `.vec` + `256` corpus + `12` directed; `4,991` retires: `tariff 1: 4689 | tariff 2: 302`):
    - `PIPE_SCALAR=0` (`bilisa-parity`, `bilisa-dpi`): `4,156` parity / `197,512` lockstep checks, `0` failed (`13,030,217` clocks).
    - `PIPE_SCALAR=1` (`bilisa-parity-pipe`, `bilisa-dpi-pipe`): `4,156` parity / `197,512` lockstep checks, `0` failed (`13,020,655` clocks), `0` new Verilator warnings in `bil_bilisa_core.sv`.
    - `PIPE_SCALAR=1 XL_BRAM=1` (`bilisa-parity-pipe-bram`, `bilisa-dpi-pipe-bram`): `4,156` parity / `197,512` lockstep checks, `0` failed (`13,021,067` clocks).
    - `bilisa-xl-sweep-bram` (default `PIPE_SCALAR=0`): `30/30` cases (`446` checks, `0` failed).
  - **Scalar-only CPI** (differential model over 291 cases / 4,759 scalar retires): dropped from `3.178` (`15,123` cycles) to `1.236` (`5,880` cycles, `2.57×` scalar speedup).
  - **BilISA ECP5 Yosys synthesis** (`16×16×64`, `XL_BRAM=1`, `2×2` PE, `check -assert` PASS):
    - `bilisa-ecp5-bram-synth` (`PIPE_SCALAR=0`): `24,397` cells (`13,612 LUT4`, `6,151 TRELLIS_FF`, `1,217 CCU2C`, `21 DP16KD`).
    - `bilisa-ecp5-pipe-synth` (`PIPE_SCALAR=1`): `24,390` cells (`13,686 LUT4` [+74], `6,181 TRELLIS_FF` [+30], `1,287 CCU2C`, `21 DP16KD`).
  - **Lean 4 formal proofs** (`formal/lean`): `lake build` PASS (`17` jobs, `0` errors).

## Failed / blocked

- `nextpnr-ecp5` was not on `PATH` on the Linux EDA host used during verification, so post-route ECP5 Fmax (`make -C synth bilisa-ecp5-pipe`) has **not** yet been measured (Yosys `synth_ecp5` + `check -assert` passed; P&R timing closure remains).
- No on-hardware / silicon board bring-up has been executed yet.

## Bugs fixed & pitfalls avoided

- `tb/bilisa_main.cpp` `lockstep_run()`: check `top->retire_o` **before** sampling `top->trc_wr_en_o` / `top->trc_out_we_o` so back-to-back 1.0-CPI stores/`bil.out` instructions do not mix trace strobes across adjacent retires.
- `rtl/bil_bilisa_core.sv`: non-load `EX/WB -> EX` bypass excludes BRAM `rd_data_i` from the EX ALU combinational path (loads always take the 1-cycle `load_hazard_stall` with 0 ADR-0002 tariff cost); 33-bit byte-interval overlap check (`store_hits_if`) catches self-modifying stores targeting `[pc+4, pc+8)` including partial-byte `SB`/`SH` overlaps; `!rst_n` and `init_i` zeroize `wb_*_q`, `hold_*_q`, and `retire_pipe_q`.
- `synth/Makefile`: separated `check-tools-yosys` (`sv2v` + `yosys`) from `check-tools-ecp5` (`+ nextpnr-ecp5` + `ecppack`) so Yosys-only ECP5 synthesis targets work when `nextpnr-ecp5` is absent.

## State that may have changed

- Other machines' clones of `bil-softcpu-rtl` are behind `origin/main` until `git pull --ff-only origin main` is run; branch `feature/pipe-scalar-rtl` was merged and deleted.
- `docs/synth-status.md` still records the pre-`blk_q` HX8K baseline (`7502/7680`, 97%) and does not yet include the measured HX8K `6610/7680` (86%, 42.20 MHz) or `PIPE_SCALAR=1` ECP5 Yosys cell counts (`+74 LUT4`, `+30 FF`).
- `bilisa-xl-sweep-bram` currently invokes `bilisa-xl-sweep` with default `PIPE_SCALAR=0`; running XL sweep with `PIPE_SCALAR=1` needs an explicit `PIPE_SCALAR=1` target or override.

## Next steps

1. **Pick up on another machine (Linux EDA host):**
   ```bash
   git pull --ff-only origin main
   ./sim/run-rtl-verify.sh
   ```
2. **ECP5 P&R timing closure** (on a host with `oss-cad-suite` / `nextpnr-ecp5` on `PATH`):
   ```bash
   make -C synth bilisa-ecp5-pipe
   ```
   Compare post-route Fmax against `make -C synth bilisa-ecp5-bram` (`PIPE_SCALAR=0`).
3. **Refresh `docs/synth-status.md`** with the measured HX8K (`6610/7680`, 86%, 42.20 MHz) and ECP5 (`PIPE_SCALAR=0` vs `PIPE_SCALAR=1`) numbers, and optionally add a `bilisa-xl-sweep-pipe-bram` target in `sim/Makefile`.
4. **Choose next major roadmap milestone:**
   - **Hardware/RTL track:** resolve board/bus choices in `docs/open-decisions.md` and begin `XL_GFX` RTL or board bring-up.
   - **Formal/Kernel track (in sibling `bilkrnl` repo — run `git pull` there first):** Phase 3.2 Unbounded Blast-Chamber Non-Interference & Constant-Window Zeroize Isolation proof in Lean 4, or Phase 3.3 structured JSON LIR (`bil dump-ir --format json`) for `bil1asm` + Lean 4 translation validation.

## Open questions

- See `docs/open-decisions.md`: host bus interface, target FPGA board for bring-up, `XL_GFX` register contract, and whether `PIPE_SCALAR` should remain default `0` until ECP5 P&R Fmax is confirmed.
