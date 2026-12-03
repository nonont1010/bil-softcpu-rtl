# SPDX-License-Identifier: GPL-3.0-or-later
# Open-tools synthesis of the SoftISA device (phase B).
#
#   make -C synth            sv2v -> Yosys synth_ice40 -> nextpnr-ice40 (HX8K, CT256)
#                            default top = bil_softcpu_top (unconstrained pins)
#   make -C synth bridge     same flow with TOP=bil_softcpu_req_bridge (registered bus)
#   make -C synth synth      stop after Yosys (JSON + stat report, no P&R)
#   make -C synth bitstream  also run icepack (unconstrained pins: NOT board-ready)
#   make -C synth ecp5-stat  Yosys-only synth_ecp5 sizing at a larger RAM config
#   make -C synth report     print the resource summary of the last run
#   make -C synth clean
#
# Flow: Yosys' native Verilog frontend does not take the RTL's SystemVerilog
# (unpacked-array localparams, enums, `unique case`, tasks), so the RTL is
# translated once with sv2v (the sources in ../rtl stay the single truth that
# `make -C sim parity` simulates). Device size is chosen with Yosys `chparam`:
#
#   MAX_PAGES  linear-RAM pages = HW_CAPS.max_pages (default 2 = 8 KiB)
#   OUT_DEPTH  bounded out buffer bytes (power of two >= 4; default 2048)
#
# The same parameters are simulated by `make -C sim parity-small`. Results and
# the rationale for the defaults: ../docs/synth-status.md

ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
RTL   := $(ROOT)/rtl

# Prefer Homebrew (Linux) tools when present, like sim/run-parity.sh.
export PATH := $(PATH):/home/linuxbrew/.linuxbrew/bin

TOP       ?= bil_softcpu_top
MAX_PAGES ?= 2
OUT_DEPTH ?= 2048

# nextpnr-ice40 target. 12 MHz = the HX8K-breakout oscillator; the clock is
# only a P&R timing goal, the achieved Fmax is printed in the report.
DEVICE ?= --hx8k
PACKAGE ?= ct256
FREQ   ?= 12
SEED   ?= 1

SV_SRCS := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_softisa_core.sv \
	$(RTL)/bil_softcpu_mmio.sv \
	$(RTL)/bil_softcpu_top.sv

# When TOP is the registered bridge, include it and use a separate build dir.
ifeq ($(TOP),bil_softcpu_req_bridge)
SV_SRCS += $(RTL)/bil_softcpu_req_bridge.sv
BUILD   := $(ROOT)/synth/build-bridge
else
BUILD   ?= $(ROOT)/synth/build
endif

# MAX_PAGES / OUT_DEPTH stamp: re-synthesize when the config changes.
CFG := $(BUILD)/cfg-$(TOP)-p$(MAX_PAGES)-o$(OUT_DEPTH)
YS_PARAMS := -set MAX_PAGES $(MAX_PAGES) -set OUT_DEPTH $(OUT_DEPTH)

.PHONY: all synth pnr bitstream bridge bridge-synth ecp5-stat report clean check-tools

all: pnr

# Phase C registered-request wrapper (still unconstrained PCF by default).
bridge:
	$(MAKE) pnr TOP=bil_softcpu_req_bridge

bridge-synth:
	$(MAKE) synth TOP=bil_softcpu_req_bridge

check-tools:
	@missing=""; for t in sv2v yosys nextpnr-ice40; do \
	  command -v $$t >/dev/null 2>&1 || missing="$$missing $$t"; done; \
	if [ -n "$$missing" ]; then \
	  echo "ERROR: missing tools:$$missing"; \
	  echo "  Homebrew (Linux): brew install sv2v yosys nextpnr-ice40   (icestorm comes with nextpnr-ice40)"; \
	  echo "  Debian/Ubuntu:    sudo apt install yosys nextpnr-ice40 fpga-icestorm   (+ sv2v from https://github.com/zachjs/sv2v)"; \
	  exit 127; \
	fi
	@echo "sv2v $$(sv2v --version) | $$(yosys -V) | $$(nextpnr-ice40 --version 2>&1 | head -n1)"

