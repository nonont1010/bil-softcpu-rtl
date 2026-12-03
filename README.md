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

See [`CONTRACTS.md`](CONTRACTS.md) for the pinned bilkrnl revision.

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
make -C synth bridge       # same flow with registered-request bridge as top (still unconstrained pins)

make -C sim vectors        # regenerate tb/vectors (needs ../bilkrnl + cargo, offline)
make -C sim vectors-check  # fail if committed vectors drifted
```

BilISA (`bilisa/2`, 3A M4 — separate device, SoftISA targets above unchanged):

```bash
make -C sim bilisa-parity        # 20 bilkrnl v2_* vectors + 256-row corpus + directed cases; digests computed in RTL
make -C sim bilisa-smoke         # idle probe only
make -C sim bilisa-vectors-check # fail if tb/bilisa_vectors drifted from ../bilkrnl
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

BilISA (3A M4): `make -C sim bilisa-parity` is **green in Verilator** for tariff_id = 1 — all 20
`v2_*` goldens (seven SoftISA-port pass workloads, seven fail twins, six exit-path fixtures) plus the
256-case random RV32I/custom-3 corpus, including BKART2 digests and the architectural end state.
**Partial:** XL_SYS / `tariff_id = 2` is not implemented (rejected at `begin`), no DPI lockstep,
sim-only memory model. Details: [`docs/bilisa-status.md`](docs/bilisa-status.md).

Stock bilkrnl `./scripts/verify.sh` does not touch this repo.

## License

GPL-3.0-or-later (aligned with bilkrnl) unless a board BSP forces otherwise — record exceptions in `docs/`.
