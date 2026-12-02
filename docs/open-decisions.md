# Open decisions

Copied from bilkrnl `docs/roadmap/1d-fpga.md` — update both when chosen.

| Decision | Status |
|----------|--------|
| Bus (AXI-Lite / Wishbone / APB) | TBD (phase B: needs a registered request; see `synth-status.md`) |
| Host fabric (LiteX / bare / PCIe) | TBD |
| Board | TBD (flow validated on iCE40 HX8K / CT256 with unconstrained pins; ECP5 sized, not routed) |
| Early `HW_CAPS.max_pages` | Reduced: synth build `max_pages=2` (`HW_CAPS=0x2000_0002`); contract default stays 256; 16 is the architectural ceiling (see `synth-status.md`) |

## RTL-side notes (added with PARITY vectors)

| Decision | Status |
|----------|--------|
| Bus wait-state vs poll/IRQ contract | Sim bus stalls `req_ready` while busy; wrapper contract TBD with the bus choice |
| `OUT_DEPTH` (bounded out buffer) | 4096 B in sim; **2048 B** (4 BRAMs, sync-read banks) in the HX8K build |
| `VERSION` freeze | Still draft; see `docs/parity-status.md` |
