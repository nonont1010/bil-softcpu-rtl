# RTL

SystemVerilog SoftISA device targeting bilkrnl [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md); ported from `softcpu/qemu/bil_isa.c` + `bil-softcpu.c`.

| Module | Role |
|--------|------|
| `bil_softcpu_top.sv` | Wires MMIO controller + core + SHA; owns the linear RAM (`MAX_PAGES`, default 256 = 1 MiB, sync read, BRAM-inferable) and the bounded out buffer (`OUT_DEPTH`, 4 byte banks, sync read) |
| `bil_softcpu_req_bridge.sv` | Phase C registered-request wrapper around `bil_softcpu_top` (`host_*` fabric ports); `make -C sim bridge-parity`, optional `make -C synth bridge` |
| `bil_wb_slave.sv` / `bil_softcpu_wb.sv` | Wishbone classic slave adapter and the SoftISA wrapper LiteX instantiates; `make -C sim wb-adapter wb-parity`; `docs/litex-sim.md` |
| `bil_softcpu_mmio.sv` | 64 KiB MMIO map, load/run/zeroize lifecycle FSM, header capture, digest/result windows; bus stalls (`req_ready=0`) while busy |
| `bil_softisa_core.sv` | SoftISA step FSM: charge cycle -> cap gate -> fetch -> `0xE0..=0xEF` trap -> opcodes `0x00..=0x0A` |
| `bil_sha256.sv` | Streaming byte-wise SHA-256 (1 round/clock) for `CODE_DIGEST` / `OUT_DIGEST` |

Constants (must match DEVICE.md 1C draft): `MAGIC` `0x314C4942`, `VERSION` `0x0001_0000`, `HW_CAPS` `0xFFFF_0100` at the default `MAX_PAGES=256` (derived from the parameter otherwise).

See `../docs/parity-status.md` for what is verified and the deviations from the C model.
Synthesis: `../synth` (sv2v -> Yosys -> nextpnr-ice40) with `MAX_PAGES`/`OUT_DEPTH` chosen by `chparam`; see `../docs/synth-status.md`.

License: GPL-3.0-or-later (`SPDX-License-Identifier` on each source).

## BilISA (`bilisa/2`, 3A M4 + M5)

Separate device; shares only `bil_sha256.sv`. See `../docs/bilisa-status.md` and `../docs/bilisa-m5.md`.

| Module | Role |
|--------|------|
| `bil_bilisa_top.sv` | Lifecycle (begin / image / commit / run / dispose), out buffer, time-shared SHA; `zero_verified_o` after dispose |
| `bil_bilisa_mem.sv` | Banked BRAM guest RAM (4 byte banks, sync read) + dirty-page bits |
| `bil_bilisa_xl_array.sv` | XL_SYS weight-stationary 4×4 int8→i32 PE array (physical only; `XL_ARRAY=1`, tariff unchanged) |
| `bil_bilisa_core.sv` | In-order RV32I + custom-3 + XL_SYS tile; sync-mem `C_IF`/`C_LD` waits (architectural cycles unchanged) |
| `bil_bilisa_acct.sv` | Retire-time tariff accounting + base-and-bound page budget |

| `bil_bilisa_req_bridge.sv` | Registered-request CSR bridge around `bil_bilisa_top` (SoftISA-bridge timing); `make -C sim bilisa-bridge-parity`, `make -C synth bilisa-bridge`; `docs/bilisa-host-bridge.md` |

| `bil_bilisa_wb.sv` | Wishbone slave wrapper (`bil_wb_slave` + `bil_bilisa_req_bridge`); `make -C sim bilisa-wb-parity`; `docs/litex-sim.md` |

`make -C sim bilisa-parity` (sim-sized XL); `make -C synth bilisa` (Yosys-only; HX8K P&R does not fit).
