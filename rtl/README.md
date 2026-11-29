# RTL

SystemVerilog SoftISA + MMIO stubs targeting bilkrnl [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md).

| Module | Role |
|--------|------|
| `bil_softcpu_mmio.sv` | 64 KiB MMIO map: MAGIC/VERSION/HW_CAPS/STATUS + CMD stub |
| `bil_softisa_core.sv` | Idle/halt core skeleton (no opcode decode yet) |

Constants (must match DEVICE.md 1C draft):

- `MAGIC` @ `0x0000` = `0x314C4942`
- `VERSION` @ `0x0004` = `0x0001_0000`
- `HW_CAPS` @ `0x0008` = `0xFFFF_0100` (256 pages, 64 KiB max code)
- `STATUS` idle = `0`

SHA-256 digest publisher and full SoftISA step FSM are **not** implemented; do not claim PARITY digests from this tree yet.

License: GPL-3.0-or-later (`SPDX-License-Identifier` on each source).
