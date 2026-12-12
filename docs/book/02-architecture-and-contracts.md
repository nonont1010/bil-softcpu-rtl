# Chapter 2: System Architecture, Two ISAs, and the TCB Boundary

With RTL fundamentals in place, we can zoom out and look at the whole system. Why does `bil-softcpu-rtl` live in its own repository outside `bilkrnl`, why does it contain **two** distinct execution devices (**SoftISA** and **BilISA**), and how do its 16 SystemVerilog modules fit together?

---

## 2.1 The Host/Device TCB Boundary

`bil-softcpu-rtl` is an **out-of-tree hardware co-verification and FPGA implementation** of the compute devices specified in `bilkrnl` ([`CONTRACTS.md`](../../CONTRACTS.md)). Stock `bilkrnl` verification (`verify.sh`) never requires FPGA tools or Verilator; conversely, `bil-softcpu-rtl` pins exact `bilkrnl` revisions (`a3bfa6b` for SoftISA, `0d51eb0` for BilISA) and validates its RTL against the exact vectors and C reference oracles exported from those pins.

Crucially, the hardware device **never acts as the ratifying authority**:
- As recorded in [`CONTRACTS.md`](../../CONTRACTS.md): *"Ratify on device? **No** — host/chamber only."*
- The hardware chamber executes an untrusted image inside its isolated arena, computes cryptographic SHA-256 digests (`code_digest`, `out_digest`, and—for BilISA—`artifact_digest`), exposes them through read-only registers, and scrubs itself via `RESET_ZEROIZE`.
- The trusted host kernel (`bilkrnl`) checks the returned digests and exit status against its policy before ratifying the run.

This separation keeps the hardware TCB (Trusted Computing Base) minimal, deterministic, and independent of OS, hypervisor, or host policy logic.

---

## 2.2 SoftISA (`bil1`) vs. BilISA (`bilisa/2`)

The repository implements **two separate devices** under [`rtl/`](../../rtl), sharing only one building block: the streaming SHA-256 engine [`rtl/bil_sha256.sv`](../../rtl/bil_sha256.sv).

| Dimension | SoftISA (`bil1`) | BilISA (`bilisa/2`) |
| :--- | :--- | :--- |
| **Role** | Default `bilkrnl` device (ADR-0003); minimal 8-bit chamber ISA | Full 32-bit RISC-V (`RV32I`) + Crucible `custom-3` + `XL_SYS` tensor tile |
| **Magic / Version** | `0x314C4942` (`"BIL1"`), `0x0001_0000` (1C draft) | `0x42494C32` (`"BIL2"` via CSR bridge) |
| **Programmer Model** | 8-bit accumulator (`acc_q`), 32-bit PC, 16-bit data address, opcodes `0x00..0x0A`, `0xE0..0xEF` host-escape traps | 32×32-bit registers (`x0..x31`, `x0=0`), `RV32I` base + `ECALL` (`EnvCall`) + `EBREAK` (`Halt`) + `custom-3` (`bil.weaken`, `bil.out`, `bil.out_buf`) + `custom-2` (`XL_SYS` under `tariff_id=2`) |
| **Guest RAM** | Byte-wide single-port BRAM (`MAX_PAGES` × 4 KiB; default 256 pages sim, 2 pages HX8K) | 4-bank byte-striped sync-read BRAM (`bil_bilisa_mem`, `MAX_PAGES` × 4 KiB) + per-page dirty bitmap |
| **Output Buffer** | 4-bank sync-read BRAM (`OUT_DEPTH`: 4096 sim, 2048 HX8K) | Byte array (`OUT_DEPTH`: 4096 sim, 256 synth) |
| **Digests Computed in RTL** | `CODE_DIGEST` + `OUT_DIGEST` (host/TB frames artifact digest) | `code_digest_o`, `out_digest_o`, AND full 30-byte-header **`BKART2` `artifact_digest_o`** |
| **Execution Mode** | `RUN` or single-step `STEP` (`bil_softisa_core`) | `RUN` to completion (`PIPE_SCALAR=0` multi-cycle FSM or `PIPE_SCALAR=1` 3-stage pipeline) |
| **Target FPGA Fit** | Fits **Lattice iCE40 HX8K** (86% LCs, 20/32 BRAMs, 42.20 MHz) | Targets **Lattice ECP5-45F** (`bil_bilisa_fpga_top`; `16×16×64` `XL_BRAM=1` uses 21 `DP16KD` + ~13.7k `LUT4`) |
| **Verification Parity** | 14 `.vec` × (`RUN`+`STEP`) = 28 runs + `parity-small` + `parity-gate` | 24 named `.vec` + 256 corpus + 12 directed = 292 cases + per-retire C-oracle DPI lockstep (`4,991` retires) |

---

## 2.3 Complete 16-Module RTL Map

Every `.sv` file in [`rtl/`](../../rtl) falls into one of four layers: **Shared Primitives**, **SoftISA Device**, **BilISA Device**, or **Host Bus / SoC Wrappers**.

