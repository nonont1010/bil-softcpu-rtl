#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Portable verification runner for SoftISA + BilISA (baseline & PIPE_SCALAR=1)
# + Yosys/nextpnr synth checks + Lean 4 formal proofs.
#
# Usage:
#   ./sim/run-rtl-verify.sh [--no-sim] [--no-synth] [--no-lean]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

for extra in /home/linuxbrew/.linuxbrew/bin "${HOME}/.elan/bin"; do
  if [[ -d "${extra}" && ":${PATH}:" != *":${extra}:"* ]]; then
    export PATH="${extra}:${PATH}"
  fi
done

RUN_SIM=1
RUN_SYNTH=1
RUN_LEAN=1
for arg in "$@"; do
  case "$arg" in
    --no-sim)   RUN_SIM=0 ;;
    --no-synth) RUN_SYNTH=0 ;;
    --no-lean)  RUN_LEAN=0 ;;
    -h|--help)
      echo "Usage: $0 [--no-sim] [--no-synth] [--no-lean]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

banner() {
  echo
  echo "========================================================================"
  echo "== $*"
  echo "========================================================================"
}

if [[ "${RUN_SIM}" -eq 1 ]]; then
  banner "1/6 SoftISA Verilator parity (full + small)"
  make -C sim parity-all

  banner "2/6 BilISA Verilator parity + DPI lockstep (PIPE_SCALAR=0 baseline)"
  make -C sim bilisa-parity bilisa-dpi

  banner "3/6 BilISA Verilator parity + DPI lockstep (PIPE_SCALAR=1)"
  make -C sim bilisa-parity-pipe bilisa-dpi-pipe

  banner "4/6 BilISA Verilator parity + DPI + XL sweep (PIPE_SCALAR=1 XL_BRAM=1)"
  make -C sim bilisa-parity-pipe-bram bilisa-dpi-pipe-bram bilisa-xl-sweep-bram
fi

if [[ "${RUN_SYNTH}" -eq 1 ]]; then
  banner "5/6 SoftISA gate parity + HX8K P&R + BilISA ECP5 Yosys sizing"
  make -C sim parity-gate
  make -C synth
  make -C synth bilisa-ecp5-bram-synth bilisa-ecp5-pipe-synth
  if command -v nextpnr-ecp5 >/dev/null 2>&1; then
    make -C synth bilisa-ecp5-pipe
  else
    echo "NOTE: nextpnr-ecp5 not on PATH; skipping ECP5 P&R (Yosys synth_ecp5 completed above)."
  fi
fi

if [[ "${RUN_LEAN}" -eq 1 ]]; then
  banner "6/6 Lean 4 formal proofs (formal/lean)"
  if command -v lake >/dev/null 2>&1; then
    (cd formal/lean && lake build)
  else
    echo "NOTE: lake not on PATH; skipping Lean 4 build."
  fi
fi

banner "ALL REQUESTED RTL VERIFICATION STEPS PASSED"
