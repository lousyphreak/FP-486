# Builds the SC-55's simulations. `make synth-test` in the repository root runs
# them (rtl/audio/sim/synth_test.py).
include ../sim/verilate.mk
PYTHON ?= python3
BUILD := $(abspath .build)
# The memories that the synth host shares between the synths.
MEMORIES := $(addprefix ../,synth_work_ram.sv synth_image_ram.sv synth_delay_ram.sv)
RTL := ../synth_rate.sv gp_math.sv gp_microcode.sv h8_532.sv h8_peripherals.sv melps740.sv m37409.sv gp.sv midi_wire.sv sc55.sv
GP_RTL := gp_math.sv gp_microcode.sv ../synth_delay_ram.sv gp.sv sim/gp_tb.sv

.PHONY: all lint tests replay-gp
all: lint
lint:
	$(VERILATOR) --lint-only --top-module sc55 $(RTL)

tests: $(BUILD)/core/Vsc55 $(BUILD)/sub-ram/Vsub_ram_tb $(BUILD)/gp/Vsc55_gp_tb $(BUILD)/gp4-filter/Vsc55_gp_tb \
	$(BUILD)/nuked-sc55/build/nuked-sc55-render

# A slower fabric clock than the board's skips idle clocks of long scenarios.
# The core's CPUs and audio keep their rates. The synth host's test runs the
# core at 100 MHz.
$(BUILD)/core/Vsc55: $(RTL) $(MEMORIES) sim/sc55_tb.sv sim/rtl.cpp sim/sim_inputs.h
	mkdir -p $(@D)
	+$(VERILATE) --top-module sc55_tb -GCLOCK_HZ=75000000 --prefix Vsc55 --Mdir $(@D) $(RTL) $(MEMORIES) sim/sc55_tb.sv $(abspath sim/rtl.cpp)

$(BUILD)/sub-ram/Vsub_ram_tb: $(RTL) sim/sub_ram_tb.sv sim/sub_ram_tb.cpp
	mkdir -p $(@D)
	+$(VERILATE) --top-module sub_ram_tb --Mdir $(@D) $(RTL) sim/sub_ram_tb.sv $(abspath sim/sub_ram_tb.cpp)

$(BUILD)/gp/Vsc55_gp_tb: $(GP_RTL) sim/replay_gp.cpp sim/sim_inputs.h
	mkdir -p $(@D)
	+$(VERILATE) --top-module sc55_gp_tb --Mdir $(@D) $(GP_RTL) $(abspath sim/replay_gp.cpp)

$(BUILD)/gp4-filter/Vsc55_gp_tb: $(GP_RTL) sim/gp4_filter_check.cpp
	mkdir -p $(@D)
	+$(VERILATE) --top-module sc55_gp_tb --Mdir $(@D) -CFLAGS -fwrapv $(GP_RTL) $(abspath sim/gp4_filter_check.cpp)

# The reference for the GP, with a trace of its bus accesses and output.
NUKED_URL := https://github.com/jcmoyer/Nuked-SC55.git
NUKED_COMMIT := 66d12727cc43000d38094aaf2f76dc30cc93f448
NUKED := $(BUILD)/nuked-sc55
$(NUKED)/build/nuked-sc55-render: sim/reference_gp_trace.patch
	rm -rf "$(NUKED)"
	git clone -q "$(NUKED_URL)" "$(NUKED)"
	git -C "$(NUKED)" checkout -q --detach $(NUKED_COMMIT)
	git -C "$(NUKED)" apply "$(abspath $<)"
	cmake -S "$(NUKED)" -B "$(NUKED)/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_DISABLE_FIND_PACKAGE_SDL2=TRUE > "$(NUKED)/build.log"
	cmake --build "$(NUKED)/build" -j $(JOBS) --target nuked-sc55-render >> "$(NUKED)/build.log"

# Replays a trace of your own, for example of a whole song (README.md).
replay-gp: $(BUILD)/gp/Vsc55_gp_tb
	model=$$($(PYTHON) sim/roms.py "$(ROM_DIR)" "$(BUILD)/gp/sc55.rom.pack") && \
	    $(BUILD)/gp/Vsc55_gp_tb "$(BUILD)/gp/sc55.rom.pack" "$(REFERENCE_TRACE)" "$(BUILD)/gp-replay.pcm" 288000000 "$$model" $(WAVE_WAIT)
