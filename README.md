# bil-softcpu-rtl

Out-of-tree SoftISA + MMIO RTL for [bilkrnl](https://github.com/nonont1010/bilkrnl). **Not** part of bilkrnl stock `verify.sh`.

## Contracts (source of truth in bilkrnl)

| Doc | Role |
|-----|------|
| [`docs/SOFTISA.md`](https://github.com/nonont1010/bilkrnl/blob/main/docs/SOFTISA.md) | Opcode / machine model |
| [`softcpu/DEVICE.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/DEVICE.md) | 64 KiB MMIO map, STATUS/CMD |
| [`softcpu/PARITY.md`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/PARITY.md) | Digest goldens |
| [`softcpu/qemu/bil_isa.c`](https://github.com/nonont1010/bilkrnl/blob/main/softcpu/qemu/bil_isa.c) | Reference 1C SoftISA body to port from |
| [`docs/roadmap/1d-fpga.md`](https://github.com/nonont1010/bilkrnl/blob/main/docs/roadmap/1d-fpga.md) | Milestone plan |

See [`CONTRACTS.md`](CONTRACTS.md) for the pinned bilkrnl revision, and [`docs/book/README.md`](docs/book/README.md) for the full technical book covering RTL foundations, SoftISA/BilISA architecture, `PIPE_SCALAR=1`, `XL_SYS`, and Lean 4 co-verification.

## Layout

```text
rtl/     BilISA (bilisa/2, 3A M4, separate device): bil_bilisa_{core,acct,top}; SoftISA:
         bil_sha256 + bil_softisa_core (full SoftISA step FSM) + bil_softcpu_mmio
         (DEVICE.md regs + load/run/zeroize controller) + bil_softcpu_top (RAM, out buf)
         + bil_softcpu_req_bridge (Phase C registered host bus)
tb/      Verilator C++ harness (sim_main.cpp), tb_top.sv, vectors/*.vec (PARITY);
         bilisa_main.cpp + bilisa_vectors/ (BilISA)
tools/   gen_vectors.py — builds tb/vectors from ../bilkrnl (read-only);
         gen_bilisa_vectors.py — builds tb/bilisa_vectors
sim/     Makefile + run-smoke.sh / run-parity.sh
synth/   sv2v + Yosys + nextpnr-ice40 flow (HX8K), ECP5 sizing; docs/synth-status.md
docs/    bus / board / HW_CAPS notes, PARITY status (Phase C: board-bringup.md)
```

## Run

```bash
make -C sim parity     # smoke + protocol checks + PARITY vectors (RUN and STEP)
make -C sim smoke      # MAGIC/VERSION/HW_CAPS/STATUS idle only (no PARITY claim)
./sim/run-parity.sh    # same as parity, with install hints if Verilator is missing

make -C sim parity-small   # same TB + vectors on the synth-sized device (MAX_PAGES=2, OUT_DEPTH=256)
make -C sim parity-gate    # same TB + vectors on the Yosys-synthesized iCE40 netlist (~3 min; needs sv2v + yosys)
make -C sim bridge-parity  # same TB + vectors through bil_softcpu_req_bridge (registered bus)
make -C synth              # sv2v -> Yosys -> nextpnr-ice40 (HX8K); prints LC/BRAM/Fmax report
make -C sim wb-all         # Wishbone slave wrap: adapter checks + SoftISA vectors + BilISA chamber7 (docs/litex-sim.md)
make -C sim litex-sim      # optional: LiteX-generated CPU-less SoC in Verilator (SKIPs w/o litex; sim only, no board)
make -C sim litex-vex-magic # optional: VexRiscv rv32i guest probes SoftISA+BilISA MAGIC in sim (SKIPs w/o litex/riscv gcc; no BIOS/Linux/board)
make -C sim litex-vex-chamber # optional: same guest drives BEGIN/RUN/digest/ZEROIZE on both devices vs goldens (sim only, ~3 min)
make -C synth bridge       # same flow with registered-request bridge as top (still unconstrained pins)

make -C sim vectors        # regenerate tb/vectors (needs ../bilkrnl + cargo, offline)
make -C sim vectors-check  # fail if committed vectors drifted
```

BilISA (`bilisa/2`, 3A M4+M5 — separate device, SoftISA targets above unchanged):

```bash
make -C sim bilisa-bank-scrub    # check the 512-row sweep with 256 output bytes
make -C sim bilisa-parity        # v2_* + v2t2_* + corpus + directed; digests in RTL
make -C sim bilisa-dpi           # bilisa-parity + per-retire lockstep vs bil_bilisa_step (needs ../bilkrnl C sources; BILKRNL_ROOT=)
make -C sim bilisa-smoke         # idle probe only
make -C sim bilisa-vectors-check # fail if tb/bilisa_vectors drifted from ../bilkrnl
make -C synth bilisa             # Yosys synth_ice40 (HX8K P&R does not fit; see docs/bilisa-m5.md)
```

Requires [Verilator](https://www.veripool.org/verilator/) on `PATH` (e.g. `sudo apt install verilator`). Without it the scripts exit `127` with install hints. Regenerating vectors needs a sibling `../bilkrnl` checkout (or `BILKRNL=/path`) and `cargo`; running the sim does not.

## Status

PARITY digest vectors are **green in Verilator** for the 14 rows below, each driven only
through the MMIO word bus (`BEGIN_LOAD` → `IMG_FIFO` → `COMMIT_LOAD` → `RUN` / repeated `STEP`
→ result window → `RESET_ZEROIZE`). The TB recomputes `artifact_digest` from the result window
and compares it with the value pinned in bilkrnl `softcpu/PARITY.md`.

| Tier | Vectors |
|------|---------|
| Chamber seven | `policy_pass`, `rev4_pass`, `rot4_pass`, `sum4_pass`, `cmp4_pass`, `lenN_pass`, `pack2_pass` |
| Unit | `halt`, `budget_exceed`, `host_escape_e0`, `out_fill_ok`, `out_fill_overflow`, `mem_oob`, `policy_fail` |

Synthesis (phase B): the same vectors also pass on the reduced device and on the Yosys-synthesized
iCE40 netlist, and `make -C synth` places and routes it on an HX8K (97 % LCs, 20/32 BRAM; see
[`docs/synth-status.md`](docs/synth-status.md) for the `max_pages` / out-buffer / bus decisions and caveats).

Not yet claimed: the B3.4 lowered rows (`add_imm`; the other two reuse `halt`), the sealed
negative twins (`*_fail`, no PARITY digests), any board or on-hardware run, pin-level timing.
Phase C bus wrap (still **no board**): `rtl/bil_softcpu_req_bridge.sv`,
`make -C sim bridge-parity`, optional `make -C synth bridge`; docs in
[`docs/board-bringup.md`](docs/board-bringup.md),
[`docs/bus-registered-request.md`](docs/bus-registered-request.md), `synth/pins/`. See
[`docs/parity-status.md`](docs/parity-status.md) for what each check proves, RTL-vs-C
deviations (out buffer depth, bus wait states), and the `VERSION` freeze condition.

BilISA (3A M4): `make -C sim bilisa-parity` is **green in Verilator** for tariff_id = 1 (20 `v2_*`
goldens + 256-case corpus) **and** tariff_id = 2 (4 named `v2t2_*` int8 tile jobs), including
BKART2 digests and the architectural end state. `make -C sim bilisa-dpi` additionally steps the
real bilkrnl C oracle (`bil_bilisa_step`) on every RTL retire and compares pc / cycles / x0..x31 /
out_len / caps / writes. **Partial:** no XL_GFX (custom-0), lockstep is a C-linked Verilator harness
(not SV DPI-C), sim-only memory model (not in SoftISA synth). Details:
[`docs/bilisa-status.md`](docs/bilisa-status.md).

Stock bilkrnl `./scripts/verify.sh` does not touch this repo.

## License

GPL-3.0-or-later (aligned with bilkrnl) unless a board BSP forces otherwise — record exceptions in `docs/`.
