# Chapter 1: What Is RTL? Registers, Clocks, and Digital Hardware Foundations

If you come from software engineering—writing Rust, C, or Python—opening a `.sv` file in [`rtl/`](../../rtl) can feel like stepping into an alternate universe. There is no `main()` function, no heap allocator, no stack frame, and no thread scheduler. Instead, you see declarations like `logic [31:0] pc_q;`, blocks labeled `always_comb` and `always_ff @(posedge clk)`, and operators like `<=` sitting right next to `=`.

This chapter builds your mental model of digital hardware from the ground up. By the end of it, you will understand what **RTL** actually means, how flip-flops and logic gates turn equations into a working CPU, why FPGA memory behaves differently from C arrays, and how to read real modules in `bil-softcpu-rtl` line by line.

---

## 1.1 What "RTL" Stands For (and Why It Matters)

**RTL** stands for **Register-Transfer Level** (often casually referred to as "register transfer logic").

In software, you think in terms of **control flow**: *do step A, then step B, then loop until condition C*. In hardware, everything is physically wired together and powered on at the same time. To tame billions of transistors—or thousands of programmable logic cells on an FPGA—digital engineers work at the **Register-Transfer Level** of abstraction:

> **The RTL Mental Model:**
> A synchronous digital circuit is just two kinds of things:
> 1. **Registers** (flip-flops) that *hold state* across clock ticks.
> 2. **Combinational transfer logic** (wires and logic gates) that *computes the next values* of those registers from their current values and external inputs.

Every single clock tick, **every register in the entire chip updates simultaneously** by latching the result computed by the combinational logic sitting in front of its input pins.

```mermaid
flowchart LR
    IN["External Inputs\n(e.g., req_valid, if_data_i)"] --> COMB
    REG["Registers (State)\nFlip-Flops (*_q)\ne.g., pc_q, x_q, cst_q"] -->|"Current state (Q)"| COMB["Combinational Transfer Logic\n(always_comb / assign)\nMuxes, Adders, Decoders"]
    COMB -->|"Next state (D)"| REG
    COMB --> OUT["Outputs\n(e.g., wr_en_o, req_ready)"]
    CLK["Clock Edge\n(posedge clk)"] -->|"Captures D into Q"| REG
```

Look closely at that diagram—it is the **entire physical foundation** of `bil-softcpu-rtl`. Notice what it does *not* have:
- There is no "instruction pointer" stepping through lines of SystemVerilog. Every `assign` and `always_comb` block is a live electrical circuit continuously recomputing outputs whenever its inputs change.
- There is no "calling" another module the way a function calls a subroutine. Instantiating a module like `bil_sha256 u_sha (...)` physically stamps down a dedicated hardware unit on the silicon and connects copper wires to its ports. Both `u_sha` and `u_core` run **in parallel on every single clock cycle**.

### Naming Convention in `bil-softcpu-rtl`
To keep registers visually distinct from combinational wires, `bil-softcpu-rtl` follows a clean suffix convention throughout its RTL:
- **`*_q`**: A registered signal (a flip-flop that holds its value until the next clock edge, e.g., `pc_q`, `cst_q`, `cycles_q`, `win_q`).
- **`*_i` / `*_o`**: Module input and output ports (e.g., `clk`, `rst_n`, `if_addr_o`, `if_data_i`).
- **Unadorned / `*_w`**: Combinational wires or intermediate values computed continuously during the clock cycle (e.g., `next_pc`, `alu_v`, `wb_ld_val`, `dev_rdata_w`).

---

## 1.2 Combinational Logic vs. Sequential State

Every circuit in `bil-softcpu-rtl` is built from two fundamental primitives:

### 1. Combinational Logic (Memoryless Math)
Combinational logic has **no memory**. Its outputs depend *purely* on its current inputs, after a tiny electrical propagation delay (nanoseconds). Examples in this repository:
- **Multiplexers (Muxes)**: Selecting one of several inputs (e.g., choosing `wb_val_q` vs. `x_q[rs1]` in operand forwarding).
- **Adders & Comparators**: Computing `pc_q + 32'd4` or checking `cycles >= maxCycles`.
- **Decoders**: Inspecting `insn[6:0]` (`opcode`) to decide whether an instruction is `OP_LOAD`, `OP_OP_IMM`, or `F_ILLEGAL`.

On an **FPGA** (Field-Programmable Gate Array), combinational logic is synthesized into **LUTs (Lookup Tables)**—typically **4-input LUTs (`SB_LUT4` on Lattice iCE40, `LUT4` on Lattice ECP5)**—paired with dedicated fast **carry chains** (`SB_CARRY` / `CCU2C`) for addition and comparison. A 4-input LUT is literally a tiny 16-bit truth table in SRAM: give it any 4 boolean inputs and it looks up any 1-bit boolean function in ~1 nanosecond.

