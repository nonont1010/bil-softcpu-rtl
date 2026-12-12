# Chapter 4: The SoftISA Device — Core FSM, MMIO Controller, and 4-Bank Output Buffer

SoftISA is the repository's production-default device targeting `bilkrnl`'s `softcpu/DEVICE.md` (1C draft) and `softcpu/qemu/bil_isa.c`. It proves that a verifiable, attested compute sandbox with streaming SHA-256 and hardware zeroization can fit inside a modest 7,680-LC lattice FPGA (`iCE40 HX8K`) with room to spare.

This chapter walks through the three modules forming the SoftISA device: [`bil_softisa_core.sv`](../../rtl/bil_softisa_core.sv), [`bil_softcpu_mmio.sv`](../../rtl/bil_softcpu_mmio.sv), and [`bil_softcpu_top.sv`](../../rtl/bil_softcpu_top.sv).

---

## 4.1 `bil_softisa_core.sv`: The 8-Bit Accumulator Execution Engine

SoftISA (`bilisa/1` / `bil1`) is intentionally minimal: an **8-bit accumulator** (`acc_q`), a **32-bit program counter** (`pc_q`), a **16-bit data address register** (`addr_q`), an **8-bit capability register** (`caps_q`), and a single-byte-wide synchronous memory interface (`mem_addr_o` / `mem_rdata_i`).

### Normative Charge-Before-Execute Order
In [`rtl/bil_softisa_core.sv`](../../rtl/bil_softisa_core.sv), every instruction starts in `S_READY` (triggered by `step_i` for single-stepping or `run_i` for continuous execution) and follows a strict sequence matching `bil_vm_step` in `bil_isa.c`:

1. **`S_CHARGE` (Tariff First):** Check `cycles_q + 1 > max_cycles_q` (saturating at `2^64 - 1`). Even on overflow, `cycles_q` increments to `cyc_next` before latching `exit_kind_q = 1` (`BudgetExceeded`) and transitioning to `S_DONE`.
2. **Capability Gate:** Check `caps_q >= 8'd1` (`Compute`). If missing, fault `FK_MISSCAP` (`4`) without reading instruction memory!
3. **Code Bounds Check:** Check `pc_oob` (`pc_q >= mem_bytes`, 33-bit compare). If out of bounds, fault `FK_PC_OOB` (`1`).
4. **Fetch & Trap Decode (`S_DEC`):**
   - `mem_rdata_i` arrives 1 cycle after `mem_addr_o = pc_q[19:0]`.
   - Any opcode in `0xE0..=0xEF` immediately traps `FK_HOST_ESC` (`3`, `HostEscapeAttempt`)—guaranteeing guest code can never probe host escape vectors.
   - Supported opcodes `0x00..=0x0A`:
     - `0x00 HALT`, `0x01 NOP`, `0x02 LDI imm8`, `0x03 LD addr16`, `0x04 ST addr16`, `0x05 ADDI imm8`, `0x06 SUBI imm8`, `0x07 JMP addr16`, `0x08 JZ addr16`, `0x09 OUT`, `0x0A WEAKEN cap8`.
   - Everything else faults `FK_ILLEGAL` (`0`).

Multi-byte operands (`imm8`, little-endian `addr16`) are fetched byte-by-byte through states `S_IMM`, `S_A0`, `S_A1`, `S_EXEC`, and `S_LD`. As noted in the header comment of `bil_softisa_core.sv`, **architectural `cycles` counts retired-or-faulting instructions (1 per instruction), not clock edges**—and `max_cycles_i`, `max_out_i`, `max_pages_i` are read directly as wires from the MMIO controller's header register file (saving 112 flip-flops on HX8K).

---

## 4.2 `bil_softcpu_mmio.sv`: The 64 KiB `DEVICE.md` Lifecycle Controller

The host CPU interacts with SoftISA solely through a 32-bit word-addressed MMIO aperture (`req_valid`, `req_write`, `req_addr[15:0]`, `req_wdata`, `req_rdata`, `req_ready`):

| Offset | Register | Access | Notes |
| :---: | :--- | :---: | :--- |
| `0x0000` | `MAGIC` | RO | `0x314C_4942` (`"BIL1"` LE) |
| `0x0004` | `VERSION` | RO | `0x0001_0000` (1C draft) |
| `0x0008` | `HW_CAPS` | RO | `{min(65535, MAX_PAGES*4096), MAX_PAGES}` (`0xFFFF_0100` at 256p; `0x2000_0002` on HX8K) |
| `0x000C` | `STATUS` | RO | `0` Idle, `1` Loading, `2` Loaded, `3` Running, `4` Done, `5` Faulted, `6` Disposed |
| `0x0010` | `CMD` | WO | `1` `BEGIN_LOAD`, `2` `COMMIT_LOAD`, `3` `STEP`, `4` `RUN`, `5` `RESET_ZEROIZE` |
| `0x0014` | `LOAD_ERR` | RO | `0` OK, `1` Image, `2` VmInit, `3` Busy, `4` Len, `5` Pages |
| `0x0018` | `IMG_LEN` | RW | Expected `BIL1` image length (`32` header + `code_len`) |
| `0x001C` | `IMG_FIFO` | WO | Streams `BIL1` header (32 B regfile) + code bytes directly into RAM |
| `0x0020..0x0038` | Result Window | RO | `EXIT_KIND`, `FAULT_DETAIL`, `CYCLES_{LO,HI}`, `{8'b0, CAPS, MEM_HIGH_WATER}`, `OUT_LEN`, `OUT_READ_IDX` |
| `0x003C` | `OUT_DATA` | RO | 4-byte LE read from output buffer; auto-advances `OUT_READ_IDX` |
| `0x0040..0x007F` | `CODE_DIGEST` / `OUT_DIGEST` | RO | 8 words each (little-endian word view) |
| `0x0080` | `ZERO_VERIFIED` | RO | `1` after `RESET_ZEROIZE` passes readback verification of RAM + out buffer |

