# Pin constraints (Phase C)

Phase B / default synthesis uses **unconstrained** placement
(`--pcf-allow-unconstrained`) for flow validation only (`docs/synth-status.md`).

`make -C synth bridge` synthesizes `bil_softcpu_req_bridge` as top (registered
host bus) into `synth/build-bridge/`, still unconstrained unless you pass a PCF.

## Files

| File | Purpose |
|------|---------|
| `hx8k-breakout-stub.pcf` | Clock pin + placeholder `host_*` nets matching `bil_softcpu_req_bridge` |

Before a constrained build:

1. Freeze board pinout; uncomment and assign only free IOs in the stub (or replace it).
2. Run e.g. `nextpnr-ice40 --hx8k --package ct256 --pcf synth/pins/hx8k-breakout-stub.pcf ...`
   (expect failures until every top-level port is constrained).
3. Default `make -C synth` stays on `bil_softcpu_top` + unconstrained — do not treat either
   bitstream as board-ready.

See [`docs/board-bringup.md`](../../docs/board-bringup.md).
