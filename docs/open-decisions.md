# Open decisions

Copied from bilkrnl `docs/roadmap/1d-fpga.md` — update both when chosen.

| Decision | Status |
|----------|--------|
| Bus (AXI-Lite / Wishbone / APB) | TBD (plain registered `host_*` bridge exists; fabric glue not chosen) |
| Host fabric (LiteX / bare / PCIe) | TBD |
| Board | TBD (provisional HX8K breakout in `docs/board-bringup.md`; pin stub in `synth/pins/`; ECP5 sized, not routed) |
| Early `HW_CAPS.max_pages` | Reduced: synth build `max_pages=2` (`HW_CAPS=0x2000_0002`); contract default stays 256; 16 is the architectural ceiling (see `synth-status.md`) |

## RTL-side notes (added with PARITY vectors)

| Decision | Status |
|----------|--------|
| Bus wait-state vs poll/IRQ contract | Sim bus stalls `req_ready` while busy; `rtl/bil_softcpu_req_bridge.sv` registers the request (`make -C sim bridge-parity`). Candidate async Poll/IRQ + `RESET_ZEROIZE` contract formally verified in `bilkrnl/specs/bil/host_bus_zeroize.bil` (211 states, 3 LTL properties, `deadline ZeroizeBounded`) and `formal/lean/BusIrqRefinement.lean` (unbounded stuttering refinement + termination) — ready to freeze `DEVICE.md` + `VERSION` once bus fabric is selected. |
| `OUT_DEPTH` (bounded out buffer) | 4096 B in sim; **2048 B** (4 BRAMs, sync-read banks) in the HX8K build |
| `VERSION` freeze | Still draft; see `docs/parity-status.md` |