### Engine States (`eng_e`) and Bus Stall Semantics
Inside `bil_softcpu_mmio.sv`, the 17-state engine FSM (`E_IDLE`, `E_CH_*` commit hashing, `E_TAIL` zero-fill of `[code_len, pages*4096)`, `E_CORE_INIT`, `E_RUN`, `E_OH_*` out hashing, `E_Z_CLR`/`E_Z_REQ`/`E_Z_CHK` zeroize + readback verify) drives **`req_ready` low while busy**.
That simple design keeps SoftISA 100% synchronous with the QEMU C model (`bil-softcpu.c`): the host never observes half-hashed digests or partial zeroize sweeps. (When wrapping onto a shared SoC bus like Wishbone, `bil_softcpu_req_bridge.sv` turns that stall into a registered bus wait state; see Chapter 8.)

---

## 4.3 `bil_softcpu_top.sv`: Linear RAM and the 4-Bank Sync-Read Output Buffer

`bil_softcpu_top.sv` connects `u_core`, `u_mmio`, and `u_sha` to two memories:
1. **Linear Guest RAM (`mem`):** A single-port, 1-cycle synchronous read-first array of `MAX_PAGES × 4096` bytes (`grant` muxes ownership between `u_core` during `E_RUN` and `u_mmio` during `IMG_FIFO`/`E_TAIL`/`E_Z_*`). Yosys maps this cleanly to **16 `SB_RAM40_4K` BRAMs** on HX8K (`MAX_PAGES=2` = 8 KiB).
2. **4-Bank Output Buffer (`g_ob`):** Because `OUT_DATA` returns a **4-byte little-endian window** at any arbitrary byte cursor `OUT_READ_IDX`, a naive single array cannot read 4 consecutive bytes in 1 clock—forcing Yosys to synthesize the entire array out of flip-flops and LUTs (**6,135 LUT4s + 2,048 flops** for just 256 bytes!).

The solution in lines 103–132 of `bil_softcpu_top.sv` splits the buffer into **4 single-port byte banks** (`bank = addr[1:0]`, `BROWS = OUT_DEPTH / 4`):

```systemverilog
for (genvar b = 0; b < 4; b++) begin : g_ob
  logic [7:0] bank [0:BROWS-1];
  wire [BAW-1:0] row = rd_addr[AW-1:2] + BAW'(b < int'(rd_addr[1:0]));
  always_ff @(posedge clk) begin
    ob_rd_q[b] <= bank[row];
    if (ob_we && ob_waddr[1:0] == 2'(b)) bank[ob_waddr[AW-1:2]] <= ob_wdata;
  end
end
always_ff @(posedge clk) ob_rot_q <= rd_addr[1:0];
always_comb begin
  for (int i = 0; i < 4; i++)
    outb_rdata[8*i +: 8] = ob_rd_q[2'(ob_rot_q + 2'(i))];
end
```

Notice the clever trick that makes `OUT_DATA` respond with zero extra wait states: while idle, `bil_softcpu_mmio` presents the **next** value of `OUT_READ_IDX` on `outb_raddr_o`, so `outb_rdata_i` is *always* pre-fetched and ready the instant a host read arrives!

### Lean 4 Proof (`OutBufBanking.lean`)
Because mutating that tiny `b < int'(rd_addr[1:0])` carry term broke 11 protocol checks during development, [`formal/lean/RtlOptProofs/OutBufBanking.lean`](../../formal/lean/RtlOptProofs/OutBufBanking.lean) proves:
- Exact bit-vector equality via `bv_decide` for all three repository sizes (`OUT_DEPTH ∈ {256, 2048, 4096}`),
- Parametric equivalence via `omega` for **any** `BROWS ≥ 1`, and
- Write-then-read coherence across arbitrary alignments.

On HX8K (`OUT_DEPTH = 2048`), the 4 banks infer just **4 `SB_RAM40_4K` BRAMs**, cutting total SoftISA out-buffer + RAM BRAM usage to `16 + 4 = 20 / 32` BRAMs and saving over six thousand LUTs.

---

*← [Chapter 3](03-streaming-sha256-and-zero-blkq.md) | [Index](README.md) | [Chapter 5: BilISA (`bilisa/2`) — RV32I Core, Retire Accounting, and Dirty-Page Zeroize →](05-bilisa-core-accounting-and-memory.md)*
