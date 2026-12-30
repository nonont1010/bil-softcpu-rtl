# PARITY status (RTL sim)

Pin: bilkrnl `a3bfa6b` (`softcpu/PARITY.md`, `softcpu/qemu/bil_isa.c`, `bil-softcpu.c`).
Scope: Verilator simulation (RTL, reduced synth-sized RTL, and the Yosys-synthesized iCE40 netlist; see `docs/synth-status.md`). No board, no ratify MMIO (the device never sees `RatifySpec`).

## What a green `make -C sim parity` proves

For each vector in `tb/vectors/` (14 files, run twice: `CMD_RUN`, then repeated `CMD_STEP`):

1. `BEGIN_LOAD` → `STATUS=Loading`; `IMG_LEN` + `IMG_FIFO` stream of the full `BIL1` image; `COMMIT_LOAD` → `LOAD_ERR=0`, `STATUS=Loaded`, `CODE_DIGEST` readable and equal to PARITY.
2. `RUN` (or `STEP` until Done/Faulted; step count must equal `cycles`) → `STATUS` Done/Faulted per `EXIT_KIND`.
3. `EXIT_KIND`, `FAULT_DETAIL`, `CYCLES_{LO,HI}`, `CAPS_AT_EXIT`, `MEM_HIGH_WATER`, `OUT_LEN`, drained `OUT_DATA` bytes, `OUT_DIGEST` (also `== sha256(out)`).
4. `artifact_digest` rebuilt by the TB from the result window (`exit_tag || cycles_le64 || out_len_le32 || out || code_digest || out_digest`) equals the PARITY.md hex.
5. `RESET_ZEROIZE` → `STATUS=Disposed`, `ZERO_VERIFIED=1`, digests / `OUT_LEN` / `OUT_DATA` / `EXIT_KIND` / `FAULT_DETAIL` / `CYCLES` / `MEM_HIGH_WATER` read back zero. The next vector loads from `Disposed`, so RAM/out-buffer reuse is exercised.

Protocol checks (`tb/sim_main.cpp::protocol`): Idle STEP/RUN ignored; `COMMIT` outside Loading → `LOAD_ERR=BUSY`; `LEN` / `IMAGE` / `PAGES` / `VM_INIT` rejects; failed commit leaves `Loading`; `BEGIN_LOAD` while Loading/Loaded → `BUSY` (status unchanged); trailing image bytes past `code_len` are dropped; zeroize idempotent from `Disposed` in its final state.

Every accepted SoftISA zeroize, including a retry from `Disposed`, clears the
verification bit and sweeps the full configured RAM and output buffer. The
image header is gone after the first attempt. Budget three clocks per byte
of the larger region and wait for the bus to become ready. Treat a zero
verification bit as failure even if status reads `Disposed`. The direct RTL
testbench injects a bad verification read and checks that a successful retry
requires a fresh sweep. The host remains responsible for quarantine.

Mutation sanity (done once by hand, not automated): breaking `SubImm` or a vector digest/cycle makes the run fail with exit 1.

## Vector provenance

| Row | Image source | Expected values |
|-----|--------------|-----------------|
| `halt`, `budget_exceed`, `host_escape_e0`, `out_fill_*`, `mem_oob` | encoded in `tools/gen_vectors.py` from the code bytes in PARITY.md | digests must appear verbatim in PARITY.md |
| `policy_fail`, chamber seven | `bil1asm assemble ../bilkrnl/tools/bil1asm/examples/<name>.bil1.ir` (built with `--locked --offline`, `CARGO_TARGET_DIR` under `$TMPDIR`; bilkrnl tree untouched) | same |

`mem_high_water` is **not** pinned by PARITY.md. The generator takes it from its Python port of `bil_isa.c`; treat it as C-model parity, not oracle parity.

## RTL vs C-model deviations (documented, not hidden)

| Topic | C / QEMU | RTL | Impact |
|-------|----------|-----|--------|
| Timing | Command completes inside the MMIO write | Multi-cycle; `req_ready` low while the engine is busy (commit hash, run, out hash, zeroize sweep) | Same observable register values; a bus wrapper must map to wait states or add a poll/IRQ contract (open decision) |
| Out buffer | grows to `max_out_bytes` | `OUT_DEPTH` bytes (4096 sim default, 2048 HX8K build); deeper `Out` faults `OutOverflow`; 4 byte banks, synchronous read | PARITY rows emit ≤ 4 bytes (protocol check emits 11); larger programs need a bigger param |
| `HW_CAPS` | pages 256, code 65535 | `pages = MAX_PAGES`, `code = min(65535, MAX_PAGES*4096)` | Default build identical; synth build reads `0x2000_0002` |
| `0x0030` 32-bit read | returns `MEM_HIGH_WATER` only | `{8'b0, CAPS_AT_EXIT, MEM_HIGH_WATER}` | Matches the LE view of u16@0x30 + u8@0x32; TB reads caps via bits `[23:16]` |
| `OUT_DATA` | byte or word reads | word reads only (4 bytes LE, zero-padded past `OUT_LEN`) | Bus is word-only today |
| Stray write while busy | not possible (sync) | held on the bus until ready, then applied | e.g. a `RESET_ZEROIZE` issued during `RUN` is applied after it finishes (C ignores it in Running) |
| RAM at power-up | `calloc` | not assumed zero; commit zero-fills `[code_len, pages*4096)` | Needed for FPGA BRAM |

## Not done / next

- Lowered B3.4 `add_imm` row and `*_fail` sealed twins (no PARITY digests; could use model-only expectations).
- Optional DPI/differential `STEP` co-sim against `bil_isa.c` (1d-fpga.md phase A.4).
- `VERSION` stays `0x0001_0000` draft until bilkrnl agrees the RTL suite counts as the freeze gate.
- Phase B is done for iCE40 HX8K (`docs/synth-status.md`); remaining: board/pins, bus wrapper, pin-level timing, ECP5 P&R.