### 2. Sequential State (Flip-Flops)
A **D flip-flop** (`SB_DFF*` on iCE40, `TRELLIS_FF` on ECP5) is a 1-bit memory element with a data input `D`, an output `Q`, and a clock input `clk`.
- Between clock edges, changes on `D` do **not** change `Q`.
- At the **rising edge of the clock** (`posedge clk`), `Q` snapshots `D` and holds that value steady for the entire next clock cycle.

In SystemVerilog, sequential flip-flops are written inside `always_ff`:

```systemverilog
always_ff @(posedge clk or negedge rst_n) begin
  if (!rst_n) done_q <= 1'b0;
  else        done_q <= wb_ack | wb_err;
end
```

That snippet (taken straight from [`rtl/bil_wb_slave.sv`](../../rtl/bil_wb_slave.sv)) describes **one single D flip-flop** named `done_q`:
- `negedge rst_n` is an **active-low asynchronous reset**: whenever `rst_n` drops to `0`, `done_q` immediately resets to `0` so the chip powers up in a known clean state.
- Otherwise, on every rising edge of `clk`, `done_q` captures `wb_ack | wb_err`.

---

## 1.3 Blocking (`=`) vs. Non-Blocking (`<=`) and the Inferred Latch

One of the fastest ways for a software programmer to write a subtle RTL bug is mixing up `=` and `<=` in SystemVerilog. Fortunately, the rule is simple:

| Block Type | Purpose | Assignment Operator | Why |
| :--- | :--- | :---: | :--- |
| **`always_comb`** (or `assign`) | Combinational logic (wires, muxes, adders) | **Blocking (`=`)** | Evaluates top-to-bottom within the current cycle like local temporaries. |
| **`always_ff`** | Sequential flip-flops (registers) | **Non-blocking (`<=`)** | **All RHS expressions read the *pre-edge* register values simultaneously**, and all LHS registers update *together* at the clock edge. |

### Why Non-Blocking (`<=`) Matters: Swap Without a Temp!
Consider two flip-flops `a_q` and `b_q`:
```systemverilog
always_ff @(posedge clk) begin
  a_q <= b_q;
  b_q <= a_q;
end
```
Because `<=` reads *all* right-hand sides before updating *any* left-hand side, `a_q` and `b_q` swap cleanly on the clock edge—modeling two physical flip-flops whose `Q` outputs cross-wire to each other's `D` inputs. In [`rtl/bil_sha256.sv`](../../rtl/bil_sha256.sv), the 8 SHA-256 working variables `v_q[0..7]` and 16-word window `win_q[0..15]` shift in one clock using this exact `<=` property!

### Avoiding the Dreaded Inferred Latch
In `always_comb`, every output variable **must be assigned a value on every possible execution path**. If you write:
```systemverilog
always_comb begin
  if (enable) out = in_val;
  // BUG: what is `out` when enable == 0?
end
```
Hardware cannot leave a wire "unassigned" when `enable == 0`—synthesis infers a level-sensitive **latch** to remember the old value of `out`, which breaks static timing analysis and FPGA mapping.

Look at how `bil-softcpu-rtl` prevents latches cleanly in [`rtl/bil_bilisa_core.sv`](../../rtl/bil_bilisa_core.sv): the very first lines of `always_comb` assign safe default values (`1'b0`, `32'h0`) to **every** combinational control signal before any `if` or `unique case` runs!

---

## 1.4 Clocks, Setup/Hold Time, Critical Path, and Fmax

Software developers talk about throughput in instructions per second or latency in microseconds. Hardware engineers talk about **clock period ($T_{\text{clk}}$)** and **maximum clock frequency ($F_{\max}$)**.

Between two rising clock edges separated by $T_{\text{clk}}$ nanoseconds, signals launched from source flip-flops must race through combinational logic (`always_comb`) and arrive at the destination flip-flops' `D` pins **before** the next clock edge:

```text
  T_clk  >=  T_clk_to_Q  +  T_comb_max  +  T_setup
```

- **$T_{\text{clk-to-Q}}$**: Time after a rising edge before the source flip-flop's `Q` stabilizes.
- **$T_{\text{comb}}$**: Propagation delay through LUTs, carry chains, and routing wires.
- **$T_{\text{setup}}$**: Minimum time before the *next* rising edge that `D` must remain stable so the destination flip-flop captures it reliably (alongside **$T_{\text{hold}}$**, how long `D` must stay stable *after* the edge).

