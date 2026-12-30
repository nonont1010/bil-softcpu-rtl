# Chapter 3: Streaming Hardware SHA-256 and the Zero-`blk_q` Optimization

Cryptography often dominates the area budget of small secure co-processors, and `bil-softcpu-rtl` is no exception: [`rtl/bil_sha256.sv`](../../rtl/bil_sha256.sv) is the **only** RTL module shared between SoftISA and BilISA, and optimizing it was the decisive breakthrough that dropped iCE40 HX8K utilization from a perilous **97%** down to a comfortable **86%**.

This chapter dissects `bil_sha256.sv` and walks through a textbook case study in **proof-driven RTL optimization**—using Lean 4 (`Sha256ZeroBlk.lean`) to catch a subtle 1-cycle shift bug before writing a single line of SystemVerilog.

---

## 3.1 Streaming Byte Interface and Internal Padding

Both SoftISA and BilISA feed variable-length byte streams into `bil_sha256`:
- `code_digest` (the loaded guest binary),
- `out_digest` (the bytes written to the output buffer), and
- `artifact_digest` (BilISA's `BKART2` 30-byte header + `out` + `code_digest` + `out_digest` framing).

Because these hashes never overlap in time, each device instantiates **one** `bil_sha256` core and time-shares it across its lifecycle FSM.

### Protocol (`bil_sha256.sv`)
- `init_i`: 1-cycle synchronous reset of the hash state (`h_q[0..7] <= IV[0..7]`, `cnt_q <= 0`, `len_q <= 0`, `st_q <= S_IDLE`).
- `data_valid_i` / `data_i`: Push one byte whenever `ready_o` (`st_q == S_IDLE`) is `1`.
- `last_i`: Assert for 1 clock (with `ready_o == 1` and `data_valid_i == 0`) after the last message byte to trigger FIPS 180-4 padding (`0x80`, zero bytes, and 64-bit big-endian bit length `len_bits = {len_q[60:0], 3'b000}`).
- `done_o` / `digest_o`: `done_o` goes high in `S_DONE`; `digest_o` packs `{h_q[0], ..., h_q[7]}` with byte 0 in `[255:248]`.

```mermaid
stateDiagram-v2
    [*] --> S_IDLE : reset / init_i
    S_IDLE --> S_COMP : "data_valid_i && cnt_q == 63"
    S_IDLE --> S_PAD : "last_i (padding_q <= 1)"
    S_PAD --> S_COMP : "cnt_q == 63"
    S_COMP --> S_COMP : "rnd_q < 64 (1 round/clk)"
    S_COMP --> S_DONE : "rnd_q == 64 && lastblk_q"
    S_COMP --> S_PAD : "rnd_q == 64 && !lastblk_q && padding_q"
    S_COMP --> S_IDLE : "rnd_q == 64 && !padding_q"
```

### Padding Corner Case (`cnt_q == 55` vs. `> 55`)
In FIPS 180-4, the 8-byte big-endian bit length sits in bytes `56..63` of the final 64-byte block:
- When `last_i` arrives, `S_PAD` enters with `ph_q = PH_80` (emitting `0x80`).
- If `cnt_q == 55` on that byte, `ph_q` jumps directly to `PH_LEN` (bytes `56..63`), setting `lastblk_q <= 1` when `pidx_q == 7`.
- If `cnt_q > 55` when `PH_80` or `PH_ZERO` runs, `cnt_q` reaches `63` *without* hitting `55`, so `S_COMP` compresses that block and returns to `S_PAD` (`!lastblk_q && padding_q`) to emit zeros up to byte `55` in a second final block before `PH_LEN`!

---

## 3.2 One-Round-Per-Clock Compression Datapath

Inside `S_COMP`, `bil_sha256` trades area for simplicity by running **1 compression round per clock** (64 clocks + 1 `h_q[i] <= h_q[i] + v_q[i]` fold clock per 64-byte block):
- `ss0`, `ss1`, `bs0`, `bs1`, `chv`, `majv`, `t1`, `t2` are pure combinational wires (`assign`).
- Only one 32-bit `K[rnd_q[5:0]]` constant is looked up per cycle.
- On every `rnd_q < 64` clock edge:
  - The 8 working registers `v_q[0..7]` advance through the FIPS 180-4 recurrence (`v_q[4] <= v_q[3] + t1`, `v_q[0] <= t1 + t2`, etc.).
  - The 16-word sliding message schedule window `win_q[0..15]` shifts left (`win_q[i] <= win_q[i+1]`) and pushes `wt` into `win_q[15]`.

---

## 3.3 Case Study: Eliminating `blk_q[0:63]`

### The Baseline Area Problem
In the original `bil_sha256.sv`, bytes ingested during `S_IDLE` and `S_PAD` were staged into a 64-byte flip-flop array `blk_q[0:63]` (`512` flip-flops), and during rounds `0..15` of `S_COMP`, a giant **64-to-4 byte multiplexer** packed `blk_q[4*r .. 4*r+3]` into `wt` while shifting it into `win_q[15]`. Together, `blk_q` + its mux + `win_q` gave `bil_sha256` **2,138 `SB_LUT4`s and ~1,620 flops**—pushing iCE40 HX8K SoftISA to **7,502 / 7,680 LCs (97%)**, leaving almost zero headroom!

### The Zero-`blk_q` Insight (and the Subtle 1-Cycle Bug Caught by Lean 4)
Notice that `win_q[0:15]` already holds `16 × 32 = 512` bits—the **exact** capacity of a 64-byte block! Why keep two 512-bit arrays?

If we pack incoming bytes directly into `win_q[15]` during `S_IDLE`/`S_PAD`, we can delete `blk_q[0:63]` completely. **However**, trying to prove this equivalence in [`formal/lean/RtlOptProofs/Sha256ZeroBlk.lean`](../../formal/lean/RtlOptProofs/Sha256ZeroBlk.lean) immediately uncovered a subtle off-by-one shift constraint:
1. If you shift `win_q[0..14] <= win_q[1..15]` at the *end* of a 4-byte word (`cnt_q % 4 == 3`), word `15` never gets shifted into position unless you perform an extra shift after byte `63`—adding a stall cycle.
2. Instead, shift **`win_q[0..14] <= win_q[1..15]` at the *start* of each 4-byte word (`cnt_q[1:0] == 2'd0`)**, loading `{24'h0, byte}` into `win_q[15]`, and on `cnt_q[1:0] != 2'd0` shift bytes left inside `win_q[15] <= {win_q[15][23:0], byte}`!
3. After byte `63`, `win_q[0..15]` holds `W[0..15]` directly with **zero extra cycles**!
4. During rounds `0..15` of `S_COMP`, `wt = win_q[0]` and `win_q` **circularly rotates** (`win_q[0..14] <= win_q[1..15]`, `win_q[15] <= win_q[0]`), so by round `16`, `win_q[0..15]` still holds `W[0..15]` cleanly for the `ss1 + win_q[9] + ss0 + win_q[0]` recurrence!

`Sha256ZeroBlk.lean` proves this equivalence bit-exactly (`BitVec 32`) for **every** 64-byte block, **every** stale initial state `win0`, and **every** round `r < 64` (`0 sorry`). Sixteen four-byte word shifts flush the previous window for hashing. For cleanup, `init_i` also clears `win_q` and the working registers immediately.

### Measured Payoff on iCE40 HX8K
Once applied to `rtl/bil_sha256.sv` and verified on hardware tools (`make -C sim parity-gate` and `make -C synth`):
- **Logic Cells (`ICESTORM_LC`)**: dropped from **`7,502 / 7,680` (97%)** to **`6,610 / 7,680` (86%)** (**-892 LCs saved**!).
- **LUT4 / Flops**: dropped from `5,874` LUT4 / `~3,100` flops to **`5,525` `SB_LUT4` / `2,590` flops** (`~510` flops saved, matching the predicted `-512` `blk_q` flops!).
- **Clock Frequency (`Fmax`)**: improved slightly from `41.7 MHz` to **`42.20 MHz`**, with **`28/28` `parity-gate` runs passing** on the synthesized iCE40 netlist.

---

*← [Chapter 2](02-architecture-and-contracts.md) | [Index](README.md) | [Chapter 4: The SoftISA Device — Core FSM, MMIO Controller, and 4-Bank Output Buffer →](04-softisa-device-and-banked-memory.md)*
