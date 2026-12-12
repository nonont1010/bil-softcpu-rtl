# Appendix: Hardware & RTL Glossary + Command Cheat Sheet

---

## A.1 Hardware, RTL & Verification Glossary

| Term | Definition |
| :--- | :--- |
| **ADR-0002 (Architectural Time)** | `bilkrnl` architectural rule decoupling cryptographic `cycles` (the deterministic instruction tariff sealed into `BKART2`) from physical wall-clock `clk` cycles. |
| **`always_comb`** | SystemVerilog combinational logic block; re-evaluates continuously whenever inputs change. Uses blocking `=` and must assign all outputs on every path to avoid inferred latches. |
| **`always_ff`** | SystemVerilog sequential block triggered on clock/reset edges (`@(posedge clk or negedge rst_n)`). Uses non-blocking `<=` to model flip-flop registers. |
| **Base-and-Bound** | Simple hardware memory protection checking `addr + len <= mem_bytes` without page tables, MMUs, or TLBs (`bil_bilisa_acct.sv`). |
| **`BKART2`** | BilISA binary attestation framing (`30`-byte header + `out` + `code_digest` + `out_digest`), hashed by `bil_sha256` inside `bil_bilisa_top.sv`. |
| **Blocking Assignment (`=`)** | Immediate assignment used inside `always_comb`; updates local wires top-to-bottom within the same clock cycle. |
| **BRAM (Block RAM)** | Dedicated hard SRAM macros on an FPGA (`SB_RAM40_4K` on iCE40, `DP16KD` on ECP5). Requires 1-cycle synchronous reads but avoids burning thousands of LUTs/flip-flops. |
| **Burch–Dill Refinement** | Formal proof technique relating a pipelined implementation `stepImpl` to an atomic ISA spec `specStep` via a state-flushing abstraction `flush(s)` (`PipelinedCoreBurchDill.lean`). |
| **Capability Ratchet** | Forward-only permission register (`caps_q`) that can only be weakened (`bil.weaken`), never elevated. |
| **`chparam`** | Yosys synthesis command overriding module `parameter` values (e.g., `MAX_PAGES`, `XL_BRAM`, `PIPE_SCALAR`) after elaboration. |
| **Combinational Logic** | Memoryless digital circuits (gates, muxes, adders, comparators) whose outputs depend strictly on current inputs. |
| **Critical Path** | The slowest combinational delay path between any two flip-flops, setting the chip's maximum clock frequency (`Fmax`). |
| **DPI / C-Oracle Lockstep** | Co-simulation mode (`make -C sim bilisa-dpi*`) linking `bilkrnl`'s unmodified `bil_bilisa.c` and comparing every retired instruction against RTL (`retire_o`). |
| **`Fmax`** | Maximum clock frequency (`1 / T_clk_min`) at which all flip-flop setup/hold timing paths pass after Place & Route. |
| **FSM (Finite State Machine)** | Sequential circuit storing a state enum (e.g., `cst_q`, `st_q`) to sequence multi-cycle hardware protocols. |
| **Flip-Flop (D-FF)** | 1-bit edge-triggered storage element (`SB_DFF*` / `TRELLIS_FF`) capturing input `D` on `posedge clk`. Denoted by `*_q` in this repo. |
| **Gate-Level Netlist** | Post-synthesis circuit expressed solely in target FPGA primitives (`SB_LUT4`, `SB_DFF*`, `SB_CARRY`, `SB_RAM40_4K`), simulated by `parity-gate`. |
| **Inferred Latch** | Unintended level-sensitive storage created when an `always_comb` branch leaves a signal unassigned. |
| **Interlock / Stall (`load_hazard_stall`)** | Hardware freeze holding `pc_q` and `hold_insn_q` for 1 clock so a synchronous BRAM load can write back to `x_q` before a dependent consumer executes (0 ADR-0002 tariff cost). |
| **LUT4 (4-Input Lookup Table)** | Fundamental FPGA combinational logic block implementing any 4-input boolean truth table (`SB_LUT4` / `LUT4`). |
| **Non-Blocking Assignment (`<=`)** | Clocked assignment used inside `always_ff`; samples all RHS values pre-edge and updates all LHS flip-flops simultaneously at `posedge clk`. |
| **Place & Route (`nextpnr`)** | Physical FPGA backend placing netlist primitives onto chip coordinates and routing copper interconnect tracks. |
| **Ready/Valid Handshake** | Standard 2-wire flow-control protocol where data transfers on `posedge clk` iff `valid && ready`. |
| **RTL (Register-Transfer Level)** | Hardware abstraction modeling a synchronous circuit as **registers** (state) plus **combinational transfer functions** evaluated every clock cycle. |
| **Self-Modifying Code Guard (`store_hits_if`)** | Byte-interval overlap check detecting a scalar store into `[pc+4, pc+8)` and triggering a 1-cycle `C_IF` re-fetch so prefetched instructions are never stale. |
| **`sv2v`** | Tool converting SystemVerilog syntax into Verilog-2005 for Yosys. |
| **TCB (Trusted Computing Base)** | Minimal hardware/software boundary trusted for security; `bil` and Lean 4 stay strictly host-side, and ratification stays outside the RTL device. |
| **Verilator** | Open-source compiler translating SystemVerilog RTL into cycle-accurate C++ simulation executables. |
| **Weight-Stationary Systolic Array** | Matrix array (`bil_bilisa_xl_array.sv`) that latches weights into PE registers once per column block while streaming activation rows past them. |
| **Wishbone B4 Classic** | Open-source SoC bus protocol adapted by `bil_wb_slave.sv` for LiteX + VexRiscv integration. |
| **Zero-`blk_q` SHA-256** | `bil_sha256.sv` optimization packing incoming bytes directly into `win_q[0:15]`, eliminating 512 flip-flops and a 64:4 byte mux. |

