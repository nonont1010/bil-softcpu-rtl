# Testbench

## Smoke (day-one)

Verilator C++ harness probes MMIO after reset:

1. `MAGIC` == `0x314C4942`
2. `VERSION` == `0x0001_0000`
3. `HW_CAPS` == `0xFFFF_0100`
4. `STATUS` == idle (`0`)
5. SoftISA core reports idle

Sources:

- `tb_smoke_top.sv` — wires `bil_softcpu_mmio` + `bil_softisa_core`
- `sim_main.cpp` — clock/reset + read asserts

### Run

```bash
# from repo root
make -C sim smoke
# or
./sim/run-smoke.sh
```

**Dependency:** `verilator` on `PATH`. If missing, the Makefile / script exit `127` with install hints. Sources still ship so CI/hosts can add Verilator later.

**Verified with:** Verilator 5.054 (Homebrew `verilator` bottle, 2026-11-01).

### Next (not claimed yet)

Drive PARITY fixtures from bilkrnl `softcpu/PARITY.md` (`halt`, `budget_exceed`, `host_escape_e0`) once load/run + SHA-256 land. Do not treat this smoke as digest parity.
