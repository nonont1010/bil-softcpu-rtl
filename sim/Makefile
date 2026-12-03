# SPDX-License-Identifier: GPL-3.0-or-later
# Build/run the SoftISA device TB with Verilator.
#   make -C sim smoke     MMIO presence/idle probe only (no PARITY claim)
#   make -C sim parity    smoke + protocol checks + PARITY vectors (tb/vectors)
#   make -C sim vectors   regenerate tb/vectors from ../bilkrnl (read-only)
#   make -C sim vectors-check
#   make -C sim parity-small  same TB/vectors on the reduced synth config
#                             (MAX_PAGES=2, OUT_DEPTH=256; separate build dir)
#   make -C sim parity-all    parity + parity-small
#   make -C sim parity-gate   same TB/vectors on the Yosys-synthesized iCE40
#                             netlist (needs sv2v + yosys; runs `make -C synth synth`)
#   make -C sim bridge-smoke / bridge-parity
#                             same harness through bil_softcpu_req_bridge (registered bus)
#
# BilISA (`bilisa/2`, 3A M4) -- separate device/TB, SoftISA targets above are untouched:
#   make -C sim bilisa-smoke    idle probe only (no parity claim)
#   make -C sim bilisa-parity   bilkrnl v2_* + v2t2_* vectors + 256-row corpus, digests in RTL
#   make -C sim bilisa-parity-scalar   same, XL_ARRAY=0 (legacy scalar tile)
#   make -C sim bilisa-vectors / bilisa-vectors-check   regenerate / drift-check tb/bilisa_vectors
#   make -C sim bilisa-dpi      bilisa-parity PLUS per-retire lockstep vs the real bilkrnl C oracle
#                               (bil_bilisa_step); compiles $(BILKRNL_ROOT)/softcpu/qemu/{bil_bilisa,
#                               bil_isa,sha256}.c with cc (default BILKRNL_ROOT=../bilkrnl). SKIPs
#                               (exit 0, loud message) if the oracle sources are missing.
#   make -C sim bilisa-bridge-smoke    CSR bridge (rtl/bil_bilisa_req_bridge.sv) smoke, no parity
#   make -C sim bilisa-bridge-parity   same goldens driven ONLY via the registered-request CSR bus
#                                      (BRIDGE_SUBSET=all|named|chamber7, default all)

ROOT     := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
RTL      := $(ROOT)/rtl
TB       := $(ROOT)/tb
# Device parameters (defaults = full device). Overridden for `parity-small`.
MAX_PAGES ?= 256
OUT_DEPTH ?= 4096
BUILD    ?= $(ROOT)/sim/build
VECDIR   := $(TB)/vectors

VERILATOR ?= $(shell command -v verilator 2>/dev/null)

TOP      := tb_top
EXE      := $(BUILD)/V$(TOP)

DUT_SRCS ?= \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_softisa_core.sv \
	$(RTL)/bil_softcpu_mmio.sv \
	$(RTL)/bil_softcpu_top.sv
VFLAGS   ?=
SV_SRCS  := $(DUT_SRCS) $(TB)/tb_top.sv