---

## A.2 Command Cheat Sheet

### Verilator Simulation & Lockstep (`sim/Makefile`)
```bash
# SoftISA
make -C sim smoke                  # MMIO MAGIC/VERSION/HW_CAPS/STATUS idle probe
make -C sim parity                 # 14 vectors (RUN+STEP) + protocol checks
make -C sim parity-small           # Reduced HX8K params (MAX_PAGES=2, OUT_DEPTH=256)
make -C sim parity-all             # parity + parity-small
make -C sim parity-gate            # Gate-level sim of Yosys ice40_netlist.v
make -C sim bridge-parity          # Through registered-request bridge

# BilISA (bilisa/2)
make -C sim bilisa-smoke           # Idle probe
make -C sim bilisa-parity          # 292 cases (PIPE_SCALAR=0 baseline)
make -C sim bilisa-dpi             # + per-retire C-oracle lockstep (BILKRNL_ROOT=../bilkrnl)
make -C sim bilisa-parity-pipe     # 292 cases (PIPE_SCALAR=1 pipelined scalar core)
make -C sim bilisa-dpi-pipe        # + per-retire C-oracle lockstep (PIPE_SCALAR=1)
make -C sim bilisa-parity-pipe-bram # PIPE_SCALAR=1 + XL_BRAM=1
make -C sim bilisa-dpi-pipe-bram   # + per-retire lockstep (PIPE_SCALAR=1, XL_BRAM=1)
make -C sim bilisa-xl-sweep-bram   # 18 extra tile shapes + 12 directed cases (XL_BRAM=1)
make -C sim bilisa-bridge-parity   # Through CSR host bridge

# Wishbone / LiteX / QEMU MMIO Bridge
make -C sim wb-all                 # Wishbone adapter + SoftISA + BilISA chamber7
make -C sim litex-sim              # CPU-less LiteX SoC (requires litex)
make -C sim litex-vex-magic        # VexRiscv guest MAGIC probe
make -C sim litex-vex-chamber      # VexRiscv guest full chamber run (SoftISA + BilISA)
make -C sim mmio-server            # TCP MMIO server for QEMU <-> RTL bridge

# All-in-One Verification Runner
./sim/run-rtl-verify.sh            # Full sim + synth + Lean 4 suite
./sim/run-rtl-verify.sh --no-synth # Verilator + Lean 4 only
```

### FPGA Synthesis & Place-and-Route (`synth/Makefile`)
```bash
make -C synth                      # SoftISA: sv2v -> synth_ice40 -> nextpnr-ice40 (HX8K)
make -C synth bridge               # SoftISA registered bridge on HX8K
make -C synth bilisa               # BilISA Yosys synth_ice40 check (2x2x8 stub)
make -C synth bilisa-ecp5-bram-synth # BilISA 16x16x64 XL_BRAM=1 PIPE_SCALAR=0 (Yosys ECP5)
make -C synth bilisa-ecp5-pipe-synth # BilISA 16x16x64 XL_BRAM=1 PIPE_SCALAR=1 (Yosys ECP5)
make -C synth bilisa-ecp5-pipe     # + nextpnr-ecp5 P&R (requires nextpnr-ecp5)
make -C synth report               # Print last HX8K resource & Fmax summary
```

### Lean 4 Formal Proofs (`formal/lean/`)
```bash
cd formal/lean && lake build       # Verify all 6 Lean 4 modules (0 sorry, 17 jobs)
```

---

*← [Chapter 10](10-fpga-synthesis-place-and-route-and-roadmap.md) | [Back to Book Index](README.md)*
