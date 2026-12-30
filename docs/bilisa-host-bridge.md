# BilISA host bridge (registered-request CSR face)

`rtl/bil_bilisa_req_bridge.sv` wraps `bil_bilisa_top` (`bilisa/2`) behind the same registered
word bus as SoftISA's `bil_softcpu_req_bridge` (`docs/bus-registered-request.md`), so a host
driver / LiteX wrapper can share one request/response pattern for both devices. It is the sim-only
answer to the "LiteX host: not wired" item in `docs/bilisa-m5.md`.

**Claim boundary (honest):** verified in Verilator only (`make -C sim bilisa-bridge-parity`).
A Wishbone slave adapter (`rtl/bil_wb_slave.sv`, `rtl/bil_bilisa_wb.sv`) and a CPU-less LiteX sim SoC
now sit in front of this bridge (`docs/litex-sim.md`, `make -C sim bilisa-wb-parity` / `litex-sim`);
**still no LiteX SoC with a CPU, no pins/PCF, no board.**
`bil_bilisa_top` is unchanged: BKART2 digests, tariff semantics and cycle counts are exactly the
direct-port ones. Stock bilkrnl `verify.sh` never requires this module.

## Bus protocol (identical to the SoftISA bridge)

| Signal | Dir | Meaning |
|--------|-----|---------|
| `host_valid` | in | Request present. Hold `host_*` stable until `host_ready` |
| `host_write` | in | 1 = write, 0 = read |
| `host_addr[15:0]` | in | Byte address, word aligned (`[1:0]` ignored) |
| `host_wdata[31:0]` | in | Write data |
| `host_rdata[31:0]` | out | Read data, valid while `host_ready` (reads of a RO word; 0 on writes) |
| `host_ready` | out | Response valid. Held until the host drops `host_valid` |
| `irq_o` | out | Level: run finished (`DONE`) or error latched (`ERR` state) |
| `idle_o` | out | Bridge FSM idle and device not busy |

