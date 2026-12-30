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
#   make -C sim bilisa-bank-scrub   check 2x2 bank cleanup with a 256-byte output buffer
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
#
# Wishbone / LiteX-facing wrap (docs/litex-sim.md; sim only, no board, LiteX SoC optional):
#   make -C sim wb-adapter        Wishbone protocol checks on bil_softcpu_wb (b2b strobes, ack pulse,
#                                 partial-lane write -> wb_err, idle gating)
#   make -C sim wb-smoke / wb-parity
#                                 SoftISA chamber vectors (RUN+STEP) through bil_softcpu_wb
#   make -C sim bilisa-wb-smoke / bilisa-wb-parity
#                                 BilISA goldens through bil_bilisa_wb (BRIDGE_SUBSET=all|named|chamber7)
#   make -C sim wb-all            wb-adapter + wb-parity + bilisa-wb-parity BRIDGE_SUBSET=chamber7
#   make -C sim litex-sim         LiteX-generated SoC (litex/litex_bil_sim.py) through Verilator;
#                                 SKIPs loudly if LiteX is not importable (LITEX_PYTHON=...)
#   make -C sim litex-vex-magic   LiteX SoC with a VexRiscv (minimal) guest: rv32i firmware
#                                 (soc/vex-magic-fw) probes SoftISA + BilISA MAGIC over Wishbone;
#                                 needs litex + pythondata-cpu-vexriscv + riscv gcc (rv32i), else
#                                 SKIPs loudly (exit 0, "NO VEXRISCV-GUEST CLAIM"). Sim only.
#   make -C sim litex-vex-chamber same SoC, guest firmware (soc/vex-chamber-fw) drives SoftISA
#                                 (14 vectors, RUN+STEP) and BilISA (24 named vectors) through
#                                 BEGIN/RUN/digest/ZEROIZE and checks the goldens; harness re-checks
#                                 the raw values it streams. Same tool needs / SKIP. Sim only.
#
# QEMU <-> board bridge endpoint (sim only; client + proofs live in bilkrnl, docs/qemu-board-bridge.md):
#   make -C sim mmio-server          SoftISA behind Wishbone, word MMIO over loopback TCP
#   make -C sim bilisa-mmio-server   same server around bil_bilisa_wb (MAGIC probe only so far)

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
.PHONY: bilisa-parity-pipe bilisa-dpi-pipe bilisa-parity-pipe-bram bilisa-dpi-pipe-bram
.PHONY: bilisa-bridge-smoke bilisa-bridge-parity
.PHONY: litex-shim wb-adapter wb-smoke wb-parity bilisa-wb-smoke bilisa-wb-parity wb-all litex-sim litex-vex-magic litex-vex-chamber
.PHONY: mmio-server bilisa-mmio-server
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
# XL_BRAM=1 : banked sync-read DP16KD tile storage (bil_bilisa_xl_bram; implies XL_ARRAY).
# Architectural BKART2 cycles/digests are identical either way (ADR-0002).
XL_ARRAY    ?= 1
XL_BRAM     ?= 0
PIPE_SCALAR ?= 0
BI_TOP    := bil_bilisa_top
BI_EXE    := $(BI_BUILD)/V$(BI_TOP)
BI_VECDIR := $(TB)/bilisa_vectors
BI_SRCS   := \
	$(RTL)/bil_sha256.sv \
	$(RTL)/bil_bilisa_acct.sv \
	$(RTL)/bil_bilisa_xl_array.sv \
	$(RTL)/bil_bilisa_xl_bram.sv \
	$(RTL)/bil_bilisa_core.sv \
	$(RTL)/bil_bilisa_mem.sv \
	$(RTL)/bil_bilisa_top.sv