$(BUILD)/bil_softcpu.v: $(SV_SRCS) | check-tools
	@mkdir -p $(BUILD)
	sv2v $(SV_SRCS) > $@.tmp 2> $(BUILD)/sv2v.log
	@mv $@.tmp $@

$(CFG):
	@mkdir -p $(BUILD)
	@rm -f $(BUILD)/cfg-*
	@touch $@

# `check -assert` fails the build on Yosys-detected problems (comb loops,
# multiple drivers, undriven used wires). Remaining warnings are memories
# lowered to registers (SHA window/block, header file) and are expected.
$(BUILD)/ice40.json: $(BUILD)/bil_softcpu.v $(CFG)
	yosys -q -l $(BUILD)/yosys-ice40.log -p "\
	  read_verilog -sv $(BUILD)/bil_softcpu.v; \
	  chparam $(YS_PARAMS) $(TOP); \
	  synth_ice40 -dff -top $(TOP); \
	  check -assert; \
	  tee -o $(BUILD)/yosys-ice40.rpt stat; \
	  write_verilog -noattr $(BUILD)/ice40_netlist.v; \
	  write_json $(BUILD)/ice40.json"

synth: $(BUILD)/ice40.json
	@$(MAKE) --no-print-directory report-yosys

$(BUILD)/ice40.asc: $(BUILD)/ice40.json
	nextpnr-ice40 $(DEVICE) --package $(PACKAGE) --json $< --asc $(BUILD)/ice40.asc \
	  --freq $(FREQ) --seed $(SEED) --pcf-allow-unconstrained -l $(BUILD)/pnr.log -q

pnr: $(BUILD)/ice40.asc
	@$(MAKE) --no-print-directory report

bitstream: $(BUILD)/ice40.asc
	icepack $< $(BUILD)/ice40.bin
	@echo "WROTE $(BUILD)/ice40.bin (pins auto-placed: for flow validation, not for a board)"

# Larger RAM config on ECP5 (Yosys only; no nextpnr-ecp5 required).
ECP5_PAGES ?= 16
ECP5_OUT   ?= 4096
ecp5-stat: $(BUILD)/bil_softcpu.v
	yosys -q -l $(BUILD)/yosys-ecp5.log -p "\
	  read_verilog -sv $(BUILD)/bil_softcpu.v; \
	  chparam -set MAX_PAGES $(ECP5_PAGES) -set OUT_DEPTH $(ECP5_OUT) $(TOP); \
	  synth_ecp5 -top $(TOP); \
	  check -assert; \
	  tee -o $(BUILD)/yosys-ecp5.rpt stat"
	@echo "== ECP5 (MAX_PAGES=$(ECP5_PAGES) OUT_DEPTH=$(ECP5_OUT)) =="
	@grep -E '^ +[0-9]+ +(LUT4|TRELLIS_FF|DP16KD|CCU2C|TRELLIS_DPR16X4|L6MUX21|PFUMX)|cells$$' $(BUILD)/yosys-ecp5.rpt | tail -n 12

report-yosys:
	@echo "== Yosys synth_ice40 (MAX_PAGES=$(MAX_PAGES) OUT_DEPTH=$(OUT_DEPTH)) =="
	@grep -E '^ +[0-9]+ +SB_|cells$$' $(BUILD)/yosys-ice40.rpt | tail -n 14

report: report-yosys
	@echo "== nextpnr-ice40 $(DEVICE) $(PACKAGE) --freq $(FREQ) --seed $(SEED) =="
	@grep -E 'ICESTORM_LC:|ICESTORM_RAM:|SB_IO:|SB_GB:' $(BUILD)/pnr.log | tail -n 4
	@grep -E 'Max frequency' $(BUILD)/pnr.log | tail -n 1

clean:
	rm -rf $(ROOT)/synth/build $(ROOT)/synth/build-bridge
