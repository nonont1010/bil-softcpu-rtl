# Open decisions

Copied from bilkrnl `docs/roadmap/1d-fpga.md` — update both when chosen.

| Decision | Status |
|----------|--------|
| Bus (AXI-Lite / Wishbone / APB) | TBD |
| Host fabric (LiteX / bare / PCIe) | TBD |
| Board | TBD |
| Early `HW_CAPS.max_pages` | Allow reduce if documented |

## RTL-side notes (added with PARITY vectors)

| Decision | Status |
|----------|--------|
| Bus wait-state vs poll/IRQ contract | Sim bus stalls `req_ready` while busy; wrapper contract TBD with the bus choice |
| `OUT_DEPTH` (bounded out buffer) | 4096 B in sim; revisit with BRAM budget |
| `VERSION` freeze | Still draft; see `docs/parity-status.md` |
