# BilISA M5 — FPGA path (sim/synth first; no on-silicon claim)

Out-of-tree BilISA (`bilisa/2`) open-tools synthesis. **No physical board, no constrained
bitstream, no hardware run.** SoftISA remains the product default (ADR-0003). Stock bilkrnl
`verify.sh` never requires this flow.

```bash
make -C sim bilisa-parity          # full vector suite (unchanged goldens)
make -C sim bilisa-bridge-parity   # same goldens via the host CSR bridge (docs/bilisa-host-bridge.md)
make -C synth bilisa-bridge        # Yosys synth_ice40 of bridge+top (slow; flow check only)
make -C synth bilisa               # Yosys synth_ice40 only (HX8K does not P&R-fit)
make -C synth bilisa-ecp5          # synth_ecp5 + nextpnr-ecp5 (default LFE5U-45F)
make -C synth bilisa-ecp5-synth    # Yosys synth_ecp5 only
# Override part: ECP5_DEVICE=--25k|--45k|--85k ECP5_PACKAGE=CABGA381
```

SoftISA targets (`make -C synth`, `make -C synth bridge`) are unchanged and use separate build
dirs (`synth/build/`, `synth/build-bridge/`). BilISA writes `synth/build-bilisa/`.

## What landed

| Piece | Notes |
|-------|--------|
| Banked BRAM guest RAM | `rtl/bil_bilisa_mem.sv` — four byte banks, 1-cycle sync read (SoftISA-style) |
| Core sync-mem waits | `C_IF` (2-phase fetch), `C_LD`, COPY/XL `phase_q` — architectural BKART2 cycles unchanged |
| Base-and-bound | Still acct `max_pages` / `mem_bytes` (no MMU/TLB) |
| Dirty-page zeroize | Dispose clears dirty pages + out buffer, then readback verify → `zero_verified_o` |
| Synth target (ice40) | `make -C synth bilisa` — Yosys only; HX8K P&R does not fit |
| Synth + P&R (ECP5) | `make -C synth bilisa-ecp5` — pin-light `bil_bilisa_fpga_top`, default LFE5U-45F CABGA381, unconstrained |

## Cleanup coverage

BEGIN and ZERO initialize the stationary weights and shared SHA working state.
During output clearing, banked profiles also clear one row of every operand
and accumulator bank per clock. This phase runs for the greater of the output
depth and the deepest bank. Output writes stop at the output depth.
Run `make -C sim bilisa-bank-scrub` for the 2×2 configuration with 512 operand
rows and 256 output bytes. The testbench inspects the bank contents directly.
Device readback covers guest RAM and output only. It cannot certify the banks
or physical erasure.

## Size / fit

Default synth parameters are intentionally small:

| Build | `MAX_PAGES` | `OUT_DEPTH` | `XL_M/N/K` | Why |
|-------|-------------|-------------|------------|-----|
| Sim / parity | 16 | 4096 | 16/16/64 | Full ISA + `v2t2_*` |
| Synth (`bilisa` / `bilisa-ecp5`) | **1** | **256** | **2/2/8** | Yosys elaborates submodule defaults at parse |

Measured (Yosys `synth_ice40 -dff`, seed flow 2026-12-02):

| Resource | Count | Notes |
|----------|-------|-------|
| `SB_LUT4` | ~20448 | SHA + core + multiport bank muxing |
| Flops (`SB_DFF*`) | ~7000 | SHA window + tile + controller |
| `SB_RAM40_4K` | 32 | Banked guest RAM (multiport → duplicated BRAMs) |

**iCE40 HX8K nextpnr does not fit** (~27k LC vs 7680; `make -C synth bilisa-pnr` expected fail).
**ECP5 P&R** is the M5 fit path: `make -C synth bilisa-ecp5` (default `--45k`) on
`rtl/bil_bilisa_fpga_top.sv` (folds digests/debug into `observe_o` so the package is
not IO-bound). Bare `bil_bilisa_top` is IO-heavy and fails P&R on 45F.

Measured on om1 (oss-cad-suite, 2026-12-03), LFE5U-45F CABGA381 spd6, `--freq 12`:

| Resource (Yosys) | Count |
|------------------|-------|
| `LUT4` | ~13538 |
| `TRELLIS_FF` | ~6298 |
| `DP16KD` | 13 |
| Fmax (nextpnr) | **14.29 MHz (PASS at 12.00 MHz)** |

Still unconstrained pins / no board bring-up — **do not claim on-silicon success.**

## LiteX host / XL array (timeboxed stubs)

- **LiteX / Wishbone host:** sim-only. `rtl/bil_bilisa_req_bridge.sv` wraps the command/stream
  ports of `bil_bilisa_top` (begin/commit/run/zeroize + image byte stream) as a SoftISA-style
  registered-request CSR bus; `make -C sim bilisa-bridge-parity` replays the full vector set
  through it. CSR map: `docs/bilisa-host-bridge.md`. Wishbone slave adapter + CPU-less LiteX
  sim SoC (Verilator): `docs/litex-sim.md` (`make -C sim bilisa-wb-parity BRIDGE_SUBSET=chamber7`,
  `make -C sim litex-sim`). A bare-metal VexRiscv rv32i guest probes both MAGICs
  (`make -C sim litex-vex-magic`) and drives the full chamber cycle on both devices against the
  goldens (`make -C sim litex-vex-chamber`: SoftISA 14 vectors RUN+STEP, BilISA 24 named
  vectors incl. `tariff_id=2`); sim only, no BIOS/Linux/driver, no board.
