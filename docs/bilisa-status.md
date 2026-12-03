# BilISA (`bilisa/2`) RTL — status (3A M4 + XL tariff 2)

Out-of-tree, **simulation-only** RTL for the bilkrnl BilISA second body. It is a separate device
from the SoftISA MMIO product (SoftISA stays the bilkrnl default, ADR-0003); it shares only
`rtl/bil_sha256.sv`. Stock bilkrnl `verify.sh` never touches it.

```bash
make -C sim bilisa-parity        # build + run (Verilator >= 5)
make -C sim bilisa-vectors-check # tb/bilisa_vectors drift vs ../bilkrnl
```

## What is implemented

| Piece | File | Notes |
|-------|------|-------|
| RV32I core | `rtl/bil_bilisa_core.sv` | In-order, one retire per clock. All of RV32I base (no CSR/`fence.i`), strict decode: every undefined encoding is `IllegalInsn(word)` (fault 8). `FENCE` is a NOP, `EBREAK` halts, `ECALL` is `EnvCall` (fault 7) |
| Crucible control | same | custom-3: `bil.weaken` / `bil.out` / `bil.out_buf` (`out_buf` spends one clock per byte but is one retire) |
| XL_SYS int8 tile | same | custom-2 under `tariff_id = 2`: `cfg_tile` / `load_row_a` / `load_col_b` / `pulse_mac` / `store_slice_c` with closed-form pulse surcharges (`⌈K/4⌉` ingest, `⌈M·N/16⌉` pulse, `⌈M·N/4⌉` store). Multi-cycle wall clocks for descriptor/element traffic; architectural `cycles` match C |
| Retire accounting | `rtl/bil_bilisa_acct.sv` | +`chg_n` cycles/retire (saturating, incremented value kept on exceed); `out_bytes` charge (overflow wins over OOB); page budget + bounds; high-water (updated even when the last byte then fails, as in C) |
| Device / lifecycle | `rtl/bil_bilisa_top.sv` | `begin` (validate + zeroize + cfg) → image stream → `commit` (validate + `code_digest`) → `run` → `out_digest` + BKART2 `artifact_digest` computed by streaming SHA-256 → `zeroize` (dispose) |
| SHA | `rtl/bil_sha256.sv` | reused unchanged; one instance, time-shared for code / out / artifact digests |
| TB | `tb/bilisa_main.cpp` | Verilator C++; drives only the device ports |

Bad config / image is reported in `err_o` instead of running (no BKART2): BKART2 fault codes 2/3 as
in `bil_bilisa_init`, plus RTL-only `0x100` (exceeds `MAX_PAGES` / `OUT_DEPTH`), `0x101` (bad caps),
`0x102` (unsupported tariff — anything other than 1 or 2).

## What is checked (`make -C sim bilisa-parity`)

Vectors are generated from `../bilkrnl/tests/bilisa/` by `tools/gen_bilisa_vectors.py` (read-only):

| Tier | Cases | Compared against bilkrnl |
|------|-------|--------------------------|
| `workload-pass` | 7 (`v2_{policy,rev4,rot4,sum4,cmp4,lenN,pack2}_pass`) | exit/fault/cycles, `code_digest`, `out_digest`, `artifact_digest` (BKART2), architectural end-state digest |
| `workload-fail` | 7 fail twins | same |
| `exit` | 6 (`v2_fixture_*`: budget_exceeded, ecall, illegal_custom3, missing_cap, out_overflow, out_buf_oob) | same |
| `xl-pass` / `xl-fail` | 4 (`v2t2_tile_{small,large}_{pass,fail}`) | same (`tariff_id = 2`) |
| `corpus` | 256 random RV32I + custom-3 programs | exit/fault/cycles, `artifact_digest`, end-state digest |
| `directed` | 6 hand-assembled (page-boundary access, multi-page high-water, `bil.weaken` equal/strengthen) | exit/fault/cycles/high-water/caps; expected values derived from `bil_bilisa.c` semantics, no bilkrnl golden |

The digests are produced **in RTL**; the TB additionally recomputes `out_digest` from the out
buffer and the BKART2 framing from the RTL's own outputs, and hashes the end state
(`x0..x31`, `pc`, `SHA(mem)`) read through debug ports (the C `bil_bilisa_state_digest`). After every
case the TB disposes and probes RAM / out buffer / registers / `pc` for residue (TC-14 style).
Init-validation errors (bad tariff, pages, entry, alignment, caps, over-long image) are checked too.

The harness was mutation-checked by hand (SLT/SRA/BGE/BNE/JALR/FENCE/LH semantics, budget
off-by-one, BKART2 header bytes, out-charge, weaken strengthening, last-byte page check,
high-water update rules): every non-equivalent mutant fails the suite. Two mutants are equivalent
by construction: dropping the `addr + len <= mem_bytes` bound (subsumed by the page budget, because
the RAM extent *is* `max_pages * 4096`) and gating the BKART2 fault field on exit kind (the core
already reports `0` for non-fault exits).

## Not done / deviations (honest partial)

* **XL_GFX (custom-0) is not implemented** — it decodes as `IllegalInsn` under both tariffs.
  Named `v2t2_*` fixtures do not use it; C/Rust GFX goldens (`v2g_*`) are not ingested.
* **XL_SYS under `tariff_id = 1`** (Rust scalar stub) is not modelled — custom-2 is `IllegalInsn`
  there, matching the C body. The `corpus_xl.txt` random XL corpus is not ingested (named
  tensor jobs are the gate).
* **No DPI lockstep against `bil_bilisa.c`**; per-retire equality is not traced. The check is
  end-state + digest equality against the bilkrnl-pinned goldens (which the C body and Rust
  oracle already agree on), including the random corpus and the four `v2t2_*` tensor jobs.
* Memory is a byte array with combinational reads and a 4-byte masked write port: fine for
  Verilator, **not BRAM-mappable** and not covered by `make -C synth` (which builds the SoftISA
  device only). No timing / area claim for BilISA. Tile staging/acc live as flops in the core
  (max 16×64×2 int8 + 16×16 i32).
* `MAX_PAGES` (default 16 = 64 KiB, power of two ≤ 256) and `OUT_DEPTH` (default 4096) bound what
  the device accepts; the architectural ceiling (256 pages) is a parameter away.
* Dispose (`zeroize`) is a serial clear (≈ `max(mem, OUT_DEPTH)` clocks); tile state is cleared
  on core `init_i` (begin / zeroize).
* Retire wall-clock cost is 1 clock for most ops; `bil.out_buf` and XL descriptor/element loops
  take extra clocks. BKART2 `cycles` is the architectural tariff and is unaffected.
