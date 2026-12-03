# BilISA (`bilisa/2`) RTL — status (3A M4 + XL + M5 FPGA path)

Out-of-tree BilISA second body. Separate from SoftISA MMIO (SoftISA stays bilkrnl
default, ADR-0003); shares only `rtl/bil_sha256.sv`. Stock bilkrnl `verify.sh` never
touches it.

```bash
make -C sim bilisa-parity        # build + run (Verilator >= 5); full ISA tile sizes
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
| TB | `tb/bilisa_main.cpp` | Verilator C++; sync dbg_mem; checks `zero_verified_o` |

Bad config / image → `err_o` (BKART2 2/3 + RTL `0x100`/`0x101`/`0x102`).

## What is checked (`make -C sim bilisa-parity`)

Same tiers as M4+XL: workload-pass/fail, exit, xl-pass/fail (`v2t2_*`), corpus 256,
directed. Digests in RTL; end-state digest + residue after dispose; `zero_verified_o`
after dispose when prior pages > 0.

## M5 / synthesis

See [`bilisa-m5.md`](bilisa-m5.md). Summary:

- `make -C synth bilisa` → `MAX_PAGES=1`, `OUT_DEPTH=256`, `XL_*=2/2/8`, unconstrained pins
- SoftISA `make -C synth` / `bridge` unchanged (separate build dirs)
- **No board, no on-silicon claim**
- LiteX host / systolic XL array: stubbed in docs only

## Not done / deviations (honest partial)

* **XL_GFX** still `IllegalInsn`; `v2g_*` not ingested
* **No DPI lockstep** vs `bil_bilisa.c`
* **LiteX / constrained pins / board run** — not started
* Synth tile size is smaller than sim; do not expect `v2t2_tile_large` on the synth netlist
* Dispose clear is dirty-page for RAM + full out; verify spans `mem_bytes` + `OUT_DEPTH`