- **Weight-stationary XL array:** sim-landed (see below); synth default stays scalar.

## XL weight-stationary PE array (`XL_ARRAY`)

`rtl/bil_bilisa_xl_array.sv` — int8 × int8 → i32, **4×4** PE grid (`XL_PE_R`/`XL_PE_C`,
default 4×4 = 16 = `XL_PE_LANES`). One call advances a block of the tile by one k-slice:
`psum_o[r][c] = psum_i[r][c] + a[r]·w[c]`. Weights are latched per column block and stay
resident while activation row blocks sweep past (weight-stationary); partial sums live in the
core's architectural `t_acc_q`, so no PE state is visible to the guest.

| `XL_ARRAY` | Behaviour | Where |
|------------|-----------|-------|
| `0` (default) | Legacy scalar tile: all `M·N` MACs of a pulse in one clock | synth (`bilisa`, `bilisa-ecp5`) |
| `1` | `sys.pulse_mac` runs `C_XL_PULSE`: per column block 1 clk weight load + 1 clk per row block | `make -C sim` (default `XL_ARRAY ?= 1`) |

Contract (ADR-0002): physical parallelism does **not** change the tariff.

- BKART2 `cycles` are still charged in `C_EX` as `1 + ceil(M·N / XL_PE_LANES)` per pulse
  (closed form, unchanged). `C_XL_PULSE` charges nothing; it is wall-clock microsequencing
  inside one architectural pulse, after budget/fault checks.
- Wall-clock is **not** claimed to shrink: array mode takes `NB·(1+MB)` clocks per pulse
  (`MB=ceil(M/4)`, `NB=ceil(N/4)`) vs 1 for the scalar tile, in exchange for 16 multipliers
  instead of `M_MAX·N_MAX` (256 at sim 16×16). Only the area/fit story changes.
- No new opcodes, encodings, CSRs, or digest/golden churn.

Proof:

```bash
make -C sim bilisa-parity          # XL_ARRAY=1: all v2_*/v2t2_*/corpus digests+cycles
make -C sim bilisa-parity-scalar   # XL_ARRAY=0: same vectors, legacy tile (clocks == pre-array)
make -C sim bilisa-xl-sweep        # 18 extra shapes (odd M/N, ragged 4×4 edges, 16×16, K=33)
make -C sim bilisa-xl-sweep-scalar
```

The pinned `v2t2_*` tiles are only 2×3×4 and 8×8×16, so `tools/gen_bilisa_xl_sweep.py` adds
`tb/bilisa_xl_sweep/*.vec`, with `out_digest` from a host i64 matmul and `cycles` from the
M3 closed form (independent of the RTL; BKART2/code digest are still recomputed by the
harness). The sweep fails if the array's block schedule is mis-indexed.

## Honesty checklist

- [x] `make -C sim bilisa-parity` green on the full vector set (including `v2t2_*`)
- [x] SoftISA `parity` / `synth` / `bridge` untouched in intent (separate tops/build dirs)
- [x] ECP5 nextpnr fit path (`bilisa-ecp5`) — unconstrained; no board claim
- [~] Weight-stationary XL array — **sim only** (`XL_ARRAY=1`, 4×4, parity + sweep green);
  synth default `XL_ARRAY=0`; not yet synthesized/measured, no wall-clock speedup claim
- [~] Banked BRAM `16×16×64` tile storage (`rtl/bil_bilisa_xl_bram.sv`, `XL_BRAM=1`) — wired into
  `bil_bilisa_core.sv` (default `XL_BRAM=0` unchanged), `bil_bilisa_top.sv`, `bil_bilisa_fpga_top.sv`,
  `sim/Makefile` (`bilisa-parity-bram`, `bilisa-xl-sweep-bram`), and `synth/Makefile`
  (`bilisa-ecp5-bram` / `bilisa-ecp5-bram-synth`: `16×16×64`, `PE=2×2`, 8 `DP16KD`, 0 tile storage
  flops); proved alias-free and bit-exact with `scalarPulse` in `formal/lean/RtlOptProofs/XlBramTile.lean`
  (9 theorems, 0 `sorry`) and cross-checked on 38/38 shapes; Verilator & ECP5 P&R run pending on Linux/HDL host.
- [ ] Physical board bring-up — **not started**
- [~] LiteX host bus — **partial / sim only**: registered-request CSR bridge + Verilator parity
  (`bilisa-bridge-parity`); Wishbone slave adapter (`bil_bilisa_wb`) + Verilator parity
  (`bilisa-wb-parity`, chamber7 subset checked); LiteX-generated CPU-less sim SoC runs the same
  vectors (`make -C sim litex-sim`, needs `pip install litex`)
  - [x] LiteX SoC with a CPU (VexRiscv `minimal`), bare-metal guest poking `MAGIC`/`BEGIN`/`RUN`/digests
    — **sim only** (`litex-vex-magic`, `litex-vex-chamber`; `docs/litex-sim.md`)
  - [ ] BIOS / Linux driver / DTS on that SoC — **not done**
  - [ ] CDC / `sys_clk` vs device Fmax, bus-timeout policy for long stalls (`docs/litex-sim.md`) — **open**
  - [ ] Synthesis / timing of the wrap, pins, board — **not done**
- [ ] On-silicon / constrained pins — **no claim**
