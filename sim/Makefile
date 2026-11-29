# SPDX-License-Identifier: GPL-3.0-or-later
# Build/run MAGIC/VERSION/STATUS idle smoke with Verilator.

ROOT     := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
RTL      := $(ROOT)/rtl
TB       := $(ROOT)/tb
BUILD    := $(ROOT)/sim/build

VERILATOR ?= $(shell command -v verilator 2>/dev/null)

TOP      := tb_smoke_top
EXE      := $(BUILD)/V$(TOP)

SV_SRCS  := \
	$(RTL)/bil_softisa_core.sv \
	$(RTL)/bil_softcpu_mmio.sv \
	$(TB)/tb_smoke_top.sv

CPP_SRCS := $(TB)/sim_main.cpp

.PHONY: smoke all clean check-verilator

all: smoke

check-verilator:
	@if [ -z "$(VERILATOR)" ]; then \
	  echo "ERROR: verilator not found in PATH."; \
	  echo "Install Verilator (>=5 recommended), e.g.: sudo apt install verilator"; \
	  echo "Then re-run: make -C sim smoke"; \
	  exit 127; \
	fi
	@echo "Using Verilator: $$($(VERILATOR) --version | head -n1)"

$(EXE): $(SV_SRCS) $(CPP_SRCS) | check-verilator
	@mkdir -p $(BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(TOP) \
	  -Mdir $(BUILD) \
	  $(SV_SRCS) $(CPP_SRCS) \
	  -o V$(TOP)

smoke: $(EXE)
	$(EXE)

clean:
	rm -rf $(BUILD)
