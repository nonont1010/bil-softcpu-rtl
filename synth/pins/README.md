# Pin constraints (Phase C stubs)

Phase B synthesis uses **unconstrained** placement (`--pcf-allow-unconstrained`) for flow
validation only (`docs/synth-status.md`).

Phase C adds real PCF files here. They are **not** used by default `make -C synth`.

## Files

| File | Purpose |
|------|---------|
| `hx8k-breakout-stub.pcf` | Placeholder net names for 12 MHz clock + bus pads on HX8K breakout class boards |

Before a constrained build:

1. Choose bus wrapper top module and rename PCF ports to match Yosys/nextpnr hierarchy.
2. Assign only free IOs for your board (SPI flash pins, LED pins, and config pins are reserved).
3. Run `nextpnr-ice40 --hx8k --package ct256 --pcf synth/pins/<board>.pcf ...`.

See [`docs/board-bringup.md`](../docs/board-bringup.md).