# SPDX-License-Identifier: GPL-3.0-or-later
# Open-tools synthesis of the SoftISA device (phase B) and BilISA (3A M5).
#
#   make -C synth            sv2v -> Yosys synth_ice40 -> nextpnr-ice40 (HX8K, CT256)
#                            default top = bil_softcpu_top (unconstrained pins)
#   make -C synth bridge     same flow with TOP=bil_softcpu_req_bridge (registered bus)
#   make -C synth bilisa       BilISA Yosys synth_ice40 only (HX8K does not P&R-fit)
#   make -C synth bilisa-bridge  BilISA host CSR bridge, Yosys synth_ice40 only (no P&R)
#   make -C synth bilisa-ecp5  BilISA synth_ecp5 + nextpnr-ecp5 (default LFE5U-45F)
#   make -C synth synth        stop after Yosys (JSON + stat report, no P&R)
#   make -C synth bitstream    also run icepack (unconstrained pins: NOT board-ready)
#   make -C synth ecp5-stat    Yosys-only synth_ecp5 sizing (SoftISA or BilISA via TOP=)
#   make -C synth report       print the resource summary of the last run
#   make -C synth clean
#
# Flow: Yosys' native Verilog frontend does not take the RTL's SystemVerilog
# (unpacked-array localparams, enums, `unique case`, tasks), so the RTL is
# translated once with sv2v (the sources in ../rtl stay the single truth that
# `make -C sim parity` simulates). Device size is chosen with Yosys `chparam`:
#
#   MAX_PAGES  linear-RAM pages = HW_CAPS.max_pages (default 2 = 8 KiB SoftISA;
#              BilISA synth default 1 = 4 KiB)
#   OUT_DEPTH  bounded out buffer bytes (power of two >= 4; default 2048 SoftISA,
#              256 BilISA)
#
# SoftISA: `make -C sim parity-small`. BilISA: docs/bilisa-m5.md.
# No board / no on-silicon claim for either top.

ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
RTL   := $(ROOT)/rtl

# Prefer Homebrew (Linux) tools when present, like sim/run-parity.sh.
export PATH := $(PATH):/home/linuxbrew/.linuxbrew/bin

TOP       ?= bil_softcpu_top
MAX_PAGES ?= 2
OUT_DEPTH ?= 2048
# BilISA synth-only: shrink XL tile flops so ice40 Yosys/nextpnr complete.
XL_M_MAX  ?= 16
XL_N_MAX  ?= 16
XL_K_MAX  ?= 64
XL_ARRAY    ?= 0
XL_BRAM     ?= 0
XL_PE_R     ?= 4
XL_PE_C     ?= 4
PIPE_SCALAR ?= 0

# nextpnr-ice40 target. 12 MHz = the HX8K-breakout oscillator; the clock is
# only a P&R timing goal, the achieved Fmax is printed in the report.
DEVICE ?= --hx8k
PACKAGE ?= ct256
FREQ   ?= 12
SEED   ?= 1

# nextpnr-ecp5 (BilISA M5 fit path). Unconstrained pins; NOT board-ready.
# LFE5U-25F is tight; default 45F leaves headroom for SHA + banked BRAM.
ECP5_DEVICE  ?= --45k
ECP5_PACKAGE ?= CABGA381
# BilISA SHA + multiport BRAM is slow in open tools; 12 MHz matches SoftISA ice40 goal.
ECP5_FREQ    ?= 12
ECP5_SPEED   ?= 6

SV_SRCS := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_softisa_core.sv \
	$(RTL)/bil_softcpu_mmio.sv \
	$(RTL)/bil_softcpu_top.sv

# When TOP is the registered bridge, include it and use a separate build dir.
ifeq ($(TOP),bil_softcpu_req_bridge)
SV_SRCS += $(RTL)/bil_softcpu_req_bridge.sv
BUILD   := $(ROOT)/synth/build-bridge
else ifeq ($(TOP),bil_bilisa_top)
SV_SRCS := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_bilisa_acct.sv \
	$(RTL)/bil_bilisa_xl_array.sv \
	$(RTL)/bil_bilisa_xl_bram.sv \
	$(RTL)/bil_bilisa_core.sv \
	$(RTL)/bil_bilisa_mem.sv \
	$(RTL)/bil_bilisa_top.sv
BUILD   := $(ROOT)/synth/build-bilisa
V_OUT   := bil_bilisa.v
else ifeq ($(TOP),bil_bilisa_req_bridge)
SV_SRCS := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_bilisa_acct.sv \
	$(RTL)/bil_bilisa_xl_array.sv \
	$(RTL)/bil_bilisa_xl_bram.sv \
	$(RTL)/bil_bilisa_core.sv \
	$(RTL)/bil_bilisa_mem.sv \
	$(RTL)/bil_bilisa_top.sv \
	$(RTL)/bil_bilisa_req_bridge.sv
