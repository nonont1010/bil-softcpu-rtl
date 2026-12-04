# Wishbone / LiteX simulation wrap (SoftISA + BilISA)

Makes the MMIO / CSR face of both devices look like a slave on a guest SoC bus **in simulation**,
with no physical board.

**Claim boundary (honest):**

| Layer | Status |
|-------|--------|
| `rtl/bil_wb_slave.sv` + `bil_softcpu_wb.sv` / `bil_bilisa_wb.sv` (Wishbone classic slave) | **Verilator-proven**: SoftISA 14 vectors x (RUN+STEP), BilISA `chamber7` (14 cases), adapter protocol checks |
| `soc/litex_bil_sim.py` (CPU-less LiteX SoC, LiteX bus interconnect + decoder) | **Verilator-proven when LiteX is installed**: generated with litex 2024.12 / migen 0.10.0 (Python 3.15), same vectors replayed through the generated SoC |
| `soc/litex_bil_vex.py` + `soc/vex-magic-fw` (LiteX SoC with a **VexRiscv `minimal`** rv32i guest, ROM/SRAM, same device bases) | **Verilator-proven when LiteX + `pythondata-cpu-vexriscv` + an rv32i riscv gcc are present**: the guest reads SoftISA `MAGIC` and BilISA `MAGIC` over Wishbone and reports via a sim mailbox |
| `soc/vex-chamber-fw` on the same SoC (32 KiB ROM, 8 KiB SRAM) | **Verilator-proven, same tool needs**: the guest drives SoftISA (all 14 `tb/vectors`, RUN and STEP) and BilISA (all 24 named `tb/bilisa_vectors`, `tariff_id` 1 and 2) through BEGIN/stream/COMMIT/RUN/results/ZEROIZE and checks every golden itself (incl. guest SHA-256 of out, SoftISA artifact, BilISA BKART2 recompute); the harness re-checks the raw values the guest streamed, from the `.vec` files. Not the 256-case BilISA corpus, not the protocol/error-path cases of `parity`/`bilisa-bridge-parity` |
| BIOS, Linux, DTS, drivers, interrupts (IRQ is wired to the CPU but never enabled), UART, any board / on-silicon run | **Not built, not tested** |
| Synthesis of the Wishbone wrap, timing, pins, board | **Not done.** Bridge-only synth numbers are in `docs/bilisa-host-bridge.md`; the adapter adds ~one FF and a few gates but was not synthesized separately |
| Clock-domain crossing to a typical LiteX `sys_clk` | **Not addressed** (device Fmax ~14 MHz open-tools on ECP5-45F, `docs/bilisa-m5.md`) |

No change to `bil_softcpu_top`, `bil_bilisa_top`, either bridge, or any golden: digests, cycles and
tariff are the direct-port ones. The wrap only adds `bil_wb_slave` in front of the existing
registered-request bridges.

## Targets

```bash
make -C sim wb-adapter                   # Wishbone protocol checks (62 checks)
make -C sim wb-parity                    # SoftISA vectors (RUN+STEP) through bil_softcpu_wb
make -C sim bilisa-wb-parity BRIDGE_SUBSET=chamber7   # BilISA subset (all|named|chamber7)
make -C sim wb-all                       # wb-adapter + wb-parity + bilisa-wb-parity chamber7
make -C sim litex-sim BRIDGE_SUBSET=chamber7          # LiteX-generated SoC (needs litex)
make -C sim litex-vex-magic              # VexRiscv guest probes both MAGICs (see below)
make -C sim litex-vex-chamber            # VexRiscv guest runs both devices vs goldens (see below)
```

`wb-smoke` / `bilisa-wb-smoke` are the no-vector probes (no parity claim). `litex-sim` SKIPs
loudly (exit 0, "NO LITEX CLAIM") if `litex`/`migen` are not importable. Install user-local:

```bash
python3 -m venv .venv-litex && .venv-litex/bin/pip install litex   # no sudo
# or: make -C sim litex-sim LITEX_PYTHON=/path/to/python
```

