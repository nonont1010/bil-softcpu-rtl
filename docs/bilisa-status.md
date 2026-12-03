# BilISA (`bilisa/2`) RTL — status (3A M4 + XL + M5 FPGA path)

Out-of-tree BilISA second body. Separate from SoftISA MMIO (SoftISA stays bilkrnl
default, ADR-0003); shares only `rtl/bil_sha256.sv`. Stock bilkrnl `verify.sh` never
touches it.

```bash
make -C sim bilisa-parity        # build + run (Verilator >= 5); full ISA tile sizes
make -C sim bilisa-dpi           # bilisa-parity + per-retire lockstep vs bil_bilisa_step (C)
make -C sim bilisa-vectors-check # tb/bilisa_vectors drift vs ../bilkrnl
make -C synth bilisa             # M5 open-tools synth (see docs/bilisa-m5.md)
```

## What is implemented

| Piece | File | Notes |
|-------|------|-------|
| RV32I core | `rtl/bil_bilisa_core.sv` | In-order; sync-mem `C_IF`/`C_LD`/COPY·XL waits (M5); architectural cycles unchanged |
| Crucible control | same | custom-3: `bil.weaken` / `bil.out` / `bil.out_buf` |
| XL_SYS int8 tile | same | `tariff_id=2`; sim `-GXL_*=16/16/64`; synth defaults 2/2/8 |
| Retire accounting | `rtl/bil_bilisa_acct.sv` | base-and-bound via `max_pages` / `mem_bytes` |
| Banked BRAM | `rtl/bil_bilisa_mem.sv` | 4 byte banks, 1-cycle sync read; dirty-page bits |
| Device / lifecycle | `rtl/bil_bilisa_top.sv` | begin→load→commit→run→digests; dispose dirty-page clear + `zero_verified_o` |
| SHA | `rtl/bil_sha256.sv` | reused; time-shared |
| TB | `tb/bilisa_main.cpp` | Verilator C++; sync dbg_mem; checks `zero_verified_o`; `-DBIL_LOCKSTEP` adds the C lockstep |
| Retire / trace probes | `bil_bilisa_core` `retire_o`; `bil_bilisa_top` `retire_o`, `trc_*` | observation-only outputs (see below) |

Bad config / image → `err_o` (BKART2 2/3 + RTL `0x100`/`0x101`/`0x102`).

## What is checked (`make -C sim bilisa-parity`)

Same tiers as M4+XL: workload-pass/fail, exit, xl-pass/fail (`v2t2_*`), corpus 256,
directed. Digests in RTL; end-state digest + residue after dispose; `zero_verified_o`
after dispose when prior pages > 0.

## Per-retire lockstep (`make -C sim bilisa-dpi`)

Same RTL and same `tb/bilisa_main.cpp` as `bilisa-parity`, built with `-DBIL_LOCKSTEP` into
`sim/build-bilisa-dpi/` and linked against the **unmodified** bilkrnl C sources
`softcpu/qemu/{bil_bilisa,bil_isa,sha256}.c` (compiled with `cc`; `BILKRNL_ROOT`, default
`../bilkrnl`, overrides the path). Run = everything `bilisa-parity` checks **plus**:

* `bil_bilisa_init_tariff` with the vector's budget/caps/tariff, then for **every RTL retire**
  one `bil_bilisa_step` and a compare of:
  `pc`, `cycles`, `x0..x31`, `out_len`, `caps`, memory high-water pages, every guest-RAM byte
  and out-buffer byte written by that retire (snooped from the core's write strobes), and on
  the terminal retire `exit_kind` / `fault_kind` / `fault_payload` (+ step class
  CONTINUE/EXIT/FAULT). RTL must not be terminal on a CONTINUE retire.
* End of case: C `bil_bilisa_state_digest` == RTL-derived state digest; RTL out buffer == C out.
* First divergence per case is printed with retire index and field, then the case stops stepping.

Retire definition: `retire_o` pulses for one clock when the core FSM enters `C_IF` (instruction
completed) or `C_DONE` (Halt / Budget / Fault step) from any state other than `C_IDLE`. It is a
passive monitor (a 4-bit previous-state register + compare); no control path reads it. The
`trc_*` ports on `bil_bilisa_top` expose the core's RAM / out-buffer write strobes; the
`bil_bilisa_fpga_top` wrapper leaves all of them unconnected.

Vector set (same as `bilisa-parity`): 24 named (`v2_*` tariff 1: 20; `v2t2_*` tariff 2: 4),
6 directed (page-boundary / weaken), 256-case corpus (tariff 1). Last run: 4956 retires
(tariff 1: 4654, tariff 2: 302) / 286 cases, 0 mismatches. Mutation-checked: a wrong XOR-immediate
and a wrong `XL_PE_LANES` surcharge are each reported at the exact retire.

SKIP / fail behaviour: if `$(BILKRNL_ROOT)/softcpu/qemu/bil_bilisa.c` is missing the target
prints `bilisa-dpi: SKIP ... NO LOCKSTEP CLAIM` and exits 0 (no oracle, no claim). Any mismatch,
C-side init rejection of a vector the RTL accepted, or missing terminal retire exits non-zero.
This is a direct C-linkage lockstep in the Verilator C++ harness, **not** a SystemVerilog
`import "DPI-C"`. Not compared per retire: XL tile internals (`t_a/t_b/t_acc`; visible only
through the stored C tile bytes), SHA/BKART2 digests (covered by the end-state checks), and
XL_GFX (custom-0; still `IllegalInsn` in RTL, C implements it, so no GFX vectors are run).
Verilator-only; no synthesis-netlist or board claim.

## M5 / synthesis

See [`bilisa-m5.md`](bilisa-m5.md). Summary:

- `make -C synth bilisa` → `MAX_PAGES=1`, `OUT_DEPTH=256`, `XL_*=2/2/8`, unconstrained pins
- SoftISA `make -C synth` / `bridge` unchanged (separate build dirs)
- **No board, no on-silicon claim**
- Host CSR bridge (`bil_bilisa_req_bridge`): sim-only, `docs/bilisa-host-bridge.md`; Wishbone slave + CPU-less LiteX sim SoC: sim-only, `docs/litex-sim.md`; LiteX SoC with a CPU: not built

## Not done / deviations (honest partial)

* **XL_GFX** still `IllegalInsn`; `v2g_*` not ingested
* Per-retire lockstep vs `bil_bilisa.c` exists (`bilisa-dpi`, sim only, requires `../bilkrnl` C sources); no SV `import "DPI-C"`, no XL tile-internal compare
* **LiteX SoC with a CPU / constrained pins / board run** — not started (host CSR bridge, Wishbone adapter and a CPU-less LiteX sim SoC exist in sim only)
* Synth tile size is smaller than sim; do not expect `v2t2_tile_large` on the synth netlist
* Dispose clear is dirty-page for RAM + full out; verify spans `mem_bytes` + `OUT_DEPTH`
