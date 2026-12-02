# Registered request bridge (Phase C sketch)

The synthesizable device (`bil_softcpu_top`) keeps **`req_ready` and `req_rdata` combinational**
in the current cycle's `req_addr`, `req_write`, `req_valid`, and (for `OUT_DATA`) `req_wdata`.
That is fine for Verilator TB cycles that hold inputs stable; it is **not** acceptable at FPGA
pins without registering the host request (`docs/synth-status.md`).

This note defines the bridge contract. Implementation sketch:
`rtl/sketch/bil_softcpu_req_bridge_sketch.sv` (excluded from `make -C synth` until integrated).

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

## Bridge FSM (minimal)

```text
IDLE:     wait for host request (fabric-specific)
LATCH:    register addr/write/wdata; assert dev_valid
WAIT_DEV: hold dev_valid until dev_ready
RESPOND:  present dev_rdata to host; deassert dev_valid next cycle
```

**`OUT_DATA` caveat:** the MMIO controller may use `req_wdata` in the same cycle as a read
(`OUT_READ_IDX` write path). The bridge must latch **wdata at LATCH** even for reads, matching
`tb/sim_main.cpp` behaviour.

## Timing budget

Post-route Fmax on HX8K **`clk` alone** was ~42 MHz at 12 MHz goal (`docs/synth-status.md`).
Pin-to-pin paths through combinational `req_rdata` were **unconstrained** (`<async>` in nextpnr).
After registration, re-run P&R with `--pcf` and constrain:

- `clk` period
- `req_ready` (or fabric `ack`) output delay
- Input setup on registered request inputs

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

1. `make -C sim parity` — device RTL unchanged.
2. When the bridge is integrated: add a **wrapper TB** or bind the sketch module in Verilator with
   back-to-back random stall on `dev_ready`.
3. `make -C sim parity-gate` on the synthesized netlist **after** the bridge is in the Yosys top.

No RTL change in the device core is required for the first bridge revision — only the wrapper
and synthesis top module name change.