# RTL

SystemVerilog SoftISA device targeting bilkrnl [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md); ported from `softcpu/qemu/bil_isa.c` + `bil-softcpu.c`.

| Module | Role |
|--------|------|
| `bil_softcpu_top.sv` | Wires MMIO controller + core + SHA; owns the linear RAM (`MAX_PAGES`, default 256 = 1 MiB, sync read, BRAM-inferable) and the bounded out buffer (`OUT_DEPTH`, 4 byte banks, sync read) |
| `bil_softcpu_mmio.sv` | 64 KiB MMIO map, load/run/zeroize lifecycle FSM, header capture, digest/result windows; bus stalls (`req_ready=0`) while busy |
| `bil_softisa_core.sv` | SoftISA step FSM: charge cycle -> cap gate -> fetch -> `0xE0..=0xEF` trap -> opcodes `0x00..=0x0A` |
| `bil_sha256.sv` | Streaming byte-wise SHA-256 (1 round/clock) for `CODE_DIGEST` / `OUT_DIGEST` |

Constants (must match DEVICE.md 1C draft): `MAGIC` `0x314C4942`, `VERSION` `0x0001_0000`, `HW_CAPS` `0xFFFF_0100` at the default `MAX_PAGES=256` (derived from the parameter otherwise).

See `../docs/parity-status.md` for what is verified and the deviations from the C model.
Synthesis: `../synth` (sv2v -> Yosys -> nextpnr-ice40) with `MAX_PAGES`/`OUT_DEPTH` chosen by `chparam`; see `../docs/synth-status.md`.

License: GPL-3.0-or-later (`SPDX-License-Identifier` on each source).