BUILD   := $(ROOT)/synth/build-bilisa-bridge
V_OUT   := bil_bilisa_bridge.v
else ifeq ($(TOP),bil_bilisa_fpga_top)
SV_SRCS := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_bilisa_acct.sv \
	$(RTL)/bil_bilisa_xl_array.sv \
	$(RTL)/bil_bilisa_xl_bram.sv \
	$(RTL)/bil_bilisa_core.sv \
	$(RTL)/bil_bilisa_mem.sv \
	$(RTL)/bil_bilisa_top.sv \
	$(RTL)/bil_bilisa_fpga_top.sv
BUILD   := $(ROOT)/synth/build-bilisa-fpga
V_OUT   := bil_bilisa_fpga.v
else
BUILD   ?= $(ROOT)/synth/build
endif

V_OUT ?= bil_softcpu.v

# MAX_PAGES / OUT_DEPTH stamp: re-synthesize when the config changes.
ifeq ($(TOP),bil_bilisa_top)
CFG := $(BUILD)/cfg-$(TOP)-p$(MAX_PAGES)-o$(OUT_DEPTH)-x$(XL_M_MAX)x$(XL_N_MAX)x$(XL_K_MAX)
YS_PARAMS := -set MAX_PAGES $(MAX_PAGES) -set OUT_DEPTH $(OUT_DEPTH) \
	-set XL_M_MAX $(XL_M_MAX) -set XL_N_MAX $(XL_N_MAX) -set XL_K_MAX $(XL_K_MAX)
else ifeq ($(TOP),bil_bilisa_req_bridge)
CFG := $(BUILD)/cfg-$(TOP)-p$(MAX_PAGES)-o$(OUT_DEPTH)-x$(XL_M_MAX)x$(XL_N_MAX)x$(XL_K_MAX)
YS_PARAMS := -set MAX_PAGES $(MAX_PAGES) -set OUT_DEPTH $(OUT_DEPTH) \
	-set XL_M_MAX $(XL_M_MAX) -set XL_N_MAX $(XL_N_MAX) -set XL_K_MAX $(XL_K_MAX)
else ifeq ($(TOP),bil_bilisa_fpga_top)
CFG := $(BUILD)/cfg-$(TOP)-p$(MAX_PAGES)-o$(OUT_DEPTH)-x$(XL_M_MAX)x$(XL_N_MAX)x$(XL_K_MAX)-a$(XL_ARRAY)-b$(XL_BRAM)-pe$(XL_PE_R)x$(XL_PE_C)-ps$(PIPE_SCALAR)
YS_PARAMS := -set MAX_PAGES $(MAX_PAGES) -set OUT_DEPTH $(OUT_DEPTH) \
	-set XL_M_MAX $(XL_M_MAX) -set XL_N_MAX $(XL_N_MAX) -set XL_K_MAX $(XL_K_MAX) \
	-set XL_ARRAY $(XL_ARRAY) -set XL_BRAM $(XL_BRAM) -set XL_PE_R $(XL_PE_R) -set XL_PE_C $(XL_PE_C) \
	-set PIPE_SCALAR $(PIPE_SCALAR)
else
CFG := $(BUILD)/cfg-$(TOP)-p$(MAX_PAGES)-o$(OUT_DEPTH)
YS_PARAMS := -set MAX_PAGES $(MAX_PAGES) -set OUT_DEPTH $(OUT_DEPTH)
endif

.PHONY: all synth pnr bitstream bridge bridge-synth bilisa bilisa-synth bilisa-pnr bilisa-bridge \
	bilisa-ecp5 bilisa-ecp5-synth bilisa-ecp5-bram bilisa-ecp5-bram-synth \
	bilisa-ecp5-pipe bilisa-ecp5-pipe-synth \
	ecp5-synth ecp5-pnr ecp5-stat report report-ecp5 \
	clean check-tools check-tools-yosys check-tools-ecp5

all: pnr

# Phase C registered-request wrapper (still unconstrained PCF by default).
bridge:
	$(MAKE) pnr TOP=bil_softcpu_req_bridge

bridge-synth:
	$(MAKE) synth TOP=bil_softcpu_req_bridge

# BilISA M5 FPGA path (unconstrained pins; not board-ready; no on-silicon claim).
# Default `bilisa` is Yosys synth_ice40 only: HX8K nextpnr does not fit (~27k LC
# vs 7680; multiport banked RAM + SHA + tile). See docs/bilisa-m5.md.
bilisa bilisa-synth:
	$(MAKE) synth TOP=bil_bilisa_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=2 XL_N_MAX=2 XL_K_MAX=8