The **critical path** is the slowest combinational chain between any two flip-flops in the entire design. Its delay determines **$F_{\max} = 1 / T_{\text{clk,min}}$**.

### Real Numbers from `bil-softcpu-rtl`
- On the Lattice iCE40 HX8K FPGA (`make -C synth`), SoftISA's post-route critical path yields **$F_{\max} = 42.20\text{ MHz}$** ($T_{\text{clk,min}} \approx 23.7\text{ ns}$), easily passing its `12.00 MHz` oscillator target.
- On the Lattice ECP5-45F FPGA (`docs/bilisa-m5.md`), BilISA's deeper SHA-256 + multiport RAM + tile logic reaches **$F_{\max} = 14.29\text{ MHz}$** (passing its `12.00 MHz` goal).

This also explains why **Phase 3 (`PIPE_SCALAR=1`) refuses to bypass loaded memory data (`rd_data_i`) directly into the ALU**: if a synchronous Block RAM read fed straight into the 32-bit adder and branch comparator in one clock cycle, that RAM-to-ALU chain would crush $F_{\max}$. Instead, `bil_bilisa_core.sv` inserts a clean 1-cycle **load-use interlock** (`load_hazard_stall`), letting the BRAM output settle into `x_q` at the WB edge before the ALU ever consumes it!

---

## 1.5 Finite State Machines (FSMs) and Ready/Valid Handshakes

How does a circuit perform a multi-step algorithm—like fetching an instruction, reading a 16-byte tensor descriptor, or hashing a message—when everything runs in parallel? Using a **Finite State Machine (FSM)**.

An FSM stores a small enumerated state register (e.g., `cst_q` in `bil_bilisa_core.sv` or `st_q` in `bil_sha256.sv`). Each cycle, `always_comb` inspects `cst_q` and the inputs to decide what outputs to assert *now*, and `always_ff` updates `cst_q` to the next state at `posedge clk`.

### The Ready/Valid Handshake
When two independent hardware blocks talk—for example, `bil_bilisa_top` streaming image bytes into `bil_sha256`, or a host bus talking to `bil_softcpu_req_bridge`—neither side can assume the other is always ready. They synchronize using a **2-wire handshake**:
- **Sender drives `valid`** (`ld_valid_i`, `data_valid_i`, `req_valid`, `host_valid`) along with the payload (`data_i`).
- **Receiver drives `ready`** (`ld_ready_o`, `ready_o`, `req_ready`, `host_ready`).
- **Rule of transfer:** A beat transfers **if and only if `valid && ready` are both `1` on the same rising clock edge**. If `valid == 1` and `ready == 0`, the sender **must hold `data` stable** until `ready` rises.

Look at how clean and unambiguous that is in [`rtl/bil_sha256.sv`](../../rtl/bil_sha256.sv):
- `ready_o = (st_q == S_IDLE);`
- When 64 bytes fill a block, `st_q` transitions to `S_COMP` for 65 clocks (`64` rounds + `1` fold), dropping `ready_o` to `0`.
- The producer automatically pauses until `st_q` returns to `S_IDLE` and `ready_o` goes back to `1`.

---

## 1.6 Memory in Hardware: Flip-Flop Arrays vs. Block RAM (BRAM)

In C, `uint8_t buf[4096];` is trivial. In hardware, *how* you access an array completely changes what silicon gets built:

| Access Pattern | What Synthesis Builds | Cost on FPGA |
| :--- | :--- | :--- |
| **Asynchronous (combinational) read**, or reading many arbitrary elements in 1 cycle (`always_comb` indexing) | **Flip-flop registers + huge mux trees** | Catastrophic! On iCE40 HX8K, a 256-byte async-read output buffer alone cost **6,135 LUT4s + 2,048 flip-flops** (80% of the entire chip!). At `16×16×64`, `XL_SYS` tile arrays cost **~24,576 flip-flops**. |
| **1-cycle synchronous read**, 1 read + 1 write per clock (`always_ff @(posedge clk)`) | **Hard Block RAM (`SB_RAM40_4K` on iCE40, `DP16KD` on ECP5)** | Almost **zero** LUTs or flip-flops! On iCE40 HX8K, `20 SB_RAM40_4K` blocks store 8 KiB of RAM + 2 KiB of output buffer using dedicated silicon SRAM macros. |

### The Catch with Synchronous BRAM (and How Banking Solves It)
A synchronous-read BRAM only returns data **one clock cycle after** you present the address (`rd_addr` at cycle $T$ → `rd_data` valid at cycle $T+1$), and each BRAM port can only read **one row per clock**.

