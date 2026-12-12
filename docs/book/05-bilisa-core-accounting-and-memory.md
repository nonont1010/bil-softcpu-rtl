# Chapter 5: BilISA (`bilisa/2`) — RV32I Core, Retire Accounting, and Dirty-Page Zeroize

SoftISA's 8-bit accumulator ISA is ideal for tiny policy gates and minimal FPGAs, but real guest workloads—array loops, linear algebra, descriptor parsing, and compiled Rust/C kernels—need a 32-bit RISC-V ISA. **BilISA (`bilisa/2`)** delivers full **RV32I** execution extended with Crucible control instructions (`custom-3`), a matrix systolic engine (`custom-2`, Chapter 7), and hardware-computed `BKART2` attestation digests.

This chapter covers the architectural core and memory subsystem of BilISA: [`bil_bilisa_acct.sv`](../../rtl/bil_bilisa_acct.sv), [`bil_bilisa_mem.sv`](../../rtl/bil_bilisa_mem.sv), [`bil_bilisa_top.sv`](../../rtl/bil_bilisa_top.sv), and the baseline execution path of [`bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv).

---

## 5.1 `bil_bilisa_acct.sv`: Single-Cycle Retire-Time Resource Accounting

In `bil_bilisa_core.sv`, every architectural retire must atomically validate and update three budgets (`cycles`, `out_bytes`, `mem_high_water_pages`) matching `bilkrnl-core`'s `BudgetAccount` (`bil_bilisa.c`). [`rtl/bil_bilisa_acct.sv`](../../rtl/bil_bilisa_acct.sv) (129 lines) isolates this accounting logic into a dedicated sub-module whose outputs are purely **combinational** on the request side and **latched** at `posedge clk`:

1. **Architectural Cycle Tariff (`chg_cyc_i`, `chg_n_i`):**
   - Computes 64-bit saturating addition `cyc_next` (`cycles_q + chg_n_i`, clamped to `2^64 - 1` on wrap).
   - `cyc_exceed_o = (cyc_next > max_cycles_q)`.
   - Crucially, **even when `cyc_exceed_o` is true**, `cycles_q <= cyc_next` still commits (ADR-0002 / C parity: the offending cycle is billed before `BudgetExceeded` latches!).
   - Under `tariff_id = 1`, `chg_n_i = 64'd1`; under `tariff_id = 2`, `XL_SYS` operations charge `1 + S` on the exact commit edge (see Chapter 7).
2. **Output Byte Quota (`out_chg_i`, `out_n_i`):**
   - Computes 33-bit saturating addition `out_next`.
   - `out_ovf_o = (out_next > max_out_q)`. Unlike `cycles`, an overflowing write is **rejected** (`if (out_chg_i && !out_ovf_o) out_bytes_q <= out_next`), preserving `out_bytes_q` on `F_OUT_OVF`.
3. **Base-and-Bound Memory Check & High-Water Mark (`m_addr_i`, `m_len_i`, `m_note_i`):**
   - Computes `last33 = {1'b0, m_addr_i} + {1'b0, m_len_i - 32'd1}` (catching 32-bit wrap via `last_wrap = last33[32]`), `page_a = m_addr_i[27:12]`, `page_b = last_addr[27:12]`, and 34-bit `end_excl <= mem_bytes_o`.
   - `mem_ok_o = !last_wrap && ok_a && ok_b && in_bounds`.
   - **Subtle C-parity detail (`hw_q`):** `hw_q` updates on `m_note_i && !last_wrap` using `hw_a` (first page touched if `ok_a`) and `hw_next` (end page if `ok_a && ok_b`). That means if a multi-byte access starts in a valid page and crosses *past* the arena boundary on its last byte, `hw_q` still records the valid start page (`ok_a`) before `F_MEM_OOB` fires!

---

## 5.2 `bil_bilisa_mem.sv`: 4-Bank Byte-Striped Guest RAM & Dirty Pages

Guest RAM in BilISA ([`rtl/bil_bilisa_mem.sv`](../../rtl/bil_bilisa_mem.sv), 160 lines) uses the **same 4-bank synchronous-read trick** as SoftISA's output buffer—scaled up to `MAX_PAGES × 4096` bytes (`1..256` pages) and given **four independent synchronous read ports**:
- `if_addr_i -> if_data_o` (instruction fetch, 4-byte unaligned rotation/carry),
- `rd_addr_i -> rd_data_o` (data load / `bil.out_buf` / `XL_*` ingest, 4-byte unaligned rotation/carry),
- `ver_addr_i -> ver_data_o` (zeroize readback verification, 1-byte lane select),
- `dbg_addr_i -> dbg_data_o` (testbench state-digest readout, 1-byte lane select).

On the write side (`posedge clk`), each bank `b ∈ {0, 1, 2, 3}` has a priority mux:
1. `c_hit` (dispose clear `clr_we_i` writes `8'h00`), else
2. `l_hit` (image load `ld_we_i` writes `ld_data_i`), else
3. `w_hit` (core store `wr_en_i` with 4-bit byte-enable `wr_be_i`, rotated across banks via `2'(wr_addr_i[1:0] + 2'(i)) == 2'(b)` so unaligned `SH` / `SW` writes work in 1 clock).

### Dirty-Page Tracking (`dirty_q`)
To avoid scrubbing megabytes of untouched guest RAM on `zeroize_i`, `bil_bilisa_mem` maintains a `MAX_PAGES`-bit register `dirty_q`:
- Any store (`wr_en_i`) sets `dirty_q[page_of(wr_addr_i + i)]` for every active byte-enable lane `wr_be_i[i]`.
- Any image byte load (`ld_we_i`) sets `dirty_q[page_of(ld_addr_i)]`.
- `dirty_clr_page_i` clears a single page bit once scrubbed; `dirty_clr_all_i` clears the full bitmap after verification or clean `BEGIN`.

---

## 5.3 `bil_bilisa_top.sv`: Lifecycle, `BKART2` Framing, and Dirty-Page Zeroize

[`rtl/bil_bilisa_top.sv`](../../rtl/bil_bilisa_top.sv) (602 lines) orchestrates the full chamber lifecycle via a 19-state controller (`tst_e`):

```mermaid
flowchart LR
    IDLE["T_IDLE"] -->|"begin_i (valid)"| CLEAR["T_CLEAR\n(zero RAM + outb)"]
    CLEAR --> LOAD["T_LOAD\n(stream code -> RAM + SHA)"]
    LOAD -->|"commit_i (valid)"| COMMIT["T_COMMIT -> T_CFIN\n(code_digest_q)"]
    COMMIT --> LOADED["T_LOADED"]
    LOADED -->|"run_i"| RUN["T_RUN\n(u_core active)"]
    RUN -->|"core_done"| O_HASH["T_OINIT..T_OFIN\n(out_digest_q)"]
    O_HASH --> A_HASH["T_AINIT..T_AFIN\n(BKART2 artifact_digest_q)"]
    A_HASH --> DONE["T_DONE"]
    IDLE & LOAD & LOADED & DONE -->|"zeroize_i"| Z_CLR["T_CLEAR (dirty pages + outb)"]
    Z_CLR --> VCHK["T_VREQ / T_VCHK\n(readback == 0?)"]
    VCHK -->|"all zero"| IDLE["T_IDLE (zero_verified_o=1)"]
```

### `BKART2` Attestation Framing (`T_AINIT..T_AFIN`)
Once `u_core` finishes (`core_done`) and `T_OFIN` latches `out_digest_q`, `bil_bilisa_top` reuses `u_sha` a third time to compute `artifact_digest_q` over the exact `BKART2` framing:
- **30-byte header (`hdr_byte`):** `"BKART2"`, `isa_id=2`, `isa_version=2`, `tariff_q` (u16 LE), `art_fault` (u16 LE, `0` unless `core_exit == 2`), `core_exit` (u8), `core_cycles` (u64 LE), `core_out_len` (u32 LE);
- **Payload & Digests:** raw `outb[0 .. out_len-1]`, followed by big-endian 32-byte `code_digest_q` and `out_digest_q`.

### Hardening Dirty-Page Zeroize Across `BEGIN` and `ZEROIZE`
Notice two critical security fixes visible in `bil_bilisa_top.sv`:
1. **`dirty_extent(dirty_bits)`:** If a previous run touched page 3 and a new `BEGIN` asks for only 1 page (or fails validation), `zmem_q` takes `max32(..., dirty_extent(dirty_bits))` (clamped to `MEM_BYTES`), ensuring older dirty pages can never survive a smaller `BEGIN` or a rejected `BEGIN`!
2. **`remain == '0` check (not `np == 8'hFF`):** At `MAX_PAGES = 256`, page index `255` equals `8'hFF`, which previously collided with the `"none"` sentinel of `lowest_dirty`. Checking `remain == '0` prevents skipping page 255 during zeroize.
3. **Full Readback Verify (`T_VREQ` / `T_VCHK`):** After clearing dirty pages and `outb`, `bil_bilisa_top` reads back `0 .. zmem_q - 1` from `u_mem` (`ver_data`) and `0 .. OUT_DEPTH - 1` from `outb`, asserting `zero_verified_o = 1` only if every single byte reads `8'h00`.

---

## 5.4 `bil_bilisa_core.sv` (Baseline `PIPE_SCALAR=0`): Strict Decode & `custom-3`

In its default `PIPE_SCALAR=0` mode, [`rtl/bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv) executes one instruction per `C_IF -> C_EX` cycle (plus `C_LD` for loads, `C_COPY` for `bil.out_buf`, and `C_XL_*` for `XL_SYS`):
- **Strict Decode:** Every undefined opcode, reserved `funct3`/`funct7`, or `custom-1` (`0x2B`) traps `F_ILLEGAL` (`8`) with `fault_payload_o = insn`. `ECALL` traps `F_ENV_CALL` (`7`); `EBREAK` exits cleanly (`exit_kind_o = 0`, `Halt`).
- **ADR-0002 Check Order (`C_EX`):**
  1. `cyc_would_exceed(1)` → `BudgetExceeded` (`exit_kind_o = 1`)
  2. `caps_q < CAP_COMPUTE` → `F_MISSING_CAP` (`5`)
  3. `pc_bad` (`pc_q[1:0] != 0` or `pc_q + 4 > mem_bytes_o`) → `F_PC_OOB` (`2`)
  4. Instruction decode, capability/bounds checks, and surcharge checks (`chg_n = 1 + S` for `XL_SYS`).
- **`custom-3` (`OP_CUSTOM3 = 7'h7b`) Crucible Control:**
  - `funct7 = 1` (`bil.weaken`): `rs1` must be `0`; sets `caps_q <= {3'b0, rs2}` if `rs2 <= CAP_IO_OUT && rs2 <= caps_q`, else faults `F_MISSING_CAP` (forward-only ratchet).
  - `funct7 = 2` (`bil.out`): checks `caps_q >= CAP_IO_OUT` and `max_out`, emits `a[7:0]` (`x[rs1][7:0]`) to `out_wdata_o`.
  - `funct7 = 3` (`bil.out_buf`): checks `caps_q >= CAP_IO_OUT`, validates `out_ovf` and `mem_ok` for `(base = a, len = b)`, then streams `b` bytes in `C_COPY` (zero architectural extra cycles; wall-clock only).

Because `C_IF` takes 2 clocks (present `pc_q`, latch `if_data_i` into `insn_q`) and `C_EX` takes 1 clock (plus `C_LD` for loads), baseline scalar instructions spend **3–4 wall clocks per retire**. Chapter 6 shows how `PIPE_SCALAR=1` cuts that down toward **~1.24 clocks per retire** without adding a single bit of speculation.

---

*← [Chapter 4](04-softisa-device-and-banked-memory.md) | [Index](README.md) | [Chapter 6: Pipelining Without Speculation — The Phase 3 `PIPE_SCALAR=1` Core →](06-phase3-non-speculative-pipeline.md)*
