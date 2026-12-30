# Synthesis status (phase B)

Scope: open-tools synthesis + place-and-route of the SoftISA device for a small FPGA, plus the
RTL changes that made it fit. **No board, no pin constraints, no hardware run.** Architectural
behaviour is unchanged: `make -C sim parity-all parity-gate` is green (see below).

Pin: bilkrnl `a3bfa6b` (same as `docs/parity-status.md`).

## Flow

```bash
make -C synth             # sv2v -> Yosys synth_ice40 -> nextpnr-ice40 (HX8K, CT256), prints the report
make -C synth bridge      # same flow with bil_softcpu_req_bridge as top (build-bridge/; still unconstrained)
make -C synth synth       # stop after Yosys (no P&R)
make -C synth ecp5-stat   # Yosys-only sizing on ECP5 at a larger RAM config
make -C sim parity-small  # Verilator, same RTL + vectors, synth-sized parameters
make -C sim parity-gate   # Verilator on the Yosys-synthesized netlist + iCE40 cell models
make -C sim bridge-parity # Verilator through the registered-request bridge
```

Tools used: sv2v 0.0.13, Yosys 0.71, nextpnr-ice40 0.11.1 (icestorm), Verilator 5.054
(all from Homebrew on Linux). `make -C synth` fails with install hints if one is missing.

Why sv2v: Yosys' built-in Verilog frontend rejects the RTL's SystemVerilog (unpacked-array
`localparam`s, `unique case`, tasks, enums). The `.sv` files stay the only source of truth;
sv2v output (`synth/build/bil_softcpu.v`) is a build product. `yosys-slang` would remove the
sv2v dependency; it was not available in the packaged Yosys. `parity-gate` simulates the
*synthesized* netlist, so a sv2v/Yosys mis-translation would show up as a parity failure.

Device size is a Yosys `chparam`: `MAX_PAGES` (RAM pages = `HW_CAPS.max_pages`) and
`OUT_DEPTH` (out buffer bytes, power of two >= 4).

## Result: iCE40 HX8K (CT256), `MAX_PAGES=2`, `OUT_DEPTH=2048`

nextpnr seed 1, `--freq 12` (HX8K-breakout oscillator; goal only):

| Resource | Used | Available |
|----------|------|-----------|
| Logic cells (`ICESTORM_LC`) | 7502 | 7680 (**97 %**) |
| BRAM (`SB_RAM40_4K`) | 20 (16 RAM + 4 out buffer) | 32 |
| `SB_IO` (unconstrained, auto-placed) | 86 | 206 |
| Fmax (post-route, `clk`) | 41.7 MHz | -- |

Yosys cell counts before P&R: 5874 `SB_LUT4`, ~3100 flops, 1468 `SB_CARRY`, 20 `SB_RAM40_4K`.

| Module | LUT4 | Flops | Notes |
|--------|------|-------|-------|
| `bil_sha256` | 2138 | ~1620 | Pre-refactor baseline (had separate 64 B `blk_q` + 16-word `win_q`). `rtl/bil_sha256.sv` now packs incoming bytes directly into `win_q[0:15]` (zero `blk_q`, -512 flops & -64:4 mux; proved bit-exact in `formal/lean/RtlOptProofs/Sha256ZeroBlk.lean`, pending Verilator `parity-gate` + HX8K Yosys/nextpnr re-measurement). |
| `bil_softcpu_mmio` | 2684 | ~1160 | header file, two 256-bit digests, 64-bit cycles, wide counters |
| `bil_softisa_core` | 789 | ~256 | 64-bit cycle counter + compare |
| `bil_softcpu_top` | 304 | 66 | RAM + out-buffer BRAMs |

Caveats, stated plainly:

- **97 % is tight.** Before the core-limits trim below, plain `synth_ice40` (also `-abc9`/`-abc2`)
  came out at 7681/7680 LCs: one LC over, and nextpnr failed. `-dff` gave 7636 (99 %); with the trim
  it is 7502 (97 %). `make -C synth` pins `-dff`; do not expect headroom for features without trimming (the SHA block buffer + window and the 32-bit counters in the
  controller are the obvious targets).
- Fmax is the `clk` domain only. `req_ready` / `req_rdata` are combinational functions of the bus
  inputs (and the out-buffer read address of `req_wdata`), so pin-to-pin paths exist and are
  reported by nextpnr as `<async>`; they are unconstrained here. A real bus wrapper should register
  the request (see open decisions) before the 41.7 MHz figure means anything at the pins.
- Pins are placed automatically (`--pcf-allow-unconstrained`); `make -C synth bitstream` produces a
  `.bin` for flow validation only.
- Numbers move with nextpnr seed; the utilisation (not Fmax) is what is stable.

ECP5 sizing (`make -C synth ecp5-stat`, Yosys only, `MAX_PAGES=16`, `OUT_DEPTH=4096`):
5646 `LUT4`, 3075 `TRELLIS_FF`, 739 `CCU2C`, 36 `DP16KD` (32 RAM + 4 out buffer). That fits an
LFE5U-25F (56 BRAM) with room; **nextpnr-ecp5 was not run** (not installed), so no ECP5 timing claim.

## `max_pages` decision