What if you need to read an **unaligned 4-byte word** starting at byte address `3` (bytes `3, 4, 5, 6`) in a single BRAM cycle?
A naive byte-wide BRAM would need **4 separate clock cycles**. Instead, `bil-softcpu-rtl` stripes memory across **4 independent byte banks** (`bank = addr % 4`, `row = addr / 4`):
- Byte `3` is in bank `3`, row `0`.
- Bytes `4, 5, 6` are in banks `0, 1, 2`, row **`1`** (`row + (b < addr[1:0])`)!
- Presenting `row + carry` to all 4 banks simultaneously returns all 4 bytes on the next clock, and a tiny 4-byte cyclic barrel-rotate (`ob_rd_q[(rot + i) % 4]`) aligns them into little-endian order!

You will see this exact **4-bank synchronous-read rotation/carry trick** in both SoftISA's output buffer (`bil_softcpu_top.sv`, Chapter 4) and BilISA's guest RAM (`bil_bilisa_mem.sv`, Chapter 5)—and replicated across `(PE_R, PE_C)` banks in `bil_bilisa_xl_bram.sv` (Chapter 7)!

---

## 1.7 The Open-Source Hardware & Formal Verification Toolchain

Software engineers run `cargo test` or `gcc` and execute a binary on their CPU. Hardware engineers run a multi-stage pipeline because a `.sv` file must be simulated, lowered, mapped to physical gates, routed on an FPGA grid, and proved mathematically:

```mermaid
flowchart LR
    SV["SystemVerilog RTL\n(rtl/*.sv)"] -->|"Verilator --cc --exe"| SIM["Cycle-Accurate C++ Sim\n(parity, bilisa-parity, bilisa-dpi)"]
    SV -->|"sv2v"| V["Plain Verilog 2005\n(synth/build/*.v)"]
    V -->|"Yosys (synth_ice40 / synth_ecp5)\n+ check -assert"| JSON["Gate-Level Netlist\n(ice40.json / ecp5.json)"]
    JSON -->|"write_verilog"| GATE["ice40_netlist.v\n+ cells_sim.v"]
    GATE -->|"Verilator (-DBIL_NETLIST)"| GSIM["Gate-Level Parity Sim\n(make -C sim parity-gate)"]
    JSON -->|"nextpnr-ice40 / nextpnr-ecp5"| PNR["Placed & Routed Design\n(LC/LUT/BRAM + Fmax)"]
    SV -.->|"Formal specs & invariants"| LEAN["Lean 4 Proofs\n(formal/lean, lake build)"]
```

1. **Verilator**: Compiles SystemVerilog directly into fast, cycle-accurate C++ (`Vbil_bilisa_top`), which `tb/sim_main.cpp` and `tb/bilisa_main.cpp` drive clock-by-clock (`clk = 0; eval(); clk = 1; eval();`). With `-DBIL_LOCKSTEP`, Verilator even links the unmodified `bilkrnl` C emulator (`bil_bilisa.c`) and compares every single retired instruction!
2. **`sv2v`**: Translates modern SystemVerilog (`enum`, `unique case`, unpacked array parameters) into plain Verilog-2005 for Yosys.
3. **Yosys**: Performs logic synthesis, infers `SB_RAM40_4K` / `DP16KD` BRAMs, runs `check -assert` (failing on combinational loops, multi-drivers, or undriven wires), and emits gate-level Verilog (`ice40_netlist.v`) for `parity-gate`.
4. **`nextpnr`**: Places every LUT, flip-flop, and BRAM onto real FPGA coordinates and routes physical wires to report true post-route `Fmax`.
5. **Lean 4**: Machine-checks universal mathematical proofs (`∀ M, N, K`, `∀ n` clock ticks, `∀` 64-byte blocks) with a tiny trusted kernel—eliminating entire classes of edge-case bugs *before* or *alongside* RTL edits.

---

## 1.8 Architectural Time vs. Wall-Clock Time (ADR-0002) & Crucible

To understand why `bil-softcpu-rtl` is built the way it is, you need to grasp two architectural pillars from `bilkrnl`:

