# Board bring-up (Phase C)

**Status:** bus-wrap progress (2026-12-02). Registered-request bridge is real RTL with Verilator
coverage and an optional synth top. **Still no physical board, no constrained bitstream, no
on-hardware run.** Phase A (Verilator PARITY) and Phase B (open-tools synth) remain green; C
checklist items below track honest progress only.

Pin: bilkrnl `a3bfa6b` · `CONTRACTS.md` · sibling [`docs/roadmap/1d-fpga.md`](https://github.com/nonont1010/bilkrnl/blob/main/docs/roadmap/1d-fpga.md) Phase C.

## Reference target (provisional)

| Item | Choice | Notes |
|------|--------|-------|
| FPGA | Lattice iCE40 **HX8K** (CT256) | Same part as Phase B flow (`make -C synth`); 97 % LC util at `MAX_PAGES=2` |
| Clock | 12 MHz on-board oscillator | Matches `synth/Makefile` `--freq 12` goal |
| Board | [iCEBreaker / HX8K breakout class](https://github.com/icebreaker-fpga/icebreaker) | Familiar open flow; **not committed** — see `docs/open-decisions.md` |
| Host CPU | TBD (RPi, VexRiscv, bare test harness) | LiteX vs bare SoC still open |
| Bus to device | TBD | Device RTL keeps plain word bus; wrapper adds fabric + registered request |

Headroom option: ECP5 (`make -C synth ecp5-stat`, 16 pages) for a later board — Yosys sizing only,
no P&R yet (`docs/synth-status.md`).

## MMIO aperture and MAGIC probe

The guest kernel discovers the device by reading **`MAGIC`** at offset `0x0000` in the **64 KiB**
MMIO window (`BIL_SOFTCPU_MMIO_SIZE = 0x10000`). Expected value: **`0x314C4942`** (`"BIL1"` LE).
Full register map: bilkrnl [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md).

| Field | Offset | RTL / contract |
|-------|--------|----------------|
| `MAGIC` | `0x0000` | `bil_softcpu_mmio` — constant |
| `VERSION` | `0x0004` | `0x0001_0000` (1C draft); freeze TBD (`docs/parity-status.md`) |
| `HW_CAPS` | `0x0008` | `{ max_code[31:16], max_pages[15:0] }` — **build-specific** |
| `STATUS` … `ZERO_VERIFIED` | `0x000C` … `0x0080` | Same offsets as DEVICE.md |

**Guest physical base** is *not* fixed in the kernel: QEMU SoftISA uses **`0x0c000000`** for the C
device probe (`1c-softcpu.md`). On FPGA the SoC decoder picks `mmio-base`; document it in the
board DTS / device tree / LiteX CSR map and ensure the guest driver still sees `MAGIC` at
`base + 0`.

Sub-window rule: only accesses within `[0, 0x10000)` hit the SoftISA registers; outside accesses
must fault or decode elsewhere — match whatever the host fabric implements (AXI decode, Wishbone
slave select, etc.).

## `HW_CAPS` / `max_pages` on hardware

The synthesizable default is **not** the contract sim default:

| Build | `MAX_PAGES` | `HW_CAPS` (typical) | RAM | Out buffer |
|-------|-------------|---------------------|-----|------------|
| Verilator default | 256 | `0xFFFF_0100` | 1 MiB | 4096 B |
| **HX8K synth / proposed first board** | **2** | **`0x2000_0002`** | 8 KiB | 2048 B |
| ECP5 sizing (future) | 16 | `0xFFFF_0010` | 64 KiB | 4096 B |

Rules for early bring-up images:

- `BIL1` header `pages` must be **≤ device `MAX_PAGES`** or `COMMIT_LOAD` returns `LOAD_ERR=PAGES`.
- SoftISA only uses 16-bit data addresses; **>16 pages buys nothing** except longer zeroize
  (`docs/synth-status.md`).
- Chamber + unit PARITY rows all use `pages=1` and fit in 8 KiB — sufficient for digest bring-up.

After board choice is frozen, record the built `MAX_PAGES` / `OUT_DEPTH` in this file and in
`CONTRACTS.md` if the on-hardware claim changes.

## Plain bus → SoC fabric

`bil_softcpu_top` exposes a **host word bus** (not AXI/Wishbone):

```text
req_valid, req_write, req_addr[15:0], req_wdata[31:0]
req_rdata[31:0], req_ready
```

Behaviour matches the Verilator TB: the host holds `req_*` stable while `req_valid` is asserted
until `req_ready` is high for the accepting cycle. Long operations deassert `req_ready` (commit
hash, run, out digest, zeroize sweep).

Phase C must add:

1. **Address decode** — map fabric slave addresses into `req_addr` (64 KiB aperture).
2. **Registered request** — **done in sim / optional synth:** see
   [`bus-registered-request.md`](bus-registered-request.md) and
   `rtl/bil_softcpu_req_bridge.sv` (`make -C sim bridge-parity`, `make -C synth bridge`).
3. **Reset/clock** — async reset synchronizer still TBD; `rst_n` active-low like sim.

Bus family (AXI-Lite vs Wishbone vs APB) remains **TBD** (`docs/open-decisions.md`). Wishbone
`stall`/`ack` maps naturally to `host_ready`; AXI-Lite needs `ARVALID`/`RVALID`/`WREADY` glue;
APB needs multi-cycle `PREADY` for busy phases.

## Pin constraints (stub)

File: [`../synth/pins/hx8k-breakout-stub.pcf`](../synth/pins/hx8k-breakout-stub.pcf)

- Lists **clock** and placeholder **`host_*` bus** pads matching `bil_softcpu_req_bridge`.
- **Not wired** into default `make -C synth` (stays `--pcf-allow-unconstrained` on
  `bil_softcpu_top`). Bridge synth (`make -C synth bridge`) is also unconstrained for now.
- To trial placement: `nextpnr-ice40 ... --pcf synth/pins/hx8k-breakout-stub.pcf` (expect failures
  until every top-level port is assigned).

A Wishbone slave adapter and a CPU-less LiteX *simulation* SoC exist (`docs/litex-sim.md`,
Verilator only). A real LiteX board SoC (CPU, CDC, pins) is **not** started; when chosen,
regenerate PCF from the LiteX build and replace the stub.

## Host software bring-up sequence (acceptance)

Execute on hardware (or a bus-functional model) **before** claiming FPGA PARITY:

1. **Probe** — read `MAGIC`, `VERSION`, `HW_CAPS`; `STATUS == Idle (0)`.
2. **Load** — `BEGIN_LOAD` → stream `IMG_FIFO` → `COMMIT_LOAD`; `STATUS == Loaded`; check
   `LOAD_ERR == 0`.
3. **Run or step** — at least one chamber vector (e.g. `halt` or `policy_pass` image); digests
   match [`softcpu/PARITY.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/PARITY.md).
4. **Read out** — `OUT_LEN`, `OUT_DATA`, `CODE_DIGEST`, `OUT_DIGEST` as needed for the fixture.
5. **Dispose** — `RESET_ZEROIZE`; `ZERO_VERIFIED == 1`; `STATUS == Disposed`.
6. **Repeat** — second load after dispose (single-flight lifecycle).
7. **Opt-in kernel** — only after 1–6 pass: wire guest path like `SOFTCPU=1` / DTB property; keep
   stock `verify.sh` independent of RTL.

Regression while developing the wrapper: `make -C sim parity`, `make -C sim parity-small`,
`make -C synth`, optional `make -C sim parity-gate`.

## Phase C exit checklist

| # | Item | State |
|---|------|-------|
| C1 | Board + bus chosen and recorded in `docs/open-decisions.md` | Open (provisional HX8K; fabric TBD) |
| C2 | Pin constraints for **clock + reset + bus** (real PCF) | Stub only (`host_*` names match bridge) |
| C3 | Registered request bridge in RTL, included in synth top | **RTL + TB green**; optional `make -C synth bridge` (default synth still bare top) |
| C4 | Constrained P&R meets timing at bus pins | Not started |
| C5 | MAGIC probe at documented `mmio-base` | Sim-only (bridge + device); **not** on hardware |
| C6 | Load → run/step → digest match → zeroize on hardware | Not started (no board) |
| C7 | `VERSION` freeze agreed with bilkrnl (if hardware claims PARITY) | Open |
| C8 | Sibling README / `CONTRACTS.md` updated for on-hardware scope | Docs updated for bridge; **no** on-hardware claim |

## Related docs

- [`bus-registered-request.md`](bus-registered-request.md) — wrapper timing sketch
- [`synth-status.md`](synth-status.md) — resource limits, combinational bus caveat
- [`open-decisions.md`](open-decisions.md) — bus / board / fabric TBD table
- [`parity-status.md`](parity-status.md) — what sim proves today