# BilISA host CSR bridge (rtl/bil_bilisa_req_bridge.sv): Yosys synth_ice40 only, same small
# parameters as `bilisa`. Flow/sizing check; no P&R, no pins, no board claim.
bilisa-bridge:
	$(MAKE) synth TOP=bil_bilisa_req_bridge MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=2 XL_N_MAX=2 XL_K_MAX=8

# Optional ice40 P&R attempt (expected to fail on HX8K; kept for sizing experiments).
bilisa-pnr:
	$(MAKE) pnr TOP=bil_bilisa_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=2 XL_N_MAX=2 XL_K_MAX=8

# BilISA ECP5 fit path (default LFE5U-45F). Uses pin-light `bil_bilisa_fpga_top`
# so wide digests/debug ports do not exhaust TRELLIS_IO. Override with
# ECP5_DEVICE=--25k / --85k. Unconstrained — not board-ready.
bilisa-ecp5:
	$(MAKE) ecp5-pnr TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=2 XL_N_MAX=2 XL_K_MAX=8

bilisa-ecp5-synth:
	$(MAKE) ecp5-synth TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=2 XL_N_MAX=2 XL_K_MAX=8

# Full architectural 16x16x64 XL_SYS on ECP5 using banked DP16KD BRAMs + 2x2 PE DSPs (XL_BRAM=1).
bilisa-ecp5-bram:
	$(MAKE) ecp5-pnr TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=16 XL_N_MAX=16 XL_K_MAX=64 XL_ARRAY=1 XL_BRAM=1 XL_PE_R=2 XL_PE_C=2

bilisa-ecp5-bram-synth:
	$(MAKE) ecp5-synth TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=16 XL_N_MAX=16 XL_K_MAX=64 XL_ARRAY=1 XL_BRAM=1 XL_PE_R=2 XL_PE_C=2

bilisa-ecp5-pipe:
	$(MAKE) ecp5-pnr TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=16 XL_N_MAX=16 XL_K_MAX=64 XL_ARRAY=1 XL_BRAM=1 XL_PE_R=2 XL_PE_C=2 PIPE_SCALAR=1

bilisa-ecp5-pipe-synth:
	$(MAKE) ecp5-synth TOP=bil_bilisa_fpga_top MAX_PAGES=1 OUT_DEPTH=256 XL_M_MAX=16 XL_N_MAX=16 XL_K_MAX=64 XL_ARRAY=1 XL_BRAM=1 XL_PE_R=2 XL_PE_C=2 PIPE_SCALAR=1

check-tools:
	@missing=""; for t in sv2v yosys nextpnr-ice40; do \
	  command -v $$t >/dev/null 2>&1 || missing="$$missing $$t"; done; \
	if [ -n "$$missing" ]; then \
	  echo "ERROR: missing tools:$$missing"; \
	  echo "  Homebrew (Linux): brew install sv2v yosys nextpnr-ice40   (icestorm comes with nextpnr-ice40)"; \
	  echo "  Debian/Ubuntu:    sudo apt install yosys nextpnr-ice40 fpga-icestorm   (+ sv2v from https://github.com/zachjs/sv2v)"; \
	  echo "  Or: YosysHQ oss-cad-suite (includes nextpnr-ecp5)"; \
	  exit 127; \
	fi
	@echo "sv2v $$(sv2v --version) | $$(yosys -V) | $$(nextpnr-ice40 --version 2>&1 | head -n1)"

check-tools-yosys:
	@missing=""; for t in sv2v yosys; do \
	  command -v $$t >/dev/null 2>&1 || missing="$$missing $$t"; done; \
	if [ -n "$$missing" ]; then \
	  echo "ERROR: missing tools:$$missing"; \
	  exit 127; \
	fi
	@echo "sv2v $$(sv2v --version) | $$(yosys -V)"

check-tools-ecp5: check-tools-yosys
	@if ! command -v nextpnr-ecp5 >/dev/null 2>&1; then \
	  echo "ERROR: missing tools: nextpnr-ecp5"; \
	  echo "  Install YosysHQ oss-cad-suite (nextpnr-ecp5 + yosys) or distro ecp5 packages"; \
	  exit 127; \
	fi
	@echo "$$(nextpnr-ecp5 --version 2>&1 | head -n1)"

$(BUILD)/$(V_OUT): $(SV_SRCS) | check-tools-yosys
	@mkdir -p $(BUILD)
	sv2v $(SV_SRCS) > $@.tmp 2> $(BUILD)/sv2v.log
	@mv $@.tmp $@