| Build | `MAX_PAGES` | `HW_CAPS` | Why |
|-------|-------------|-----------|-----|
| Sim default / contract | 256 | `0xFFFF_0100` | DEVICE.md default; 1 MiB RAM, not synthesizable on small parts |
| Synth default (iCE40 HX8K) | **2** | `0x2000_0002` | 8 KiB = 16 of 32 BRAMs; chamber/unit images all declare `pages=1` and are <= 128 B of code |
| ECP5 sizing | 16 | `0xFFFF_0010` | see below |

- `HW_CAPS` reports the real device: `pages = MAX_PAGES`, `max_code = min(65535, MAX_PAGES*4096)`.
  Images declaring more pages get `LOAD_ERR=PAGES`; images with `code_len > pages*4096` get
  `VM_INIT` (existing behaviour). This is the "reduce `max_pages` if documented" allowance of
  bilkrnl `docs/roadmap/1d-fpga.md`; the reduced cap is the build parameter above.
- **16 pages (64 KiB) is the useful architectural ceiling.** SoftISA data addresses are 16-bit
  (`LD`/`ST`/`JMP`/`JZ` operands) and `code_len` is <= 64 KiB, so pages above 16 can never be
  touched by a program. Only the contract default of 256 needs 1 MiB; any larger-than-16 value
  buys nothing but zeroize time.
- Early-stage image rule for the HX8K build: images must declare `pages <= 2` and fit in 8 KiB.
- Unrelated hardening found on the way: `IMG_FIFO` bytes were streamed into RAM at `fifo_ci <
  code_len` *before* COMMIT validated the header. With a reduced RAM that would wrap and alias, so
  writes are now also gated by `fifo_ci < MAX_PAGES*4096` (no change at 256 pages).

## Out buffer (`OUT_DEPTH`)

- 2048 B in the synth build (4 BRAMs). The sim default stays 4096. `Out` past the depth faults
  `OutOverflow` where the C model grows to `max_out_bytes`; all PARITY rows emit <= 4 bytes, and the
  extended protocol test emits 11.
- The buffer is now **four byte banks with synchronous read** (was an async 4-byte window, which
  Yosys can only build from flops/LUTs: 256 B alone cost 6135 LUT4 + 2048 flops). The controller
  presents a read address and gets the 4-byte window the next cycle. While idle the address is the
  *next* value of `OUT_READ_IDX`, so the window for the current index is always ready when a bus
  read arrives (even back-to-back with the write/read that moved the index). `OUT_DIGEST` hashing
  gained one `E_OH_REQ` cycle per byte (a few clocks per vector; architectural values unchanged).
- New protocol checks cover the rotation/carry path: 11 distinct bytes, `OUT_DATA` word reads from
  every start alignment, `OUT_DIGEST` over a multi-byte buffer, zeroize of the whole buffer.
  Breaking the bank-carry term fails 11 checks (mutation done by hand).
- Core limits (`max_cycles`, `max_out`, `max_pages`) are no longer copied into core registers; the
  core reads the controller's header file directly (stable from COMMIT until the clear that resets
  the core). Saves 112 flops; found necessary to fit HX8K.

## Open bus decisions (still open; nothing here chooses a bus)

| Question | State after phase B |
|----------|---------------------|
| Bus (AXI-Lite / Wishbone / APB) | **TBD.** The device keeps its plain word bus with `req_ready` low while busy (commit hash, run, out hash, zeroize sweep). That maps naturally to Wishbone `stall`/`ack` or AXI-Lite ready; APB needs `PREADY` (wait states) or a poll variant. |
| Request registering | **`rtl/bil_softcpu_req_bridge.sv`** registers the host request (`make -C sim bridge-parity`; optional `make -C synth bridge`). Default `make -C synth` still uses bare `bil_softcpu_top` (combinational `req_*` at auto-placed pins). Constrained pin timing not claimed. |
| Wait-state vs poll/IRQ | **TBD.** Long operations: `RESET_ZEROIZE` sweeps `max(MAX_PAGES*4096, OUT_DEPTH)` bytes at ~3 clocks/byte (clear, then request + check; ~25k clocks for a 2-page device, ~3.15M for 256 pages, including retries from Disposed), `RUN` is unbounded by cycles budget. Stalling the bus that long is only acceptable on a fabric that tolerates it; otherwise add a busy bit / IRQ (changes `STATUS` observation, so a DEVICE.md change). |
| Host fabric / board | **TBD.** Nothing board-specific yet. HX8K was picked because it is the largest iCE40 with a well-known open flow; ECP5 is the headroom option (16 pages, 4 KiB out buffer). |
| `VERSION` freeze | Unchanged: draft `0x0001_0000`. |

## Bridge synth (`make -C synth bridge`)

Registered top fits HX8K at seed 1: **7617/7680 LC (99 %)**, 20 BRAM, Fmax ~42.8 MHz @ 12 MHz
goal — still `--pcf-allow-unconstrained`, **not board-ready**. Default synth stays on bare
`bil_softcpu_top` (97 %) so flow validation is not blocked by the tighter wrapper.

## Not done

- No physical-pin constraints, board, or on-hardware run; no timing at the pins.
- No nextpnr-ecp5 run (Yosys sizing only).
- Area headroom on HX8K is small; trimming candidates: SHA block buffer / window duplication,
  32-bit `idx_q`/`zmem_q`/`fifo_len_q` in the controller (need ~20 bits), result-window copies that
  mirror core registers.
- `mem_high_water`, `lowered add_imm`, and the sealed `*_fail` twins are still model-only
  (`docs/parity-status.md`).
