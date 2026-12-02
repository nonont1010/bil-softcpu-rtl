# SPDX-License-Identifier: GPL-3.0-or-later
# Build/run the SoftISA device TB with Verilator.
#   make -C sim smoke     MMIO presence/idle probe only (no PARITY claim)
#   make -C sim parity    smoke + protocol checks + PARITY vectors (tb/vectors)
#   make -C sim vectors   regenerate tb/vectors from ../bilkrnl (read-only)
#   make -C sim vectors-check

ROOT     := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
RTL      := $(ROOT)/rtl
TB       := $(ROOT)/tb
BUILD    := $(ROOT)/sim/build
VECDIR   := $(TB)/vectors

VERILATOR ?= $(shell command -v verilator 2>/dev/null)

TOP      := tb_top
EXE      := $(BUILD)/V$(TOP)

SV_SRCS  := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_softisa_core.sv \
	$(RTL)/bil_softcpu_mmio.sv \
	$(RTL)/bil_softcpu_top.sv \
	$(TB)/tb_top.sv

CPP_SRCS := $(TB)/sim_main.cpp
VECS     := $(wildcard $(VECDIR)/*.vec)

.PHONY: smoke parity all clean check-verilator vectors vectors-check

all: parity

check-verilator:
	@if [ -z "$(VERILATOR)" ]; then \
	  echo "ERROR: verilator not found in PATH."; \
	  echo "Install Verilator (>=5 recommended), e.g.: sudo apt install verilator"; \
	  echo "Then re-run: make -C sim parity"; \
	  exit 127; \
	fi
	@echo "Using Verilator: $$($(VERILATOR) --version | head -n1)"

$(EXE): $(SV_SRCS) $(CPP_SRCS) | check-verilator
	@mkdir -p $(BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(TOP) \
	  -Mdir $(BUILD) \
	  $(SV_SRCS) $(CPP_SRCS) \
	  -CFLAGS -std=c++17 \
	  -o V$(TOP)

smoke: $(EXE)
	$(EXE)

parity: $(EXE) $(VECS)
	$(EXE) --vectors $(VECDIR)

vectors:
	python3 $(ROOT)/tools/gen_vectors.py

vectors-check:
	python3 $(ROOT)/tools/gen_vectors.py --check

clean:
	rm -rf $(BUILD)
