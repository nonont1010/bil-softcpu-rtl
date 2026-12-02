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
rtl/     bil_sha256 + bil_softisa_core (full SoftISA step FSM) + bil_softcpu_mmio
         (DEVICE.md regs + load/run/zeroize controller) + bil_softcpu_top (RAM, out buf)
tb/      Verilator C++ harness (sim_main.cpp), tb_top.sv, vectors/*.vec (PARITY)
tools/   gen_vectors.py — builds tb/vectors from ../bilkrnl (read-only)
sim/     Makefile + run-smoke.sh / run-parity.sh
synth/   Yosys/nextpnr or vendor (later)
docs/    bus / board / HW_CAPS notes, PARITY status
```

## Run

```bash
make -C sim parity     # smoke + protocol checks + PARITY vectors (RUN and STEP)
make -C sim smoke      # MAGIC/VERSION/HW_CAPS/STATUS idle only (no PARITY claim)
./sim/run-parity.sh    # same as parity, with install hints if Verilator is missing

make -C sim vectors        # regenerate tb/vectors (needs ../bilkrnl + cargo, offline)
make -C sim vectors-check  # fail if committed vectors drifted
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

Not yet claimed: the B3.4 lowered rows (`add_imm`; the other two reuse `halt`), the sealed
negative twins (`*_fail`, no PARITY digests), synthesis, any board. See
[`docs/parity-status.md`](docs/parity-status.md) for what each check proves, RTL-vs-C
deviations (out buffer depth, bus wait states), and the `VERSION` freeze condition.

Stock bilkrnl `./scripts/verify.sh` does not touch this repo.

## License

GPL-3.0-or-later (aligned with bilkrnl) unless a board BSP forces otherwise — record exceptions in `docs/`.
