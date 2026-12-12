# Chapter 7: `XL_SYS` Matrix Engine — Weight-Stationary PE Array and Banked BRAM Tiles

Scalar loops cannot feed modern linear algebra or quantized neural-network inference fast enough, yet duplicating a massive systolic array inside every chamber—or exposing physical array size in cryptographic digests—would break both silicon budgets and ADR-0002 determinism.

BilISA solves this with **`XL_SYS`** (`tariff_id = 2`, `OP_CUSTOM2 = 7'h5b`): a deterministic `int8 × int8 → i32` matrix engine whose **architectural tariff** is fixed by a closed-form equation while its **physical microarchitecture** scales freely from a `2×2` FPGA PE grid to a `16×16` or `128×128` ASIC systolic tile, backed by either flip-flops (`XL_ARRAY`) or banked block RAMs (`XL_BRAM`).

---

## 7.1 `custom-2` (`XL_SYS`) Instructions & Pre-Commit Admission

Under `tariff_id = 2` (under `tariff_id = 1`, `OP_CUSTOM2` decodes as `F_ILLEGAL`), guest code orchestrates up to a `16×16×64` tile (`M ≤ 16, N ≤ 16, K ≤ 64`) using five instructions, each taking a 16-byte little-endian descriptor pointer in `rs1` (except `XL_PULSE_MAC`):

| Instruction (`funct7`) | Role | Architectural Surcharge (`chg_n = 1 + S`) |
| :--- | :--- | :--- |
| `XL_CFG_TILE` (`7'h41`) | Validates `{M, N, K, acc_width=32, fmt=1, res=0}`; clears A/B/Acc tiles | `1` (`S = 0`) |
| `XL_LOAD_ROW_A` (`7'h42`) | Streams `K` signed `int8` elements into next row `t_rows_q` of tile A | `1 + ceil(K / 4)` |
| `XL_LOAD_COL_B` (`7'h43`) | Streams `K` signed `int8` elements into next column `t_cols_q` of tile B | `1 + ceil(K / 4)` |
| `XL_PULSE_MAC` (`7'h44`) | Computes outer product for `k = t_kctr_q` across all `M × N` accumulators | `1 + ceil(M·N / 16)` (`XL_PE_LANES = 16`) |
| `XL_STORE_SLICE_C` (`7'h46`) | Writes `M × N` `int32` accumulators back to guest SRAM | `1 + ceil(M·N / 4)` |

### Pre-Commit Charge Ordering
In `bil_bilisa_core.sv` (`C_EX`), **all** sequence preconditions (`t_cfg_q`, `t_rows_q < t_m_q`, `t_kctr_q < t_k_q`), budget checks (`cyc_would_exceed(1 + S)`), and descriptor bounds (`C_XL_DESC` validating 4 words + element range `mem_ok`) complete **before** `C_XL_PULSE` or `C_XL_STORE` begins. Even on a `64`-beat `K` pulse, no mid-pulse fault can corrupt partial sums.

---

## 7.2 `bil_bilisa_xl_array.sv`: Weight-Stationary Systolic PE Block

A naive scalar tile (`XL_ARRAY=0`) instantiates `M_MAX × N_MAX` multipliers (`256` multipliers at `16×16`!), blowing past small FPGA multiplier budgets. Setting `XL_ARRAY=1` replaces that monolithic grid with a single compact **`PE_R × PE_C` weight-stationary PE array** ([`rtl/bil_bilisa_xl_array.sv`](../../rtl/bil_bilisa_xl_array.sv), default `4×4 = 16` PEs, or `2×2 = 4` DSPs on ECP5):

```mermaid
flowchart LR
    B["B Tile Slice\n(PE_C int8 weights)"] -->|"w_load_i (1 clk)"| WQ["Stationary Weight Regs\nw_q[0 .. PE_C-1]"]
    A["A Tile Slice\n(PE_R int8 activations)"] -->|"Broadcast across rows"| MAC["PE_R x PE_C Signed MACs\npsum_o = psum_i + a[r] * w_q[c]"]
    WQ --> MAC
    PI["Partial Sums In\n(psum_i)"] --> MAC
    MAC -->|"psum_o"| PO["Acc Writeback"]
```

In `C_XL_PULSE`, `bil_bilisa_core.sv` sweeps column blocks `nb = 0 .. ceil(N/PE_C)-1` outer and row blocks `mb = 0 .. ceil(M/PE_R)-1` inner:
1. For each column block `nb`, assert `xp_ld_q = 1` for 1 cycle to latch `PE_C` weights for `k = t_kctr_q` into `w_q`.
2. Sweep `mb = 0 .. MB-1`, feeding `PE_R` activations and `PE_R × PE_C` partial sums into `u_xl_array` and writing `xa_psum_o` back (masking ragged edge lanes `r >= t_m_q` or `c >= t_n_q`).

