# RTL

SystemVerilog SoftISA device targeting bilkrnl [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md); ported from `softcpu/qemu/bil_isa.c` + `bil-softcpu.c`.

| Module | Role |
|--------|------|
| `bil_softcpu_top.sv` | Wires MMIO controller + core + SHA; owns 1 MiB linear RAM (sync read) and the 4 KiB out buffer |
| `bil_softcpu_mmio.sv` | 64 KiB MMIO map, load/run/zeroize lifecycle FSM, header capture, digest/result windows; bus stalls (`req_ready=0`) while busy |
| `bil_softisa_core.sv` | SoftISA step FSM: charge cycle -> cap gate -> fetch -> `0xE0..=0xEF` trap -> opcodes `0x00..=0x0A` |
| `bil_sha256.sv` | Streaming byte-wise SHA-256 (1 round/clock) for `CODE_DIGEST` / `OUT_DIGEST` |

Constants (must match DEVICE.md 1C draft): `MAGIC` `0x314C4942`, `VERSION` `0x0001_0000`, `HW_CAPS` `0xFFFF_0100`.

See `../docs/parity-status.md` for what is verified and the deviations from the C model.
Not synthesized yet: RAM / out buffer are simulation-style arrays.

License: GPL-3.0-or-later (`SPDX-License-Identifier` on each source).