```mermaid
flowchart TD
    subgraph SHARED["Shared Cryptographic Primitive"]
        SHA["bil_sha256.sv (269 LOC)\nZero-blk_q FIPS 180-4"]
    end

    subgraph SOFT["SoftISA Device"]
        SC["bil_softisa_core.sv (346)"]
        SM["bil_softcpu_mmio.sv (531)"]
        ST["bil_softcpu_top.sv (134)"]
        SRB["bil_softcpu_req_bridge.sv (97)"]
        SWB["bil_softcpu_wb.sv (49)"]
        SWB --> WB["bil_wb_slave.sv (69)"]
        SWB --> SRB --> ST
        ST --> SC
        ST --> SM
        SM --> SHA
    end

    subgraph BIL["BilISA (bilisa/2) Device"]
        BC["bil_bilisa_core.sv (1229)\nPIPE_SCALAR=0/1"]
        BA["bil_bilisa_acct.sv (129)"]
        BM["bil_bilisa_mem.sv (160)"]
        BXA["bil_bilisa_xl_array.sv (63)"]
        BXB["bil_bilisa_xl_bram.sv (152)"]
        BT["bil_bilisa_top.sv (602)"]
        BFT["bil_bilisa_fpga_top.sv (114)"]
        BRB["bil_bilisa_req_bridge.sv (293)"]
        BWB["bil_bilisa_wb.sv (56)"]
        BWB --> WB
        BWB --> BRB --> BT
        BFT --> BT
        BT --> BC
        BT --> BM
        BT --> SHA
        BC --> BA
        BC --> BXA
        BC --> BXB
    end
```

### Module Inventory (`4,293` Lines Total)

| Module | Lines | Subsystem | Responsibility |
| :--- | :---: | :--- | :--- |
| [`bil_sha256.sv`](../../rtl/bil_sha256.sv) | 269 | Shared | Byte-streaming SHA-256 (`win_q[0:15]` only, 1 round/clock, auto-padding). |
| [`bil_softisa_core.sv`](../../rtl/bil_softisa_core.sv) | 346 | SoftISA | Multi-cycle SoftISA execution FSM (`0x00..0x0A`, `0xE0..0xEF` traps). |
| [`bil_softcpu_mmio.sv`](../../rtl/bil_softcpu_mmio.sv) | 531 | SoftISA | 64 KiB `DEVICE.md` MMIO registers, lifecycle FSM, RAM/out-buf clear & verify. |
| [`bil_softcpu_top.sv`](../../rtl/bil_softcpu_top.sv) | 134 | SoftISA | Linear RAM + 4-bank sync-read output buffer wiring core, MMIO, and SHA. |
| [`bil_softcpu_req_bridge.sv`](../../rtl/bil_softcpu_req_bridge.sv) | 97 | SoftISA Bus | Registered-request wrapper isolating combinational `req_*` paths from pins. |
| [`bil_softcpu_wb.sv`](../../rtl/bil_softcpu_wb.sv) | 49 | SoftISA Bus | Wishbone B4 classic top (`bil_wb_slave` + `bil_softcpu_req_bridge`). |
| [`bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv) | 1,229 | BilISA | RV32I + `custom-3` + `XL_SYS` core (`PIPE_SCALAR=0/1`, `XL_ARRAY`, `XL_BRAM`). |
| [`bil_bilisa_acct.sv`](../../rtl/bil_bilisa_acct.sv) | 129 | BilISA | Combinational single-cycle retire accounting (`cycles`, `out_bytes`, `hw_q`, bounds). |
| [`bil_bilisa_mem.sv`](../../rtl/bil_bilisa_mem.sv) | 160 | BilISA | 4-bank byte-striped sync-read guest RAM + per-page dirty bitmap (`dirty_o`). |
| [`bil_bilisa_xl_array.sv`](../../rtl/bil_bilisa_xl_array.sv) | 63 | BilISA | Weight-stationary `PE_R × PE_C` `int8 × int8 → i32` systolic PE block. |
| [`bil_bilisa_xl_bram.sv`](../../rtl/bil_bilisa_xl_bram.sv) | 152 | BilISA | `PE_R` A-banks + `PE_C` B-banks + `PE_R×PE_C` Acc-banks (`DP16KD` inferable). |
| [`bil_bilisa_top.sv`](../../rtl/bil_bilisa_top.sv) | 602 | BilISA | Lifecycle FSM, out buffer, time-shared SHA (`BKART2`), dirty-page zeroize + verify. |
| [`bil_bilisa_fpga_top.sv`](../../rtl/bil_bilisa_fpga_top.sv) | 114 | BilISA Synth | Pin-light FPGA P&R wrapper folding digests/debug ports into `observe_o`. |
| [`bil_bilisa_req_bridge.sv`](../../rtl/bil_bilisa_req_bridge.sv) | 293 | BilISA Bus | Registered-request CSR bridge (`0x42494C32`, `irq_o`, `idle_o`, streaming `LD_DATA`). |
| [`bil_bilisa_wb.sv`](../../rtl/bil_bilisa_wb.sv) | 56 | BilISA Bus | Wishbone B4 classic top (`bil_wb_slave` + `bil_bilisa_req_bridge`). |
| [`bil_wb_slave.sv`](../../rtl/bil_wb_slave.sv) | 69 | Shared Bus | Wishbone classic adapter enforcing full-word writes (`wb_sel == 4'hF`) and single-cycle `wb_ack`/`wb_err`. |

---

*← [Chapter 1](01-introduction-rtl-and-hardware-concepts.md) | [Index](README.md) | [Chapter 3: Streaming Hardware SHA-256 and the Zero-`blk_q` Optimization →](03-streaming-sha256-and-zero-blkq.md)*
