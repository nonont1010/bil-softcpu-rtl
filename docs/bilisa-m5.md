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
  through it. CSR map + LiteX/Wishbone attach sketch: `docs/bilisa-host-bridge.md`. No LiteX SoC,
  no Wishbone adapter RTL, no board.
- **Weight-stationary XL array:** RTL still uses the scalar int8 tile from M4 (`tariff_id=2`).
  A small systolic array is a later physical speedup and must not change BKART2 cycles
  (ADR-0002).

## Honesty checklist

- [x] `make -C sim bilisa-parity` green on the full vector set (including `v2t2_*`)
- [x] SoftISA `parity` / `synth` / `bridge` untouched in intent (separate tops/build dirs)
- [x] ECP5 nextpnr fit path (`bilisa-ecp5`) — unconstrained; no board claim
- [ ] Physical board bring-up — **not started**
- [~] LiteX host bus — **partial / sim only**: registered-request CSR bridge + Verilator parity
  (`bilisa-bridge-parity`); no LiteX SoC build, no Wishbone adapter, no board
- [ ] On-silicon / constrained pins — **no claim**