CPP_SRCS := $(TB)/sim_main.cpp
VECS     := $(wildcard $(VECDIR)/*.vec)

.PHONY: bilisa-smoke bilisa-parity bilisa-parity-scalar bilisa-xl-sweep bilisa-xl-sweep-scalar bilisa-vectors bilisa-vectors-check bilisa-dpi
.PHONY: bilisa-bridge-smoke bilisa-bridge-parity
.PHONY: smoke parity parity-small parity-all parity-gate bridge-smoke bridge-parity
.PHONY: all clean check-verilator vectors vectors-check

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
	  -GMAX_PAGES=$(MAX_PAGES) -GOUT_DEPTH=$(OUT_DEPTH) $(VFLAGS) \
	  -Mdir $(BUILD) \
	  $(SV_SRCS) $(CPP_SRCS) \
	  -CFLAGS -std=c++17 \
	  -o V$(TOP)

smoke: $(EXE)
	$(EXE) --max-pages $(MAX_PAGES)

parity: $(EXE) $(VECS)
	$(EXE) --vectors $(VECDIR) --max-pages $(MAX_PAGES)

# Synthesis-sized device: same RTL, same vectors, small RAM / out buffer.
parity-small:
	$(MAKE) parity MAX_PAGES=2 OUT_DEPTH=256 BUILD=$(ROOT)/sim/build-small

parity-all: parity parity-small

# Registered-request bridge (Phase C): same C++ harness, tb_bridge_top wraps
# bil_softcpu_req_bridge -> bil_softcpu_top. Separate build dir.
BR_BUILD ?= $(ROOT)/sim/build-bridge
BR_TOP   := tb_bridge_top
BR_EXE   := $(BR_BUILD)/V$(BR_TOP)
BR_SRCS  := $(DUT_SRCS) $(RTL)/bil_softcpu_req_bridge.sv $(TB)/tb_bridge_top.sv

$(BR_EXE): $(BR_SRCS) $(CPP_SRCS) | check-verilator
	@mkdir -p $(BR_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BR_TOP) \
	  -GMAX_PAGES=$(MAX_PAGES) -GOUT_DEPTH=$(OUT_DEPTH) \
	  -Mdir $(BR_BUILD) \
	  $(BR_SRCS) $(CPP_SRCS) \
	  -CFLAGS "-std=c++17 -DBIL_BRIDGE_TB" \
	  -o V$(BR_TOP)

bridge-smoke: $(BR_EXE)
	$(BR_EXE) --max-pages $(MAX_PAGES)

bridge-parity: $(BR_EXE) $(VECS)
	$(BR_EXE) --vectors $(VECDIR) --max-pages $(MAX_PAGES)

# Post-synthesis parity: the netlist that would be placed and routed, simulated
# with Yosys' iCE40 cell models. Config = synth/Makefile defaults.
SYNTH_PAGES ?= 2
SYNTH_OUT   ?= 2048
parity-gate:
	$(MAKE) -C $(ROOT)/synth synth MAX_PAGES=$(SYNTH_PAGES) OUT_DEPTH=$(SYNTH_OUT)
	$(MAKE) parity MAX_PAGES=$(SYNTH_PAGES) OUT_DEPTH=$(SYNTH_OUT) \
	  BUILD=$(ROOT)/sim/build-gate VFLAGS=-DBIL_NETLIST \
	  DUT_SRCS="$(ROOT)/synth/build/ice40_netlist.v $(shell yosys-config --datdir 2>/dev/null || /home/linuxbrew/.linuxbrew/bin/yosys-config --datdir)/ice40/cells_sim.v"

# ---- BilISA ---------------------------------------------------------------
BI_BUILD  ?= $(ROOT)/sim/build-bilisa
BI_PAGES  ?= 16
BI_OUT    ?= 4096
# XL_ARRAY=1 (default for sim): weight-stationary PE array; 0 = legacy scalar tile.
# Architectural BKART2 cycles/digests are identical either way (ADR-0002).
XL_ARRAY  ?= 1
BI_TOP    := bil_bilisa_top
BI_EXE    := $(BI_BUILD)/V$(BI_TOP)
BI_VECDIR := $(TB)/bilisa_vectors
BI_SRCS   := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_bilisa_acct.sv \
	$(RTL)/bil_bilisa_xl_array.sv \
	$(RTL)/bil_bilisa_core.sv \
	$(RTL)/bil_bilisa_mem.sv \
	$(RTL)/bil_bilisa_top.sv

$(BI_EXE): $(BI_SRCS) $(TB)/bilisa_main.cpp | check-verilator
	@mkdir -p $(BI_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BI_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) \
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 -GXL_ARRAY=$(XL_ARRAY) \
	  -Mdir $(BI_BUILD) \
	  $(BI_SRCS) $(TB)/bilisa_main.cpp \
	  -CFLAGS -std=c++17 \
	  -o V$(BI_TOP)

bilisa-smoke: $(BI_EXE)
	$(BI_EXE)

bilisa-parity: $(BI_EXE) $(wildcard $(BI_VECDIR)/*)
	$(BI_EXE) --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES)

# ---- BilISA per-retire lockstep vs the bilkrnl C oracle (read-only link) ----------------
# Same RTL + same TB source as bilisa-parity, built with -DBIL_LOCKSTEP and linked against
# the unmodified bilkrnl C sources (no fork of semantics). Separate build dir; stock bilkrnl
# verify.sh and the SoftISA targets do not depend on this.
BILKRNL_ROOT ?= $(abspath $(ROOT)/../bilkrnl)
ORACLE_DIR   := $(BILKRNL_ROOT)/softcpu/qemu
ORACLE_SRCS  := $(ORACLE_DIR)/bil_bilisa.c $(ORACLE_DIR)/bil_isa.c $(ORACLE_DIR)/sha256.c
DPI_BUILD    ?= $(ROOT)/sim/build-bilisa-dpi
DPI_EXE      := $(DPI_BUILD)/V$(BI_TOP)
DPI_ORACLE   := $(DPI_BUILD)/liboracle.a
CC           ?= cc

$(DPI_ORACLE): $(ORACLE_SRCS) $(wildcard $(ORACLE_DIR)/*.h)
	@mkdir -p $(DPI_BUILD)/oracle
	@for f in $(ORACLE_SRCS); do \
	  $(CC) -O2 -std=c11 -Wall -c -I$(ORACLE_DIR) -o $(DPI_BUILD)/oracle/$$(basename $$f .c).o $$f || exit 1; \
	done
	ar rcs $@ $(DPI_BUILD)/oracle/*.o

$(DPI_EXE): $(BI_SRCS) $(TB)/bilisa_main.cpp $(DPI_ORACLE) | check-verilator
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BI_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) \
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 -GXL_ARRAY=$(XL_ARRAY) \
	  -Mdir $(DPI_BUILD) \
	  $(BI_SRCS) $(TB)/bilisa_main.cpp \
	  -CFLAGS "-std=c++17 -DBIL_LOCKSTEP -I$(ORACLE_DIR)" \
	  -LDFLAGS "$(DPI_ORACLE)" \
	  -o V$(BI_TOP)

bilisa-dpi:
	@if [ ! -f "$(ORACLE_DIR)/bil_bilisa.c" ]; then \
	  echo "bilisa-dpi: SKIP - oracle sources not found at $(ORACLE_DIR) (set BILKRNL_ROOT=...)"; \
	  echo "bilisa-dpi: NO LOCKSTEP CLAIM from this run"; \
	else \
	  $(MAKE) $(DPI_EXE) $(wildcard $(BI_VECDIR)/*) && \
	  $(DPI_EXE) --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES); \
	fi

# BilISA registered-request CSR bridge (host bus wrap). Separate build dir; the bridge
# instantiates bil_bilisa_top, so the direct-port TB above is untouched.
BB_BUILD  ?= $(ROOT)/sim/build-bilisa-bridge
BB_TOP    := bil_bilisa_req_bridge
BB_EXE    := $(BB_BUILD)/V$(BB_TOP)
BB_SRCS   := $(BI_SRCS) $(RTL)/bil_bilisa_req_bridge.sv
BRIDGE_SUBSET ?= all

$(BB_EXE): $(BB_SRCS) $(TB)/bilisa_bridge_main.cpp $(TB)/bilisa_vec.h | check-verilator
	@mkdir -p $(BB_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BB_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) \
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 \
	  -Mdir $(BB_BUILD) \
	  $(BB_SRCS) $(TB)/bilisa_bridge_main.cpp \
	  -CFLAGS -std=c++17 \
	  -o V$(BB_TOP)

bilisa-bridge-smoke: $(BB_EXE)
	$(BB_EXE) -v

bilisa-bridge-parity: $(BB_EXE) $(wildcard $(BI_VECDIR)/*)
	$(BB_EXE) --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES) --subset $(BRIDGE_SUBSET)

# Same vectors on the legacy scalar tile (XL_ARRAY=0), separate build dir.
bilisa-parity-scalar:
	$(MAKE) bilisa-parity XL_ARRAY=0 BI_BUILD=$(ROOT)/sim/build-bilisa-scalar

# Extra tile shapes (odd M/N, ragged 4x4 edges, 16x16) vs host matmul + closed-form cycles.
# Runs on the XL_ARRAY build under test; use XL_ARRAY=0 for the scalar tile.
bilisa-xl-sweep: $(BI_EXE) $(wildcard $(TB)/bilisa_xl_sweep/*)
	python3 $(ROOT)/tools/gen_bilisa_xl_sweep.py --check
	$(BI_EXE) --vectors $(TB)/bilisa_xl_sweep --ram-pages $(BI_PAGES)

bilisa-xl-sweep-scalar:
	$(MAKE) bilisa-xl-sweep XL_ARRAY=0 BI_BUILD=$(ROOT)/sim/build-bilisa-scalar

bilisa-vectors:
	python3 $(ROOT)/tools/gen_bilisa_vectors.py

bilisa-vectors-check:
	python3 $(ROOT)/tools/gen_bilisa_vectors.py --check

vectors:
	python3 $(ROOT)/tools/gen_vectors.py

vectors-check:
	python3 $(ROOT)/tools/gen_vectors.py --check

clean:
	rm -rf $(ROOT)/sim/build $(ROOT)/sim/build-small $(ROOT)/sim/build-gate \
	  $(ROOT)/sim/build-bridge $(ROOT)/sim/build-bilisa $(ROOT)/sim/build-bilisa-dpi \
	  $(ROOT)/sim/build-bilisa-bridge \
	  $(ROOT)/sim/build-bilisa-scalar