$(CFG):
	@mkdir -p $(BUILD)
	@rm -f $(BUILD)/cfg-*
	@touch $@

# `check -assert` fails the build on Yosys-detected problems (comb loops,
# multiple drivers, undriven used wires). Remaining warnings are memories
# lowered to registers (SHA window/block, XL tile, out buffer) and are expected.
$(BUILD)/ice40.json: $(BUILD)/$(V_OUT) $(CFG)
	yosys -q -l $(BUILD)/yosys-ice40.log -p "\
	  read_verilog -sv $(BUILD)/$(V_OUT); \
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

# SoftISA larger-RAM ECP5 sizing (Yosys only). BilISA uses `bilisa-ecp5-synth` / `bilisa-ecp5`.
ECP5_PAGES ?= 16
ECP5_OUT   ?= 4096
ecp5-stat: $(BUILD)/$(V_OUT) | check-tools-yosys
	yosys -q -l $(BUILD)/yosys-ecp5.log -p "\
	  read_verilog -sv $(BUILD)/$(V_OUT); \
	  chparam -set MAX_PAGES $(ECP5_PAGES) -set OUT_DEPTH $(ECP5_OUT) $(TOP); \
	  synth_ecp5 -top $(TOP); \
	  check -assert; \
	  tee -o $(BUILD)/yosys-ecp5.rpt stat"
	@echo "== ECP5 Yosys-only TOP=$(TOP) MAX_PAGES=$(ECP5_PAGES) OUT_DEPTH=$(ECP5_OUT) =="
	@grep -E '^ +[0-9]+ +(LUT4|TRELLIS_FF|DP16KD|CCU2C|TRELLIS_DPR16X4|L6MUX21|PFUMX)|cells$$' $(BUILD)/yosys-ecp5.rpt | tail -n 12

$(BUILD)/ecp5.json: $(BUILD)/$(V_OUT) $(CFG) | check-tools-yosys
	yosys -q -l $(BUILD)/yosys-ecp5.log -p "\
	  read_verilog -sv $(BUILD)/$(V_OUT); \
	  chparam $(YS_PARAMS) $(TOP); \
	  synth_ecp5 -top $(TOP); \
	  check -assert; \
	  tee -o $(BUILD)/yosys-ecp5.rpt stat; \
	  write_json $(BUILD)/ecp5.json"

ecp5-synth: $(BUILD)/ecp5.json
	@$(MAKE) --no-print-directory report-ecp5-yosys

$(BUILD)/ecp5.config: $(BUILD)/ecp5.json | check-tools-ecp5
	nextpnr-ecp5 $(ECP5_DEVICE) --package $(ECP5_PACKAGE) --speed $(ECP5_SPEED) \
	  --json $< --textcfg $(BUILD)/ecp5.config \
	  --freq $(ECP5_FREQ) --seed $(SEED) -l $(BUILD)/pnr-ecp5.log -q

ecp5-pnr: $(BUILD)/ecp5.config
	@$(MAKE) --no-print-directory report-ecp5

report-yosys:
	@echo "== Yosys synth_ice40 TOP=$(TOP) (MAX_PAGES=$(MAX_PAGES) OUT_DEPTH=$(OUT_DEPTH)) =="
	@grep -E '^ +[0-9]+ +SB_|cells$$' $(BUILD)/yosys-ice40.rpt | tail -n 14

report-ecp5-yosys:
	@echo "== Yosys synth_ecp5 TOP=$(TOP) $(YS_PARAMS) =="
	@grep -E '^ +[0-9]+ +(LUT4|TRELLIS_FF|DP16KD|CCU2C)|cells$$' $(BUILD)/yosys-ecp5.rpt | tail -n 14

report: report-yosys
	@echo "== nextpnr-ice40 $(DEVICE) $(PACKAGE) --freq $(FREQ) --seed $(SEED) =="
	@grep -E 'ICESTORM_LC:|ICESTORM_RAM:|SB_IO:|SB_GB:' $(BUILD)/pnr.log | tail -n 4
	@grep -E 'Max frequency' $(BUILD)/pnr.log | tail -n 1

report-ecp5: report-ecp5-yosys
	@echo "== nextpnr-ecp5 $(ECP5_DEVICE) $(ECP5_PACKAGE) spd$(ECP5_SPEED) --freq $(ECP5_FREQ) =="
	@grep -E 'TRELLIS_SLICE|LUT4|DP16KD|IOLOGIC|DCCA|Max frequency|Info: Device utilisation' $(BUILD)/pnr-ecp5.log | tail -n 20

clean:
	rm -rf $(ROOT)/synth/build $(ROOT)/synth/build-bridge $(ROOT)/synth/build-bilisa \
		$(ROOT)/synth/build-bilisa-fpga
