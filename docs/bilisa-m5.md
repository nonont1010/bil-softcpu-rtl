# BilISA M5 — FPGA path (sim/synth first; no on-silicon claim)

Out-of-tree BilISA (`bilisa/2`) open-tools synthesis. **No physical board, no constrained
bitstream, no hardware run.** SoftISA remains the product default (ADR-0003). Stock bilkrnl
`verify.sh` never requires this flow.

```bash
make -C sim bilisa-parity          # full vector suite (unchanged goldens)
make -C synth bilisa               # sv2v → Yosys synth_ice40 → nextpnr-ice40
                                   # defaults: MAX_PAGES=1 OUT_DEPTH=256, unconstrained pins
make -C synth bilisa-synth         # Yosys only (JSON + stat)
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
| Synth target | `make -C synth bilisa` (HX8K CT256, unconstrained; flow validation only) |

## Size / fit

Default synth parameters are intentionally small:

| Build | `MAX_PAGES` | `OUT_DEPTH` | `XL_M/N/K` | Why |
|-------|-------------|-------------|------------|-----|
| Sim / parity | 16 | 4096 | 16/16/64 | Full ISA + `v2t2_*` |
| Synth (`make -C synth bilisa`) | **1** | **256** | **2/2/8** | Yosys elaborates submodule defaults at parse |

Measured (Yosys `synth_ice40 -dff`, seed flow 2026-12-02):

| Resource | Count | Notes |
|----------|-------|-------|
| `SB_LUT4` | ~20448 | SHA + core + multiport bank muxing |
| Flops (`SB_DFF*`) | ~7000 | SHA window + tile + controller |
| `SB_RAM40_4K` | 32 | Banked guest RAM (multiport → duplicated BRAMs) |

**iCE40 HX8K nextpnr does not fit** (~27k LC vs 7680; `make -C synth bilisa-pnr` expected fail).
M5 exit bar is **Yosys `check -assert` green** via `make -C synth bilisa`, not HX8K P&R.
A larger FPGA (ECP5-class) or single-port BRAM refactor is future work.
**Do not claim on-board / on-silicon success.**

## LiteX host / XL array (timeboxed stubs)

- **LiteX / Wishbone host:** not wired. BilISA keeps the command/stream ports of
  `bil_bilisa_top` (begin/commit/run/zeroize + image byte stream). A LiteX wrapper would
  register those like SoftISA’s `bil_softcpu_req_bridge`; deferred.
- **Weight-stationary XL array:** RTL still uses the scalar int8 tile from M4 (`tariff_id=2`).
  A small systolic array is a later physical speedup and must not change BKART2 cycles
  (ADR-0002).

## Honesty checklist

- [x] `make -C sim bilisa-parity` green on the full vector set (including `v2t2_*`)
- [x] SoftISA `parity` / `synth` / `bridge` untouched in intent (separate tops/build dirs)
- [ ] Physical board bring-up — **not started**
- [ ] LiteX integration — stub/doc only
- [ ] On-silicon / constrained pins — **no claim**
