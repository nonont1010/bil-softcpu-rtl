# Contract pin

| Field | Value |
|-------|-------|
| bilkrnl | https://github.com/nonont1010/bilkrnl (`78434c3`) |
| SoftISA VERSION | `0x0001_0000` (1C draft) |
| MAGIC | `0x314C4942` |
| Ratify on device? | **No** — host/chamber only |
| RTL claim | MMIO MAGIC/VERSION/HW_CAPS + STATUS idle smoke only — **not** PARITY digests |

Refresh tip when claiming sim parity:

```bash
git -C ../bilkrnl rev-parse --short HEAD
```

When changing opcodes or MMIO offsets in bilkrnl, bump this pin and re-run RTL sim before claiming parity.
