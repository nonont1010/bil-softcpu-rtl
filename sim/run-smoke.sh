#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Best-effort smoke runner: prefers make -C sim smoke; fails clearly without Verilator.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v verilator >/dev/null 2>&1; then
  cat >&2 <<'EOF'
ERROR: verilator not found in PATH.

Install Verilator, then re-run:
  make -C sim smoke
  # or
  ./sim/run-smoke.sh

Debian/Ubuntu example:
  sudo apt install verilator

RTL + TB sources are present under rtl/ and tb/; this script does not
claim PARITY digests — only MAGIC/VERSION/STATUS idle probe when Verilator runs.
EOF
  exit 127
fi

exec make -C "$ROOT/sim" smoke
