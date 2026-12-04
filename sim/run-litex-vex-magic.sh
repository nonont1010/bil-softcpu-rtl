#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 bil-softcpu-rtl contributors
#
# VexRiscv LiteX guest probes SoftISA/BilISA MAGIC over Wishbone, in Verilator (docs/litex-sim.md).
# Called by `make -C sim litex-vex-magic`. Env: ROOT RTL TB VERILATOR LITEX_PYTHON LVX_BUILD
# [RISCV_PREFIX]. SKIPs (exit 0, loud, "NO ... CLAIM") if LiteX, the VexRiscv core data package,
# or an rv32i-capable riscv gcc is missing. A failing build/run with tools present is a hard error.
set -euo pipefail

: "${ROOT:?}" "${RTL:?}" "${TB:?}" "${LVX_BUILD:?}"
VERILATOR="${VERILATOR:-$(command -v verilator || true)}"
LITEX_PYTHON="${LITEX_PYTHON:-python3}"
TAG="litex-vex-magic"

skip() { echo "$TAG: SKIP - $1"; echo "$TAG: NO VEXRISCV-GUEST CLAIM from this run"; exit 0; }

"$LITEX_PYTHON" -c 'import litex, migen' >/dev/null 2>&1 \
  || skip "litex/migen not importable by '$LITEX_PYTHON' (python3 -m venv .venv-litex && .venv-litex/bin/pip install litex)"
"$LITEX_PYTHON" -c 'import pythondata_cpu_vexriscv, litex.soc.cores.cpu.vexriscv' >/dev/null 2>&1 \
  || skip "VexRiscv core data missing (pip install pythondata-cpu-vexriscv into '$LITEX_PYTHON' env)"

# --- rv32i-capable riscv gcc: $RISCV_PREFIX, else PATH, else the bilisa-spike toolchain ---------
CC=""
cands=()
[ -n "${RISCV_PREFIX:-}" ] && cands+=("${RISCV_PREFIX}gcc")
for p in riscv64-unknown-elf riscv32-unknown-elf riscv64-elf riscv-none-elf riscv64-linux-gnu; do
  cands+=("$p-gcc" "$HOME/tools/bilisa-spike/root/usr/bin/$p-gcc")
done
for c in "${cands[@]}"; do
  if command -v "$c" >/dev/null 2>&1 \
     && echo 'int main(void){return 0;}' | "$c" -march=rv32i -mabi=ilp32 -ffreestanding -nostdlib -x c -c - -o /dev/null 2>/dev/null; then
    CC="$(command -v "$c")"; break
  fi
done
[ -n "$CC" ] || skip "no riscv gcc able to target rv32i/ilp32 (set RISCV_PREFIX=riscv64-unknown-elf-)"
OBJCOPY="${CC%gcc}objcopy"
[ -x "$OBJCOPY" ] || OBJCOPY="$(command -v "$(basename "${CC%gcc}")objcopy" || true)"
[ -n "$OBJCOPY" ] || skip "objcopy next to '$CC' not found"
[ -n "$VERILATOR" ] || { echo "$TAG: verilator missing"; exit 127; }

FW="$ROOT/soc/vex-magic-fw"
GEN="$LVX_BUILD/gen"
mkdir -p "$LVX_BUILD/fw" "$GEN" "$LVX_BUILD/soc"

echo "== $TAG: firmware (rv32i, $CC)"
"$CC" -march=rv32i -mabi=ilp32 -Os -ffreestanding -nostdlib -Wall -Wextra -Werror \
  -Wl,-T,"$FW/link.ld" -Wl,--no-warn-rwx-segments -Wl,-Map,"$LVX_BUILD/fw/fw.map" \
  "$FW/crt0.S" "$FW/main.c" -o "$LVX_BUILD/fw/fw.elf"
"$OBJCOPY" -O binary "$LVX_BUILD/fw/fw.elf" "$LVX_BUILD/fw/fw.bin"
echo "$TAG: fw.bin $(wc -c < "$LVX_BUILD/fw/fw.bin") bytes"

echo "== $TAG: LiteX SoC (VexRiscv minimal + SoftISA + BilISA + mailbox)"
"$LITEX_PYTHON" "$ROOT/soc/litex_bil_vex.py" --firmware "$LVX_BUILD/fw/fw.bin" --build-dir "$GEN" >"$LVX_BUILD/gen.log" 2>&1 \
  || { cat "$LVX_BUILD/gen.log"; exit 1; }
sed -n '/^wrote/,$p' "$LVX_BUILD/gen.log"

echo "== $TAG: Verilator"
# sources.txt = device RTL + the VexRiscv core .v (from pythondata_cpu_vexriscv)
mapfile -t SRCS < "$GEN/sources.txt"
"$VERILATOR" --cc --exe --build -Wall -Wno-fatal -Wno-COMBDLY -CFLAGS -std=c++17 \
  --top-module litex_bil_vex_soc -Mdir "$LVX_BUILD/soc" \
  "$GEN/litex_bil_vex_soc.v" "${SRCS[@]}" "$TB/litex_vex_main.cpp" -o Vlitex_bil_vex_soc \
  >"$LVX_BUILD/verilator.log" 2>&1 || { tail -40 "$LVX_BUILD/verilator.log"; exit 1; }

echo "== $TAG: run (cwd=$GEN so the ROM init file is found)"
cd "$GEN" && "$LVX_BUILD/soc/Vlitex_bil_vex_soc"