Bridge FSM: `IDLE` (sample request, one edge) → `WAIT` (execute CSR access; for `LD_DATA` wait for
the top's `ld_ready_o`) → `RESP` (`host_ready=1`, held until `host_valid` drops) → `IDLE`.
Minimum 3 clocks per transaction; the host **must drop `host_valid` for ≥1 cycle between
transactions** (do not back-to-back strobes; see the Wishbone note below). The request is
registered once, so later pin changes while `host_valid` is held are ignored (checked in the TB).

The bridge clears the latched payload and response data on return to IDLE.
A held response can outlive device cleanup. Stop new requests, retire the
last response and check `idle_o` with `host_valid` low before handoff.
The device verification bit alone cannot establish bus quiescence.
Configuration and debug selectors remain programmed.

## CSR map (byte addresses; 32-bit words)

| Addr | Name | Acc | Description |
|------|------|-----|-------------|
| `0x000` | `MAGIC` | RO | `0x42494C32` ("BIL2") |
| `0x004` | `VERSION` | RO | CSR map version (`1`) |
| `0x008` | `CTRL` | WO | One-cycle pulses: `[0]` begin, `[1]` commit, `[2]` run, `[3]` zeroize. `begin` wins over `zeroize` if both are set (top semantics). A pulse in a state that does not accept it is dropped by the top (as on the direct ports) |
| `0x00C` | `STATUS` | RO | `[3:0]` state (0 IDLE, 1 CLEAR, 2 LOAD, 3 COMMIT, 4 LOADED, 5 RUN, 6 DIGEST, 7 DONE, 8 ERR), `[4]` busy, `[5]` done, `[6]` zero_verified, `[7]` ld_ready, `[8]` ld_drop (sticky; cleared by begin/zeroize), `[9]` err≠0 |
| `0x010` | `ERR` | RO | `err_o[15:0]` (2/3 BKART2 fault codes; `0x100`/`0x101`/`0x102` RTL-only) |
| `0x014` | `TARIFF` | RW | `[15:0]`, reset `1` |
| `0x018` | `CAPS` | RW | `[7:0]` |
| `0x01C` | `ENTRY` | RW | entry PC |
| `0x020`/`0x024` | `MAX_CYCLES_LO`/`_HI` | RW | 64-bit budget |
| `0x028` | `MAX_OUT` | RW | |
| `0x02C` | `MAX_PAGES` | RW | `[15:0]` |
| `0x030` | `LD_DATA` | WO | `[7:0]` image byte. **Stalls** (`host_ready` low) until the top accepts it (SHA block boundary: up to ~65 clocks observed). Outside `LOAD` the byte is dropped, `STATUS.ld_drop` set, bus does not hang |
| `0x040` | `EXIT_KIND` | RO | 0 halt, 1 budget, 2 fault |
| `0x044` | `FAULT` | RO | fault kind (valid when `EXIT_KIND`=2) |
| `0x048` | `FAULT_PAYLOAD` | RO | |
| `0x04C`/`0x050` | `CYCLES_LO`/`_HI` | RO | BKART2 cycles |
| `0x054` | `MEM_HW` | RO | memory high-water (pages) |
| `0x058` | `CAPS_AT_EXIT` | RO | |
| `0x05C` | `TARIFF_O` | RO | |
| `0x060` | `OUT_LEN` | RO | |
| `0x064` | `PC` | RO | `dbg_pc` |
| `0x080..0x09C` | `CODE_DIGEST[0..7]` | RO | SHA-256 of the image; word 0 = digest bytes 0..3 **big-endian** (byte 0 in bits 31:24) |
| `0x0A0..0x0BC` | `OUT_DIGEST[0..7]` | RO | same layout |
| `0x0C0..0x0DC` | `ARTIFACT_DIGEST[0..7]` | RO | BKART2 artifact digest, same layout |
| `0x100` | `DBG_REG_SEL` | RW | `[4:0]` |
| `0x104` | `DBG_REG_DATA` | RO | `x[DBG_REG_SEL]` |
| `0x108` | `DBG_MEM_ADDR` | RW | guest RAM byte address |
| `0x10C` | `DBG_MEM_DATA` | RO | byte at `DBG_MEM_ADDR`; **read auto-increments** the address |
| `0x110` | `DBG_OUT_ADDR` | RW | out-buffer byte address |
| `0x114` | `DBG_OUT_DATA` | RO | byte at `DBG_OUT_ADDR`; read auto-increments |

Unmapped reads return 0; writes to RO/unmapped words are ignored. Digests are only meaningful
after `STATUS.state == DONE` (code digest after `LOADED`); debug windows are for a quiescent device
(`LOADED`/`DONE`/`IDLE`), not while `RUN`/`CLEAR`.

## Scrub guarantee

`BEGIN` and `zeroize` scrub every RAM page that may hold data, not only the pages of the new
`MAX_PAGES`: dirty-page bits are cleared only after a page has been scrubbed, and reset marks all
pages dirty because it does not clear the RAM. Checked by the `residue` cases in
`tb/bilisa_bridge_main.cpp`. A rejected `BEGIN` scrubs nothing; the next accepted `BEGIN` or
`zeroize` does. `XL_BRAM=1` tile storage is outside this check.

## Host sequence (mirror of `tb/bilisa_bridge_main.cpp`)

```text
write CTRL=zeroize; poll STATUS.state==IDLE        (dispose; STATUS.zero_verified)
write TARIFF/CAPS/MAX_CYCLES/MAX_OUT/MAX_PAGES/ENTRY
write CTRL=begin;   poll STATUS.state==LOAD        (ERR => read ERR)
write LD_DATA x N   (backpressured)
write CTRL=commit;  poll STATUS.state==LOADED      (ERR => read ERR)
write CTRL=run;     poll STATUS.state==DONE        (or wait on irq_o)
read EXIT_KIND/FAULT/CYCLES/ARTIFACT_DIGEST ...
```

## Verification

| Target | What it proves |
|--------|----------------|
| `make -C sim bilisa-bridge-smoke` | MAGIC/VERSION, CSR RW readback, RO writes ignored, unmapped reads, registered-request sampling, `host_ready` hold, `LD_DATA` drop outside `LOAD`, `LD_DATA` backpressure |
| `make -C sim bilisa-bridge-parity` | Default `BRIDGE_SUBSET=all`: init/validation checks + all 24 named `v2_*`/`v2t2_*` vectors + 6 directed + the full 256-row corpus, same goldens as `bilisa-parity`, driven **only** through the bus (digests read back from CSRs, out buffer/RAM/regs read through the debug windows, state digest and BKART2 recomputed on the host) |
| `make -C sim bilisa-bridge-parity BRIDGE_SUBSET=chamber7` | Fast cut (~20 s incl. build): the seven pass/fail-paired `v2_*` workloads (`cmp4`, `lenN`, `pack2`, `policy`, `rev4`, `rot4`, `sum4` = 14 vectors) + init checks |
| `BRIDGE_SUBSET=named` | All named + directed, no corpus |
| `make -C synth bilisa-bridge` | Yosys `synth_ice40` of the bridge+top (small params). Flow/sizing only; **slow** (~4.5 min on om1; `check -assert` clean). Measured 2026-12-03: ~21.7k `SB_LUT4`, ~7.3k flops, 32 `SB_RAM40_4K` (bare top ~20.4k LUT, so the bridge adds ~1.3k, mostly digest/CSR read muxes). No P&R (HX8K does not fit, same as the bare top), no ECP5 run for the bridge |

Shared goldens are the bilkrnl-pinned `tb/bilisa_vectors/` (unchanged). `tb/bilisa_vec.h` holds the
host-side SHA-256 reference and vector loaders shared with the direct-port harness
`tb/bilisa_main.cpp`.

## How LiteX attaches

**Superseded by `docs/litex-sim.md`**: `rtl/bil_wb_slave.sv` + `rtl/bil_bilisa_wb.sv` +
`soc/bil_litex.py` implement this (sim-proven, CPU-less SoC only; partial-lane writes return
`wb_err`, `bus_timeout` caveat). The sketch below is the original pre-implementation note, kept
for the CPU-SoC items that remain untested.

Wishbone classic slave → bridge (SystemVerilog sketch):

```systemverilog
// ack must be a ONE-cycle pulse and the next strobe must see >=1 idle cycle,
// because host_ready is held until host_valid drops.
logic ack_q;
wire  req      = wb_cyc & wb_stb & ~ack_q;
assign wb_ack  = host_ready & req;
always_ff @(posedge clk) ack_q <= wb_ack;
bil_bilisa_req_bridge u_bil (
  .clk, .rst_n,
  .host_valid(req), .host_write(wb_we),
  .host_addr({wb_adr[13:0], 2'b00}),      // 32-bit word addressing
  .host_wdata(wb_dat_w), .host_rdata(wb_dat_r), .host_ready,
  .irq_o(bilisa_irq), .idle_o());
```

LiteX side (Python sketch): a `Module` exposing a `wishbone.Interface()` (32-bit data,
`adr` width 14) that instantiates the SystemVerilog above via `Instance("bil_bilisa_req_bridge", ...)`,
`platform.add_source(...)` for the five BilISA RTL files + the bridge, and
`soc.bus.add_slave("bilisa", wb, SoCRegion(origin=0x8000_0000, size=0x1000, cached=False))`.
`irq_o` can feed `soc.irq.add("bilisa")`. A CSR-bus (`csr.bank`) mapping is also possible but
awkward for the large digest/debug space; a Wishbone slave is the intended attach.

Known caveats before any LiteX claim:

- The host/CPU must tolerate multi-cycle access (≥3 clocks; `LD_DATA` up to ~65). Poll STATUS
  before stall-sensitive masters; `RUN` is **not** a stall (STATUS shows `RUN`, IRQ/poll for `DONE`).
- Synth clock (`docs/bilisa-m5.md`: ~14 MHz open-tools Fmax on ECP5-45F for the bare top) is far below
  a typical LiteX sys_clk; a slow clock domain + CDC (or `AsyncFIFO`/CSR crossing) is the
  integrator's problem and unaddressed.
- No timing constraints, no pin map, no on-silicon run.
