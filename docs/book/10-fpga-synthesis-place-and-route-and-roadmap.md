# Chapter 10: From SystemVerilog to FPGA Silicon — Synthesis, Resource Budgets, and Roadmap

Simulation proves logical correctness; **synthesis and Place & Route (P&R)** prove a design physically fits on silicon and meets clock timing. This final chapter walks through [`synth/Makefile`](../../synth/Makefile), examines the measured iCE40 HX8K and ECP5 resource numbers, and lays out the open hardware decisions and roadmap ahead.

---

## 10.1 The Open-Source FPGA Flow (`sv2v` → `Yosys` → `nextpnr`)

[`synth/Makefile`](../../synth/Makefile) uses a fully open-source toolchain:
1. **`sv2v` (v0.0.13):** Lowers SystemVerilog (`enum`, `unique case`, unpacked array parameters, tasks) into Verilog-2005 (`synth/build/*.v`), keeping `rtl/*.sv` as the single source of truth.
2. **`yosys` (v0.71+):** Reads the lowered Verilog, applies compile-time **`chparam`** sizing (`MAX_PAGES`, `OUT_DEPTH`, `XL_M_MAX`, `XL_N_MAX`, `XL_K_MAX`, `XL_ARRAY`, `XL_BRAM`, `XL_PE_R`, `XL_PE_C`, `PIPE_SCALAR`), runs `synth_ice40 -dff` or `synth_ecp5`, and enforces **`check -assert`** (rejecting combinational loops, undriven wires, or multiple drivers).
3. **`nextpnr-ice40` / `nextpnr-ecp5`:** Maps cells onto physical FPGA tiles, routes interconnects, and reports post-route **`Fmax`** against the `12 MHz` target.

### Pin-Folding Wrapper (`bil_bilisa_fpga_top.sv`)
Bare `bil_bilisa_top.sv` exposes three 256-bit digests plus debug buses—hundreds of I/O pins that blow past FPGA package pad counts (`TRELLIS_IO`). [`rtl/bil_bilisa_fpga_top.sv`](../../rtl/bil_bilisa_fpga_top.sv) (114 lines) wraps `bil_bilisa_top` with fixed bring-up defaults and XOR-folds internal digests and status words into a single 32-bit `observe_o` bus so P&R measures real fabric utilization and timing cleanly.

---

## 10.2 Measured FPGA Resource Budgets

### 1. Lattice iCE40 HX8K (`CT256`): SoftISA (`MAX_PAGES=2`, `OUT_DEPTH=2048`)
Measured with `make -C synth` (`sv2v 0.0.13`, `Yosys 0.71+post`, `nextpnr-ice40`, `--freq 12 --seed 1`):

| Resource | Pre-`blk_q`-Opt Baseline | Current (`bil_sha256` Zero-`blk_q`) | Available on HX8K | Delta |
| :--- | :---: | :---: | :---: | :---: |
| **Logic Cells (`ICESTORM_LC`)** | 7,502 (**97%**) | **6,610 (86%)** | 7,680 | **-892 LCs (-11%)** |
| **`SB_LUT4`** | 5,874 | **5,525** | — | -349 LUT4 |
| **Flip-Flops (`SB_DFF*`)** | ~3,100 | **2,590** | — | **~-510 flops** |
| **Carry Cells (`SB_CARRY`)** | 1,468 | 1,468 | — | 0 |
| **Block RAM (`SB_RAM40_4K`)** | 20 (16 RAM + 4 out) | **20** | 32 | 0 |
| **`SB_IO` (unconstrained)** | 86 | 86 | 206 | 0 |
| **Post-Route `Fmax` (`clk`)** | 41.7 MHz | **42.20 MHz** | (12 MHz goal) | **+0.50 MHz** |

Notice that removing `blk_q` in `bil_sha256.sv` unlocked **11% LC headroom** on HX8K—enough to comfortably accommodate the registered request bridge (`bil_softcpu_req_bridge`, previously 99% at 7,617 LCs) or future bus glue!