1. **Architectural Time ≠ Wall-Clock Time (ADR-0002):**
   Every execution inside a BilISA or SoftISA chamber produces a cryptographic attestation digest (`BKART2` for BilISA) sealing `code_digest`, `out_digest`, and `cycles`. If `cycles` depended on physical microarchitecture (whether a BRAM took 1 or 2 clocks, whether `XL_SYS` used a `2×2` FPGA PE array or a `16×16` ASIC array, or whether the scalar core was pipelined or multi-cycle), then **two different hardware implementations of the same program would produce different attestation hashes!**
   Therefore, `cycles` is a **pure architectural tariff** determined strictly by the retired instruction stream and visible descriptor shapes—completely decoupled from wall-clock cycles (`clk` edges). Speeding up the core with `PIPE_SCALAR=1` or shrinking area with `XL_BRAM=1` changes *wall-clock time*, never `cycles` or digests.

2. **Crucible Blast-Chamber Isolation:**
   A Crucible chamber assumes the guest binary is **untrusted**:
   - **Zero Speculation:** No branch predictors, no BTB, no out-of-order execution, no data caches, no TLBs—eliminating Spectre/Meltdown-style speculative leaks inside the chamber.
   - **Base-and-Bound Arena:** Guest addresses are checked every access against `max_pages × 4096`.
   - **Forward-Only Capability Ratchet:** Capabilities (`Compute`, `IoOutBounded`) can only be *weakened* (`bil.weaken`), never strengthened.
   - **Mandatory Dispose-Before-Reuse:** Before a new tenant can enter, `RESET_ZEROIZE` must scrub guest RAM, output buffer, registers, tile state, and pipeline latches, and verify the clear (`zero_verified_o`).

---

## 1.9 Guided RTL Walk-Through: Two Real Modules

Let's read two short, real modules from [`rtl/`](../../rtl) from top to bottom so every concept from this chapter clicks into place.

### Example A: `rtl/bil_wb_slave.sv` (69 Lines — Combinational + 1 Flip-Flop)
Read [`rtl/bil_wb_slave.sv`](../../rtl/bil_wb_slave.sv) lines 25–69:
- **Parameters (`#(parameter int ADR_W = 14)`)**: Compile-time constants configuring port widths (`14` word-address bits = `2^14` 32-bit words = `64 KiB`).
- **Combinational decoding (`wire`)**:
  ```systemverilog
  logic done_q;
  wire  strobe  = wb_cyc & wb_stb & ~done_q;
  wire  bad_wr  = strobe & wb_we & (wb_sel != 4'hF);
  wire  to_dev  = strobe & ~bad_wr;
  ```
  Notice there is no clock here—`strobe`, `bad_wr`, and `to_dev` are pure combinational gates! A partial-lane write (`wb_sel != 4'hF`) immediately asserts `wb_err` without forwarding `host_valid` to the device.
- **Sequential single-cycle guard (`always_ff`)**:
  ```systemverilog
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) done_q <= 1'b0;
    else        done_q <= wb_ack | wb_err;
  end
  ```
  When `wb_ack` or `wb_err` pulses high for one clock, `done_q` latches `1` on the rising edge, suppressing `strobe` on the next clock so back-to-back Wishbone masters cannot accidentally double-trigger the same request.

### Example B: `rtl/bil_bilisa_xl_array.sv` (63 Lines — Weight-Stationary MAC Grid)
Read [`rtl/bil_bilisa_xl_array.sv`](../../rtl/bil_bilisa_xl_array.sv) lines 27–63:
- **Registered weights (`w_q`)**:
  ```systemverilog
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        w_q <= '0;
    else if (w_load_i) w_q <= w_i;
  end
  ```
  On any clock edge where `w_load_i` is high, one `int8` weight per PE column is latched into `w_q` and held stationary while multiple activation blocks stream past.
- **Parallel 2D MAC array (`always_comb` with `for` loops)**:
  ```systemverilog
  always_comb begin
    for (int r = 0; r < PE_R; r++) begin
      for (int c = 0; c < PE_C; c++) begin
        psum_o[(r*PE_C + c)*32 +: 32] =
            psum_i[(r*PE_C + c)*32 +: 32] +
            (32'($signed(a_i[r*8 +: 8])) * 32'($signed(w_q[c*8 +: 8])));
      end
    end
  end
  ```
  Wait—in software, a nested `for` loop executes sequentially (`r=0,c=0`, then `r=0,c=1`, ...). **In RTL `always_comb`, a statically bounded `for` loop unrolls in space, not time!** It stamps down `PE_R × PE_C` physical signed multipliers (`8×8 → 32`) and `PE_R × PE_C` 32-bit adders that all execute **simultaneously in a single clock cycle**!

That single insight—*loops in hardware unroll across silicon area rather than looping in time*—is the key to reading the rest of this repository.

---

*Next: [Chapter 2 — System Architecture, Two ISAs, and the TCB Boundary →](02-architecture-and-contracts.md)*
