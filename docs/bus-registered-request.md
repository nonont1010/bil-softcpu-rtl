# Registered request bridge (Phase C)

The synthesizable device (`bil_softcpu_top`) keeps **`req_ready` and `req_rdata` combinational**
in the current cycle's `req_addr`, `req_write`, `req_valid`, and (for `OUT_DATA`) `req_wdata`.
That is fine for Verilator TB cycles that hold inputs stable; it is **not** acceptable at FPGA
pins without registering the host request (`docs/synth-status.md`).

**Implementation:** `rtl/bil_softcpu_req_bridge.sv` (promoted from the former sketch under
`rtl/sketch/`). Verilator: `make -C sim bridge-smoke` / `bridge-parity`. Optional synth top:
`make -C synth bridge` (writes `synth/build-bridge/`; still unconstrained PCF — not board-ready).

**BilISA:** the same protocol is implemented for `bil_bilisa_top` by
`rtl/bil_bilisa_req_bridge.sv` (`docs/bilisa-host-bridge.md`).

## Goals

1. Sample `req_*` on the cycle where the fabric asserts **accept** (wrapper-specific strobe).
2. Present **stable** registered `req_*` to `bil_softcpu_top` for one or more cycles until the
   device raises `req_ready`.
3. Hold `rsp_rdata` / `rsp_ready` to the fabric until the host can sample them (AXI `RVALID`,
   Wishbone `ack`, etc.).

## Internal interface (unchanged device)

Toward `bil_softcpu_top`:

```text
dev_valid   ← registered req_valid (held until accept)
dev_write   ← registered req_write
dev_addr    ← registered req_addr[15:0]
dev_wdata   ← registered req_wdata[31:0]
dev_rdata   → combinational from device (capture when dev_ready)
dev_ready   ← from device
```

Fabric-facing ports on the bridge are named `host_*` (same protocol as the device bus).

## Bridge FSM (minimal)

```text
IDLE:     wait for host request (fabric-specific)
LATCH:    register addr/write/wdata; assert dev_valid
WAIT_DEV: hold dev_valid until dev_ready
RESPOND:  present dev_rdata to host; deassert dev_valid next cycle
```

**`OUT_DATA` caveat:** the MMIO controller may use `req_wdata` in the same cycle as a read
(`OUT_READ_IDX` write path). The bridge latches **wdata at LATCH** even for reads, matching
`tb/sim_main.cpp` behaviour.

## Timing budget

Post-route Fmax on HX8K **`clk` alone** was ~42 MHz at 12 MHz goal (`docs/synth-status.md`).
Pin-to-pin paths through combinational `req_rdata` were **unconstrained** (`<async>` in nextpnr)
on the bare device top. After registration (`make -C synth bridge`), re-run P&R with a real
`--pcf` and constrain:

- `clk` period
- `host_ready` (or fabric `ack`) output delay
- Input setup on registered request inputs

Constrained pin timing is **not** claimed yet (stub PCF only).

## Fabric mapping (TBD)

| Fabric | Host request | Device busy | Response |
|--------|--------------|-------------|----------|
| Wishbone classic | `cyc & stb` | `stall` low | `ack` when `rsp_ready` |
| AXI4-Lite | `ARVALID`/`AWVALID` | `ready` low on slave | `RVALID`/`BVALID` |
| APB | `PSEL & PENABLE` | `PREADY` low | `PREADY` high with `PRDATA` |

Long `req_ready` low intervals (`RUN`, `RESET_ZEROIZE`) may require **poll-only** bring-up first
(STATUS polling from a soft CPU) before stalling a high-speed AXI master — see
`docs/open-decisions.md` (wait-state vs IRQ).

## Verification before silicon

1. `make -C sim parity` — device RTL path unchanged.
2. `make -C sim bridge-parity` — same vectors through `bil_softcpu_req_bridge`.
3. `make -C synth` — default device top; `make -C synth bridge` — registered top (flow check).
4. `make -C sim parity-gate` on the synthesized **device** netlist remains the gate-level bar;
   bridge gate-level is optional / not yet a CI claim.

No RTL change in the device core is required for this bridge revision — only the wrapper
and optional synthesis top module name change.

## Wishbone adapter (sim)

`rtl/bil_wb_slave.sv` maps Wishbone classic onto this bridge for both devices (`bil_softcpu_wb`,
`bil_bilisa_wb`): `make -C sim wb-parity` (SoftISA vectors) and `make -C sim wb-adapter`.
Details, partial-lane `wb_err` rule and the LiteX bus-timeout caveat: `docs/litex-sim.md`.