### 2. Lattice ECP5 (`LFE5U-45F`): BilISA (`MAX_PAGES=1`, `OUT_DEPTH=256`)

| Configuration | `XL_M/N/K` | `XL_ARRAY` / `XL_BRAM` | `PIPE_SCALAR` | `LUT4` | `TRELLIS_FF` | `CCU2C` | `DP16KD` | Notes |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Legacy Synth Stub** (`docs/bilisa-m5.md`) | `2×2×8` | `0 / 0` | `0` | ~13,538 | ~6,298 | — | 13 | P&R Fmax `14.29 MHz` (CABGA381) |
| **Full Arch `XL_BRAM=1` (`2×2` PE)** | **`16×16×64`** | `1 / 1` | `0` | **13,612** | **6,151** | 1,217 | **21** | Yosys `synth_ecp5` + `check -assert` PASS |
| **Full Arch + Phase 3 Pipeline** | **`16×16×64`** | `1 / 1` | **`1`** | **13,686** | **6,181** | 1,287 | **21** | **+74 LUT4 (+0.5%), +30 FFs** vs. `PIPE_SCALAR=0` |

With `XL_BRAM=1`, BilISA jumps by **16× in matrix capacity** (`2×2×8` → full architectural `16×16×64`) while actually using **fewer** flip-flops (`6,151–6,181` vs. `~6,298`), fitting comfortably inside an `LFE5U-45F` (43.8k LUT4, 108 `DP16KD`, 72 `MULT18X18D`).

---

## 10.3 Open Decisions & Hardware Roadmap

### Open Decisions ([`docs/open-decisions.md`](../open-decisions.md))
1. **Host Bus & Fabric:** Wishbone (`bil_wb_slave.sv` + LiteX) is simulation-proven; AXI-Lite / APB wrappers and physical board target (iCE40 HX8K vs. ECP5) remain open before pinning `.pcf`/`.lpf` constraints.
2. **Wait-State vs. Poll/IRQ Contract:** Sync stall works on Wishbone/LiteX; the async Poll/IRQ protocol is proved in `BusIrqRefinement.lean` and awaits `DEVICE.md` + `VERSION` (`0x0001_0000`) freeze.
3. **Architectural RAM Ceiling:** `MAX_PAGES = 16` (64 KiB) covers all 16-bit SoftISA data addresses and `<= 64 KiB` BilISA code images; `MAX_PAGES = 2` (8 KiB) fits HX8K.

### Next Engineering Milestones
1. **ECP5 P&R Timing Closure (`make -C synth bilisa-ecp5-pipe`):** Measure post-route `Fmax` for `PIPE_SCALAR=1` + `XL_BRAM=1` on `LFE5U-45F` and inspect critical paths (candidate follow-up: 2-stage SHA round or `bil_bilisa_mem` optimization to push Fmax past `25+ MHz`).
2. **Physical FPGA Board Bring-Up:** Add real `.pcf`/`.lpf` pin constraints and run the QEMU ↔ FPGA TCP MMIO bridge against live hardware rather than Verilator.
3. **`XL_GFX` (`custom-0`) Pinned-FP32 SIMD Unit:** Port `bilkrnl`'s pinned binary32 vector operations (`gfx.dot4`, `gfx.madd4`, `gfx.pack_rgba8` with canonical quiet NaN and fixed left-fold reduction) into `bil_bilisa_core.sv`.
4. **Dual-Chamber Ping-Pong / `K`-Bank Rotating SRAM Pool:** Evolve `bil_bilisa_top.sv` toward concurrent execution + constant-window padded scrub across physically isolated SRAM banks so zeroize latency hides behind peer computation without leaking working-set footprint.

---

*← [Chapter 9](09-verification-lockstep-and-formal-proofs.md) | [Index](README.md) | [Appendix: Hardware & RTL Glossary + Command Cheat Sheet →](appendix-glossary-and-command-reference.md)*