$(BI_EXE): $(BI_SRCS) $(TB)/bilisa_main.cpp | check-verilator
	@mkdir -p $(BI_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BI_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) \
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 -GXL_ARRAY=$(XL_ARRAY) -GXL_BRAM=$(XL_BRAM) \
	  -GPIPE_SCALAR=$(PIPE_SCALAR) \
	  -Mdir $(BI_BUILD) \
	  $(BI_SRCS) $(TB)/bilisa_main.cpp \
	  -CFLAGS -std=c++17 \
	  -o V$(BI_TOP)

bilisa-smoke: $(BI_EXE)
	$(BI_EXE)

bilisa-parity: $(BI_EXE) $(wildcard $(BI_VECDIR)/*)
	$(BI_EXE) --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES)

BANK_BUILD := $(ROOT)/sim/build-bilisa-bank-scrub
.PHONY: bilisa-bank-scrub
bilisa-bank-scrub: $(BANK_BUILD)/Vbilisa_bank_scrub
	$<

$(BANK_BUILD)/Vbilisa_bank_scrub: $(BI_SRCS) $(TB)/bilisa_bank_scrub.sv Makefile | check-verilator
	$(VERILATOR) --binary -Wno-fatal -Wno-PINMISSING --top-module bilisa_bank_scrub \
	  -Mdir $(BANK_BUILD) $(BI_SRCS) $(TB)/bilisa_bank_scrub.sv

bilisa-parity-bram:
	$(MAKE) bilisa-parity XL_ARRAY=1 XL_BRAM=1 BI_BUILD=$(ROOT)/sim/build-bilisa-bram

bilisa-xl-sweep-bram:
	$(MAKE) bilisa-xl-sweep XL_ARRAY=1 XL_BRAM=1 BI_BUILD=$(ROOT)/sim/build-bilisa-bram

bilisa-parity-pipe:
	$(MAKE) bilisa-parity PIPE_SCALAR=1 BI_BUILD=$(ROOT)/sim/build-bilisa-pipe

bilisa-parity-pipe-bram:
	$(MAKE) bilisa-parity PIPE_SCALAR=1 XL_ARRAY=1 XL_BRAM=1 BI_BUILD=$(ROOT)/sim/build-bilisa-pipe-bram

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
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 -GXL_ARRAY=$(XL_ARRAY) -GXL_BRAM=$(XL_BRAM) \
	  -GPIPE_SCALAR=$(PIPE_SCALAR) \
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

bilisa-dpi-pipe:
	$(MAKE) bilisa-dpi PIPE_SCALAR=1 DPI_BUILD=$(ROOT)/sim/build-bilisa-dpi-pipe

bilisa-dpi-pipe-bram:
	$(MAKE) bilisa-dpi PIPE_SCALAR=1 XL_ARRAY=1 XL_BRAM=1 DPI_BUILD=$(ROOT)/sim/build-bilisa-dpi-pipe-bram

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

# ---- Wishbone / LiteX-facing wrap -------------------------------------------------------
# rtl/bil_wb_slave.sv (Wishbone classic slave -> host_*) in front of the existing registered-
# request bridges. Separate build dirs; the targets above are untouched. See docs/litex-sim.md.
WB_SLAVE  := $(RTL)/bil_wb_slave.sv

# Adapter protocol checks (bil_softcpu_wb with its default small params).
WA_BUILD  ?= $(ROOT)/sim/build-wb-adapter
WA_TOP    := bil_softcpu_wb
WA_EXE    := $(WA_BUILD)/V$(WA_TOP)
WA_SRCS   := $(DUT_SRCS) $(RTL)/bil_softcpu_req_bridge.sv $(WB_SLAVE) $(RTL)/bil_softcpu_wb.sv

$(WA_EXE): $(WA_SRCS) $(TB)/wb_adapter_main.cpp | check-verilator
	@mkdir -p $(WA_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(WA_TOP) \
	  -Mdir $(WA_BUILD) \
	  $(WA_SRCS) $(TB)/wb_adapter_main.cpp \
	  -CFLAGS -std=c++17 \
	  -o V$(WA_TOP)

wb-adapter: $(WA_EXE)
	$(WA_EXE)

# SoftISA vectors through Wishbone: same sim_main.cpp, tb_wb_top shim.
WB_BUILD  ?= $(ROOT)/sim/build-wb
WB_TOP    := tb_wb_top
WB_EXE    := $(WB_BUILD)/V$(WB_TOP)
WB_SRCS   := $(DUT_SRCS) $(RTL)/bil_softcpu_req_bridge.sv $(WB_SLAVE) $(RTL)/bil_softcpu_wb.sv \
	$(TB)/tb_wb_top.sv

$(WB_EXE): $(WB_SRCS) $(CPP_SRCS) | check-verilator
	@mkdir -p $(WB_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(WB_TOP) \
	  -GMAX_PAGES=$(MAX_PAGES) -GOUT_DEPTH=$(OUT_DEPTH) \
	  -Mdir $(WB_BUILD) \
	  $(WB_SRCS) $(CPP_SRCS) \
	  -CFLAGS "-std=c++17 -DBIL_WB_TB" \
	  -o V$(WB_TOP)

wb-smoke: $(WB_EXE)
	$(WB_EXE) --max-pages $(MAX_PAGES)

wb-parity: $(WB_EXE) $(VECS)
	$(WB_EXE) --vectors $(VECDIR) --max-pages $(MAX_PAGES)

# BilISA goldens through Wishbone: same bilisa_bridge_main.cpp (-DBIL_WB_TB), tb_bilisa_wb_top shim.
BW_BUILD  ?= $(ROOT)/sim/build-bilisa-wb
BW_TOP    := tb_bilisa_wb_top
BW_EXE    := $(BW_BUILD)/V$(BW_TOP)
BW_SRCS   := $(BI_SRCS) $(RTL)/bil_bilisa_req_bridge.sv $(WB_SLAVE) $(RTL)/bil_bilisa_wb.sv \
	$(TB)/tb_bilisa_wb_top.sv

$(BW_EXE): $(BW_SRCS) $(TB)/bilisa_bridge_main.cpp $(TB)/bilisa_vec.h | check-verilator
	@mkdir -p $(BW_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal \
	  --top-module $(BW_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) \
	  -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 \
	  -Mdir $(BW_BUILD) \
	  $(BW_SRCS) $(TB)/bilisa_bridge_main.cpp \
	  -CFLAGS "-std=c++17 -DBIL_WB_TB" \
	  -o V$(BW_TOP)

bilisa-wb-smoke: $(BW_EXE)
	$(BW_EXE) -v

bilisa-wb-parity: $(BW_EXE) $(wildcard $(BI_VECDIR)/*)
	$(BW_EXE) --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES) --subset $(BRIDGE_SUBSET)

# ---- TCP MMIO servers: sim-side endpoint of the QEMU <-> board bridge ------------------------
# `make -C sim mmio-server`         SoftISA behind Wishbone (tb_wb_top), word MMIO over TCP
# `make -C sim bilisa-mmio-server`  BilISA behind Wishbone (tb_bilisa_wb_top)
# Binary: sim/build-mmio/Vtb_wb_top, sim/build-bilisa-mmio/Vtb_bilisa_wb_top. Run with --port N
# (0 = ephemeral, prints "PORT n"). Protocol: tb/mmio_server_main.cpp header. Sim only.
MS_BUILD  ?= $(ROOT)/sim/build-mmio
MS_EXE    := $(MS_BUILD)/V$(WB_TOP)
$(MS_EXE): $(WB_SRCS) $(TB)/mmio_server_main.cpp | check-verilator
	@mkdir -p $(MS_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal --top-module $(WB_TOP) \
	  -GMAX_PAGES=$(MAX_PAGES) -GOUT_DEPTH=$(OUT_DEPTH) -Mdir $(MS_BUILD) \
	  $(WB_SRCS) $(TB)/mmio_server_main.cpp -CFLAGS "-std=c++17" -o V$(WB_TOP)
mmio-server: $(MS_EXE)
	@echo "built $(MS_EXE)"

BMS_BUILD ?= $(ROOT)/sim/build-bilisa-mmio
BMS_EXE   := $(BMS_BUILD)/V$(BW_TOP)
$(BMS_EXE): $(BW_SRCS) $(TB)/mmio_server_main.cpp | check-verilator
	@mkdir -p $(BMS_BUILD)
	$(VERILATOR) --cc --exe --build -Wall -Wno-fatal --top-module $(BW_TOP) \
	  -GMAX_PAGES=$(BI_PAGES) -GOUT_DEPTH=$(BI_OUT) -GXL_M_MAX=16 -GXL_N_MAX=16 -GXL_K_MAX=64 \
	  -Mdir $(BMS_BUILD) $(BW_SRCS) $(TB)/mmio_server_main.cpp \
	  -CFLAGS "-std=c++17 -DBIL_SERVER_BILISA" -o V$(BW_TOP)
bilisa-mmio-server: $(BMS_EXE)
	@echo "built $(BMS_EXE)"

wb-all: wb-adapter wb-parity
	$(MAKE) bilisa-wb-parity BRIDGE_SUBSET=chamber7

# ---- LiteX-generated SoC through Verilator (optional; needs `pip install litex`) ----------
# soc/litex_bil_sim.py emits a CPU-less LiteX SoC (external Wishbone master -> interconnect ->
# bil_soft @0x8000_0000, bil_bilisa @0x8001_0000). The SAME harnesses as wb-parity /
# bilisa-wb-parity run against it via tb/litex/tb_*_wb_top.sv shims (same module names).
# LITEX_PYTHON defaults to ./.venv-litex/bin/python if present, else python3.
LITEX_PYTHON ?= $(firstword $(wildcard $(ROOT)/.venv-litex/bin/python) python3)
LX_BUILD     ?= $(ROOT)/sim/build-litex
LX_GEN       := $(LX_BUILD)/gen
LX_RTL       := $(foreach f,bil_sha256 bil_softisa_core bil_softcpu_mmio bil_softcpu_top \
	bil_softcpu_req_bridge bil_wb_slave bil_softcpu_wb bil_bilisa_acct bil_bilisa_xl_array \
	bil_bilisa_core bil_bilisa_mem bil_bilisa_top bil_bilisa_req_bridge bil_bilisa_wb,$(RTL)/$(f).sv)
LX_GENV      := $(LX_GEN)/litex_bil_soc.v
LX_VFLAGS    := --cc --exe --build -Wall -Wno-fatal -Wno-COMBDLY -CFLAGS -std=c++17

$(LX_GENV): $(ROOT)/soc/litex_bil_sim.py $(ROOT)/soc/bil_litex.py
	$(LITEX_PYTHON) $(ROOT)/soc/litex_bil_sim.py --build-dir $(LX_GEN)

# litex_server shim self-test (tools/litex_mmio_shim.py): Verilator MMIO server behind LiteX's real
# RemoteServer, shim on LiteX's real RemoteClient. Sim only; a board runs the same shim unchanged.
litex-shim: mmio-server
	@if ! $(LITEX_PYTHON) -c 'import litex' >/dev/null 2>&1; then \
	  echo "litex-shim: SKIP - litex not importable by '$(LITEX_PYTHON)' (see litex-sim)"; exit 0; fi; \
	$(LITEX_PYTHON) $(ROOT)/tools/test_litex_shim.py $(ROOT)/sim/build-mmio/Vtb_wb_top

litex-sim:
	@if ! $(LITEX_PYTHON) -c 'import litex, migen' >/dev/null 2>&1; then \
	  echo "litex-sim: SKIP - litex/migen not importable by '$(LITEX_PYTHON)'"; \
	  echo "litex-sim: install with: python3 -m venv .venv-litex && .venv-litex/bin/pip install litex"; \
	  echo "litex-sim: NO LITEX CLAIM from this run"; \
	else \
	  set -e; \
	  command -v $(VERILATOR) >/dev/null || { echo "litex-sim: verilator missing"; exit 127; }; \
	  $(MAKE) $(LX_GENV); \
	  mkdir -p $(LX_BUILD)/soc $(LX_BUILD)/soft $(LX_BUILD)/bilisa; \
	  echo "== litex SoC memory map / interconnect smoke"; \
	  $(VERILATOR) $(LX_VFLAGS) --top-module litex_bil_soc -Mdir $(LX_BUILD)/soc \
	    $(LX_GENV) $(LX_RTL) $(TB)/litex_soc_main.cpp -o Vlitex_bil_soc; \
	  cd $(LX_GEN) && $(LX_BUILD)/soc/Vlitex_bil_soc; \
	  echo "== SoftISA vectors through LiteX SoC"; \
	  $(VERILATOR) $(LX_VFLAGS) --top-module tb_wb_top -Mdir $(LX_BUILD)/soft \
	    $(TB)/litex/tb_wb_top.sv $(LX_GENV) $(LX_RTL) $(CPP_SRCS) \
	    -CFLAGS -DBIL_WB_TB -o Vtb_wb_top; \
	  cd $(LX_GEN) && $(LX_BUILD)/soft/Vtb_wb_top --vectors $(VECDIR); \
	  echo "== BilISA ($(BRIDGE_SUBSET)) through LiteX SoC"; \
	  $(VERILATOR) $(LX_VFLAGS) --top-module tb_bilisa_wb_top -Mdir $(LX_BUILD)/bilisa \
	    $(TB)/litex/tb_bilisa_wb_top.sv $(LX_GENV) $(LX_RTL) $(TB)/bilisa_bridge_main.cpp \
	    -CFLAGS -DBIL_WB_TB -o Vtb_bilisa_wb_top; \
	  cd $(LX_GEN) && $(LX_BUILD)/bilisa/Vtb_bilisa_wb_top --vectors $(BI_VECDIR) --ram-pages $(BI_PAGES) \
	    --subset $(BRIDGE_SUBSET); \
	fi

# ---- VexRiscv guest probing both MAGICs (optional; litex + vexriscv data + riscv gcc) ----------
# See docs/litex-sim.md. Builds firmware, soc/litex_bil_vex.py SoC, Verilator, runs tb/litex_vex_main.cpp.
LVX_BUILD ?= $(ROOT)/sim/build-litex-vex

LVX_ENV = ROOT=$(ROOT) RTL=$(RTL) TB=$(TB) VERILATOR=$(VERILATOR) LITEX_PYTHON=$(LITEX_PYTHON) \
	  LVX_BUILD=$(LVX_BUILD) RISCV_PREFIX=$(RISCV_PREFIX)

litex-vex-magic:
	@$(LVX_ENV) $(ROOT)/sim/run-litex-vex.sh magic

litex-vex-chamber:
	@$(LVX_ENV) $(ROOT)/sim/run-litex-vex.sh chamber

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
	  $(BANK_BUILD) $(ROOT)/sim/build-bilisa-bram $(ROOT)/sim/build-bilisa-pipe \
	  $(ROOT)/sim/build-bilisa-pipe-bram $(ROOT)/sim/build-bilisa-dpi-pipe \
	  $(ROOT)/sim/build-bilisa-dpi-pipe-bram $(ROOT)/sim/build-bilisa-bridge \
	  $(ROOT)/sim/build-bilisa-scalar $(ROOT)/sim/build-wb-adapter $(ROOT)/sim/build-wb \
	  $(ROOT)/sim/build-bilisa-wb $(ROOT)/sim/build-litex $(ROOT)/sim/build-litex-vex \
	  $(ROOT)/sim/build-mmio $(ROOT)/sim/build-bilisa-mmio
