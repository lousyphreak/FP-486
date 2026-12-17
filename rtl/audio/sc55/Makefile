BUILD := $(abspath .build)
VERILATOR ?= verilator
PYTHON ?= python3
JOBS ?= $(shell nproc)
RTL := gp_math.sv h8_532.sv h8_peripherals.sv melps740.sv m37409.sv gp.sv midi_wire.sv sc55.sv

.PHONY: all lint sim validate replay-gp check-gp4-filter
all: lint
lint:
	$(VERILATOR) --lint-only --top-module sc55 $(RTL)
sim: $(BUILD)/sim/Vsc55
validate: sim
	$(PYTHON) sim/validate.py "$(ROM_DIR)" "$(BUILD)" $(CASE) $(if $(REFERENCE_DIR),--reference "$(REFERENCE_DIR)")
replay-gp: $(BUILD)/gp/Vsc55_gp
	model=$$($(PYTHON) sim/roms.py "$(ROM_DIR)" "$(BUILD)/gp/sc55.rom.pack") && \
	    $(BUILD)/gp/Vsc55_gp "$(BUILD)/gp/sc55.rom.pack" "$(REFERENCE_TRACE)" "$(BUILD)/gp-replay.pcm" 288000000 "$$model"

$(BUILD)/sim/Vsc55: $(RTL) sim/rtl.cpp sim/sim_inputs.h
	mkdir -p "$(BUILD)/sim"
	+$(VERILATOR) --cc --exe --build -j $(JOBS) --top-module sc55 --Mdir "$(BUILD)/sim" \
	    $(RTL) "$(abspath sim/rtl.cpp)"

$(BUILD)/gp/Vsc55_gp: gp_math.sv gp.sv sim/replay_gp.cpp sim/sim_inputs.h
	mkdir -p "$(BUILD)/gp"
	+$(VERILATOR) --cc --exe --build -j $(JOBS) --top-module sc55_gp --Mdir "$(BUILD)/gp" \
	    gp_math.sv gp.sv "$(abspath sim/replay_gp.cpp)"

check-gp4-filter: $(BUILD)/gp4-filter/Vsc55_gp4_filter_tb
	$(BUILD)/gp4-filter/Vsc55_gp4_filter_tb

$(BUILD)/gp4-filter/Vsc55_gp4_filter_tb: gp_math.sv sim/gp4_filter_tb.sv sim/gp4_filter_check.cpp
	mkdir -p "$(BUILD)/gp4-filter"
	+$(VERILATOR) --cc --exe --build -j $(JOBS) --top-module sc55_gp4_filter_tb --Mdir "$(BUILD)/gp4-filter" \
	    -CFLAGS -fwrapv gp_math.sv sim/gp4_filter_tb.sv "$(abspath sim/gp4_filter_check.cpp)"