Crucially, `C_XL_PULSE` charges **zero** additional architectural cycles—it is purely wall-clock microsequencing inside the single `XL_PULSE_MAC` instruction whose `1 + ceil(M·N/16)` tariff was already billed in `C_EX`.

### Parametric Equivalence & No-Overflow Proofs (`XlArrayTiling.lean`)
[`formal/lean/RtlOptProofs/XlArrayTiling.lean`](../../formal/lean/RtlOptProofs/XlArrayTiling.lean) proves three universal theorems (`0 sorry`):
1. **No Signed `i32` Overflow (`xl_tile_no_i32_overflow`):** For any `K ≤ 64` and `int8` inputs (`-128..127`), `|∑ k < K, a[k]·b[k]| ≤ 64 × 128² = 1,048,576 = 2^20 ≪ 2^31`. Because exact wrapping 32-bit addition never overflows, partial sums commute and associate across any tiling!
2. **Parametric `(PE_R, PE_C)` Equivalence:** Sweeping `(nb, mb)` with any `PE_R ≥ 1, PE_C ≥ 1` computes the bit-exact `BitVec 32` grid of the scalar all-at-once pulse for **all** `(M, N)` including ragged edges.
3. **ADR-0002 Tariff Invariance:** `epochCycles M N K` is independent of `(PE_R, PE_C)`.

---

## 7.3 `bil_bilisa_xl_bram.sv`: Replacing 24,576 Flops with Banked `DP16KD` BRAMs

Even with `XL_ARRAY=1`, storing `t_a_q[16×64]`, `t_b_q[16×64]`, and `t_acc_q[16×16]` in flip-flops costs **24,576 flip-flops** (`1024×8 + 1024×8 + 256×32`)—forcing earlier ECP5 synthesis runs to shrink defaults down to a tiny `2×2×8` stub!

Setting **`XL_BRAM=1`** swaps those 24,576 flops for [`rtl/bil_bilisa_xl_bram.sv`](../../rtl/bil_bilisa_xl_bram.sv) (152 lines), which packs all three tiles into **`PE_R + PE_C + PE_R·PE_C` single-port synchronous-read BRAM banks**:

| Tile | Dimensions | Bank Partition | Row Formula | ECP5 `DP16KD` (`2×2` PE) |
| :--- | :---: | :--- | :--- | :---: |
| **A-BRAM** | `16×64` `int8` | `PE_R` banks (`i % PE_R`) | `(i / PE_R) * K_MAX + k` | 2 |
| **B-BRAM** | `16×64` `int8` | `PE_C` banks (`j % PE_C`) | `(j / PE_C) * K_MAX + k` | 2 |
| **Acc-BRAM** | `16×16` `i32` | `PE_R × PE_C` banks (`i % PE_R, j % PE_C`) | `(i / PE_R) * NB_MAX + (j / PE_C)` | 4 |

Why does this work in 1 BRAM cycle per block? Because every element in a `(PE_R × PE_C)` tile block `(mb, nb)` has a **distinct** `(i % PE_R, j % PE_C)` remainder, so all `PE_R` activations, `PE_C` weights, and `PE_R × PE_C` accumulators live in **physically separate BRAM banks** and can be read (in `phase_q = 0`) and written back (in `phase_q = 1`) in parallel with **zero bank conflicts**!

On `XL_CFG_TILE`, `C_XL_CLEAR` sweeps `MB_MAX × NB_MAX` rows to zero all `Acc-BRAM` banks in parallel; on `C_XL_STORE`, `xl_si_q`/`xl_sj_q` row/column counters index `Acc-BRAM` directly without needing a hardware integer divider.

[`formal/lean/RtlOptProofs/XlBramTile.lean`](../../formal/lean/RtlOptProofs/XlBramTile.lean) proves zero-aliasing injectivity for all three bank maps, parallel block-read exactness, and bit-exact 2-phase `C_XL_PULSE` commutation with `scalarPulse` (`0 sorry`). On ECP5, `bil_bilisa_fpga_top` at full architectural **`16×16×64`** with `XL_BRAM=1, PE_R=2, PE_C=2` synthesizes into **`21 DP16KD`** BRAMs (`8` XL + `13` guest RAM/out) and `13,612–13,686 LUT4`, fitting comfortably inside an `LFE5U-45F`!

---

*← [Chapter 6](06-phase3-non-speculative-pipeline.md) | [Index](README.md) | [Chapter 8: Host Buses, Wishbone, LiteX SoC, and the QEMU Bridge →](08-host-buses-wishbone-litex-and-qemu.md)*
