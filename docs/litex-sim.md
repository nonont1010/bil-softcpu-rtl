# Wishbone / LiteX simulation wrap (SoftISA + BilISA)

Makes the MMIO / CSR face of both devices look like a slave on a guest SoC bus **in simulation**,
with no physical board.

**Claim boundary (honest):**

| Layer | Status |
|-------|--------|
| `rtl/bil_wb_slave.sv` + `bil_softcpu_wb.sv` / `bil_bilisa_wb.sv` (Wishbone classic slave) | **Verilator-proven**: SoftISA 14 vectors x (RUN+STEP), BilISA `chamber7` (14 cases), adapter protocol checks |
| `soc/litex_bil_sim.py` (CPU-less LiteX SoC, LiteX bus interconnect + decoder) | **Verilator-proven when LiteX is installed**: generated with litex 2024.12 / migen 0.10.0 (Python 3.15), same vectors replayed through the generated SoC |
| LiteX SoC with a CPU (VexRiscv etc.), BIOS, Linux, DTS, drivers | **Not built, not tested** |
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
soc.irq.add("bil_bilisa")   # CPU SoCs only; untested (the sim SoC has no CPU)
```

Each wrapper `Instance`s `bil_softcpu_wb` / `bil_bilisa_wb`, adds the RTL sources to the platform
and exposes a 32-bit `wishbone.Interface` (word addressing, 16 byte-address bits). Only the
CPU-less sim SoC path was run. A CSR-bus (`csr.bank`) mapping is deliberately not used (large
digest/debug windows; Wishbone slave is the intended attach).

## Not claimed

No CPU-driven SoC, no Linux/guest driver, no DTS, no pins/PCF, no timing, no P&R of the wrap, no
board. `litex-sim` proves protocol/decode/digest parity of the LiteX-generated SoC in Verilator only.
