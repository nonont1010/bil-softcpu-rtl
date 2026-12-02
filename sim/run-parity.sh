#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Best-effort PARITY runner: prefers make -C sim parity; fails clearly without Verilator.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Prefer Homebrew Verilator when present (common on hosts without apt sudo).
if [[ -x /home/linuxbrew/.linuxbrew/bin/verilator ]]; then
  export PATH="/home/linuxbrew/.linuxbrew/bin:${PATH}"
fi

if ! command -v verilator >/dev/null 2>&1; then
  cat >&2 <<'EOF'
ERROR: verilator not found in PATH.

Install Verilator, then re-run:
  make -C sim parity
  # or
  ./sim/run-parity.sh

Debian/Ubuntu example:
  sudo apt install verilator

Homebrew (Linux) example:
  brew install verilator
  export PATH="/home/linuxbrew/.linuxbrew/bin:$PATH"

RTL + TB sources and tb/vectors/*.vec are present; PARITY digests are only
checked when Verilator runs.
EOF
  exit 127
fi

exec make -C "$ROOT/sim" parity
