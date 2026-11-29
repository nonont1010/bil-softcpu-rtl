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
rtl/     SoftISA core + MMIO stubs (MAGIC/VERSION/STATUS probe)
tb/      Verilator C++ smoke (MAGIC/VERSION/STATUS idle)
sim/     Makefile + run-smoke.sh
synth/   Yosys/nextpnr or vendor (later)
docs/    bus / board / HW_CAPS notes
```

## Run smoke

```bash
make -C sim smoke
# equivalent:
./sim/run-smoke.sh
```

Requires [Verilator](https://www.veripool.org/verilator/) on `PATH` (e.g. `sudo apt install verilator`). Without it, the script exits `127` and prints install hints; RTL + TB sources remain under `rtl/` and `tb/`.

What the smoke proves today: MMIO presence probe (`MAGIC`/`VERSION`/`HW_CAPS`) and `STATUS==Idle` after reset. It does **not** claim PARITY digests.

## Status

First RTL sim skeleton. Next: SoftISA step FSM from `bil_isa.c`, then Verilator vectors for PARITY `halt` / `host_escape_e0`.

## License

GPL-3.0-or-later (aligned with bilkrnl) unless a board BSP forces otherwise — record exceptions in `docs/`.