What `litex-sim` runs: (1) `tb/litex_soc_main.cpp` — both devices live behind one interconnect at
their SoC addresses, independent state, partial-lane write -> `err`; (2) `tb/sim_main.cpp`
(SoftISA parity, `-DBIL_WB_TB`) and (3) `tb/bilisa_bridge_main.cpp` (BilISA, `-DBIL_WB_TB`) against
the generated `litex_bil_soc`, via `tb/litex/tb_*_wb_top.sv` shims (same module names/ports as
`tb/tb_*_wb_top.sv`; only one set is ever compiled). Default run also takes `BRIDGE_SUBSET`
(default `all` = full corpus, slow; `chamber7` is the quick cut used above).

## VexRiscv guest MAGIC probe (`make -C sim litex-vex-magic`)

`soc/litex_bil_vex.py` builds a LiteX `SoCCore` with VexRiscv (`minimal`: rv32i, no caches), a 4 KiB
boot ROM (firmware baked into the ROM init, reset vector `0x0`), 4 KiB SRAM (`0x1000_0000`, stack),
`bus_timeout=None`, and the same two slaves at the same bases as `litex_bil_sim.py`. SoftISA is built
with `MAX_PAGES=2`, `OUT_DEPTH=2048` (at the default `MAX_PAGES=256` a guest `BEGIN`/`ZEROIZE` would hold
the bus for >1e6 clocks; at 2 pages the chamber guest's stalls stay short). A sim-only mailbox
slave at `0x9000_0000` (`+0` RESULT, `+4` SoftISA value seen, `+8` BilISA value seen, `+C` MODE
input, `+0x10` LOG stream) is the guest's only output; there is no UART and no BIOS.

`soc/vex-magic-fw` (`crt0.S`, `main.c`, `link.ld`; rv32i/ilp32, no libc) reads `0x8000_0000` and
`0x8001_0000`, writes `RESULT = 0xBE110000 | bilisa_ok<<1 | softisa_ok` (PASS = `0xBE110003`) and spins.
`tb/litex_vex_main.cpp` does not trust the verdict alone: it also compares the raw values the guest
read with `0x314C4942` / `0x42494C32`, and runs a **negative control** (MODE=1 corrupts the guest's
SoftISA expectation; the guest must report `0xBE110002`). Typical run: PASS in ~103 clocks.

The target SKIPs (exit 0, loud "NO VEXRISCV-GUEST CLAIM") if LiteX/migen, the VexRiscv core data
(`pip install pythondata-cpu-vexriscv`) or an rv32i-capable riscv gcc is missing (`RISCV_PREFIX=` or
PATH, falling back to `~/tools/bilisa-spike/root/usr/bin`); with tools present a failure is a hard
error. Stock bilkrnl verify never requires it.

## VexRiscv guest chamber run (`make -C sim litex-vex-chamber`)

Same SoC (`--rom-size 0x8000 --sram-size 0x2000`), firmware `soc/vex-chamber-fw` (rv32i/ilp32, no
libc, link fails on any `.data`/`.bss`). `tools/gen_vex_fw_vectors.py` turns the committed `.vec`
files into a C header of images and goldens, with digests pre-packed in each device's word order
(SoftISA little-endian bytes per word, BilISA big-endian). For every vector the guest does exactly
what the host harnesses do:

- **SoftISA** (`tb/sim_main.cpp` sequence), each vector once with `RUN` and once with `STEP`
  (steps == cycles): BEGIN_LOAD, IMG_LEN, IMG_FIFO bytes, COMMIT (LOAD_ERR/STATUS), CODE_DIGEST,
  run, STATUS/EXIT_KIND/FAULT/CYCLES/MEM_HW/OUT_LEN, OUT_DATA drain, digests, then its own
  SHA-256 of the out bytes and of the enclave artifact (`exit | cycles | out_len | out | code_d |
  out_d`) against `artifact_digest`, then RESET_ZEROIZE and the zero checks.
- **BilISA** (`tb/bilisa_bridge_main.cpp` sequence): ZEROIZE (+`zero_verified`, PC 0), config,
  BEGIN, LD_DATA bytes, COMMIT, RUN to DONE, exit/fault/cycles/`tariff_o`, code/out/artifact
  digests from the device, out buffer via the debug window, then its own SHA-256 of code and out
  and the BKART2 recompute.

Each vector yields a record on the mailbox **LOG** port (`+0x10`, write-only; the harness sees a
one-clock `mbox_log_valid` pulse per word), layout in the `main.c` header comment.
`tb/litex_vex_chamber_main.cpp` parses the `.vec` files itself (not the generated header) and checks
every raw value, recomputes the out digests and both artifact formats from the values the guest
read, and requires the guest's per-record fail mask to be 0. **Negative control** (MODE=1): the
guest's expected out digest of SoftISA vector 0 and BilISA vector 0 is corrupted; exactly three
records (SoftISA 0 RUN + STEP, BilISA 0) must report only the out-digest bit and RESULT must be
`0xBE12F003`, while the raw values still match. PASS is `0xBE12C0DE`.

Typical run: ~14.4 M clocks per mode, 52 records, 605 harness checks per mode, about 2.5 min wall
clock including the Verilator build. A mutation check (one golden edited in a scratch copy of the
vector dirs passed to the harness only) fails the harness while the guest still reports PASS, i.e.
the harness does not just echo the guest.

Hazard found while bringing this up: on LiteX's default shared (ibus+dbus) interconnect, VexRiscv
`minimal` prefetches a spin loop without ever dropping ibus `CYC`, which starves a posted dbus
store forever. The firmware therefore reads the mailbox back before spinning (a dependent load
stalls the pipeline until the store lands). Any later guest that spins after an MMIO store on this
SoC needs the same discipline (or a crossbar interconnect).

## SoC memory map (sim SoC, `soc/litex_bil_sim.py`)

| Region | Base | Size | Device |
|--------|------|------|--------|
| `bil_soft` | `0x8000_0000` | 64 KiB | SoftISA (`MAGIC` `0x314C4942` "BIL1" at +0) |
| `bil_bilisa` | `0x8001_0000` | 64 KiB | BilISA (`MAGIC` `0x42494C32` "BIL2" at +0) |

Bases are an arbitrary sim choice (`docs/board-bringup.md`: a real SoC picks `mmio-base`; the guest
driver only needs `MAGIC` at `base + 0`). The only master is an external Wishbone port set
(`wb_master_*`) driven by the C++ harness; there is no CPU. The generated top also exposes
`bilisa_irq`, `bilisa_idle`, `soft_idle`.

## CSR maps

Each device occupies the low part of a 64 KiB window (14-bit word address); unmapped words read 0
and ignore writes (both bridges).

- **SoftISA**: DEVICE.md map, byte offsets `0x0000` MAGIC, `0x0004` VERSION, `0x0008` HW_CAPS,
  `0x000C` STATUS, `0x0010` CMD, `0x0014` LOAD_ERR, `0x0018` IMG_LEN, `0x001C` IMG_FIFO,
  `0x0020` EXIT_KIND, `0x0024` FAULT, `0x0028/2C` CYCLES lo/hi, `0x0030` MEM_HW, `0x0034` OUT_LEN,
  `0x0038` OUT_READ_IDX, `0x003C` OUT_DATA, `0x0040` CODE_DIGEST (8 words), `0x0060` OUT_DIGEST
  (8 words), `0x0080` ZERO_VERIFIED. Authoritative: bilkrnl `softcpu/DEVICE.md`;
  `docs/parity-status.md`.
- **BilISA**: `docs/bilisa-host-bridge.md` (MAGIC `0x00`, VERSION `0x04`, CTRL `0x08`, STATUS
  `0x0C`, ERR `0x10`, config `0x14..0x2C`, LD_DATA `0x30`, results `0x40..0x64`, digests
  `0x80/A0/C0`, debug window `0x100..0x114`).

## Wishbone adapter semantics (`rtl/bil_wb_slave.sv`)

- Wishbone B4 classic. `wb_adr` is a **word** address (LiteX convention); `host_addr = wb_adr << 2`.
- Latency >= 3 clocks per access (bridge IDLE latch, WAIT, RESP); `LD_DATA` (BilISA) may stall
  longer while SHA is busy; SoftISA `RUN`/`ZEROIZE` stall the bus until done (`docs/bus-registered-request.md`).
- `wb_ack` is a one-cycle pulse; the request is masked the cycle after `ack`/`err`, so a master
  that keeps `stb` high for back-to-back transfers (address change on the next cycle) works.
  Checked by `wb-adapter`.
- **Reads** ignore `wb_sel`. **Writes** require `wb_sel == 4'hF`; a partial-lane write is *not*
  forwarded and is terminated with `wb_err` (no side effect). Software must use 32-bit stores
  (e.g. `sw`, not `sb`, even for `LD_DATA`/`IMG_FIFO`, whose payload is `wdata[7:0]`).
- A master that aborts (drops `cyc`/`stb`) before the ack does not cancel an already latched
  request; a latched write still lands.
- `rst_n` is active low, async-assert (as the bridges). In LiteX: `i_rst_n = ~ResetSignal("sys")`.
- BilISA `irq_o` is a level (top in `DONE` or `ERR`); it drops when the top leaves that state.

### Bus timeout (important)

LiteX's `bus_timeout` default (1e6 cycles) converts a stalled access into a fake `ack` with
`dat_r = 0xFFFF_FFFF`. SoftISA at the sim size (`MAX_PAGES=256`) sweeps 1 MiB on `BEGIN_LOAD`/
`ZEROIZE`, holding the bus for >1e6 clocks; the first `litex-sim` run failed exactly this way. The
sim SoC sets `bus_timeout=None`. A real SoC should either use the synthesis size
(`MAX_PAGES=2`) or set a timeout larger than the worst-case stall, or poll STATUS from a design
that does not hold the bus (open decision, `docs/open-decisions.md`).

## How LiteX attaches (what `soc/bil_litex.py` does)

```python
from bil_litex import BilSoftISA, BilBilISA
soc.submodules.bil_soft = BilSoftISA(platform, max_pages=2, out_depth=2048)
soc.bus.add_slave("bil_soft", soc.bil_soft.bus,
                  SoCRegion(origin=0x8000_0000, size=0x1_0000, cached=False))
soc.submodules.bil_bilisa = BilBilISA(platform)
soc.bus.add_slave("bil_bilisa", soc.bil_bilisa.bus,
                  SoCRegion(origin=0x8001_0000, size=0x1_0000, cached=False))
soc.irq.add("bil_bilisa")   # CPU SoCs only; needs an EventManager (`.ev.irq`); the Vex sim SoC
                            # wires the level via a shim but never enables interrupts
```

Each wrapper `Instance`s `bil_softcpu_wb` / `bil_bilisa_wb`, adds the RTL sources to the platform
and exposes a 32-bit `wishbone.Interface` (word addressing, 16 byte-address bits). Only the
CPU-less sim SoC path and the VexRiscv MAGIC-probe SoC were run. A CSR-bus (`csr.bank`) mapping is deliberately not used (large
digest/debug windows; Wishbone slave is the intended attach).

## Not claimed

No Linux/guest driver, no BIOS, no DTS, no pins/PCF, no timing, no P&R of the wrap, no board, no
on-silicon run. `litex-sim` proves protocol/decode/digest parity of the LiteX-generated SoC in
Verilator only; `litex-vex-magic` proves only that a simulated VexRiscv rv32i guest can read both
`MAGIC` words through the LiteX interconnect; `litex-vex-chamber` proves that the same simulated
guest, as the only bus master, drives both devices to golden-identical results for the committed
named vectors.
