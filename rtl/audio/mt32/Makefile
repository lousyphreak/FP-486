# Builds the MT-32 family's simulations and their reference. `make synth-test`
# in the repository root runs them (rtl/audio/sim/synth_test.py).
include ../sim/verilate.mk
BUILD := $(abspath .build)
CPU_RTL := mcs96.sv mcs96_cpu.sv mcs96_io.sv
LA32_RTL := la32_tables.sv la32.sv mt32_reverb.sv mt32_mix.sv la32_sound.sv
MEMORIES := ../synth_image_ram.sv ../synth_delay_ram.sv

.PHONY: all lint tests
all: lint
lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module mt32_mcs96 $(CPU_RTL)
	$(VERILATOR) --lint-only -Wall --top-module la32_sound $(LA32_RTL)

tests: $(addprefix $(BUILD)/,reference/reference cpu/cpu_ref cpu/cosim/Vmt32_mcs96 cpu/cpu_fuzz_ref cpu/fuzz/Vmt32_mcs96 \
	la32/recorder la32/sound/Vla32_tb la32/reverb/Vmt32_reverb la32/mix/Vmt32_mix)

# Nuked-MT32 is the reference for the CPU, LA32 and reverb chip. The patch
# fixes a Windows include path and lets the LA32 read a 1 MiB PCM ROM.
REFERENCE_URL := https://github.com/nukeykt/Nuked-MT32.git
REFERENCE_COMMIT := 5b4e239c68526ae9d7f83eb48fa72bde828330a3
REFERENCE_SRC := $(BUILD)/reference/src
BOARD := mt32.cpp la32.cpp rv2.cpp lcd.cpp
REFERENCE_SOURCES := $(BOARD) mame/i8x9x.cpp mame/mcs96.cpp

$(REFERENCE_SRC)/.patched: sim/reference.patch
	rm -rf "$(REFERENCE_SRC)"
	git clone -q "$(REFERENCE_URL)" "$(REFERENCE_SRC)"
	git -C "$(REFERENCE_SRC)" checkout -q $(REFERENCE_COMMIT)
	git -C "$(REFERENCE_SRC)" apply "$(abspath sim/reference.patch)"
	touch $@

$(BUILD)/reference/reference: $(REFERENCE_SRC)/.patched sim/reference.cpp
	g++ -std=c++17 -O2 -I"$(REFERENCE_SRC)" sim/reference.cpp $(addprefix $(REFERENCE_SRC)/,$(REFERENCE_SOURCES)) -o $@

# The 8098 in lockstep with the reference's MAME CPU. cpu_ref is the reference
# with trace hooks. The co-simulation compiles the reference's board code
# against cpu_shim.h in place of MAME's i8x9x.h.
CPU_SRC := $(BUILD)/cpu/src
$(CPU_SRC)/.patched: $(REFERENCE_SRC)/.patched sim/cpu_reference.patch
	rm -rf "$(CPU_SRC)"
	mkdir -p "$(BUILD)/cpu"
	cp -r "$(REFERENCE_SRC)" "$(CPU_SRC)"
	cd "$(CPU_SRC)" && patch -s -p1 < "$(abspath sim/cpu_reference.patch)"
	touch $@

$(BUILD)/cpu/cpu_ref: $(CPU_SRC)/.patched sim/cpu_run.cpp
	g++ -std=c++17 -O2 -I"$(CPU_SRC)" sim/cpu_run.cpp $(addprefix $(CPU_SRC)/,$(REFERENCE_SOURCES)) -o $@

$(BUILD)/cpu/cosim-src/.copied: $(CPU_SRC)/.patched sim/cpu_shim.h
	rm -rf $(@D)
	mkdir -p $(@D)/mame
	cp $(CPU_SRC)/*.h $(addprefix $(CPU_SRC)/,$(BOARD)) $(@D)/
	cp $(CPU_SRC)/mame/emu.h $(@D)/mame/
	cp sim/cpu_shim.h $(@D)/mame/i8x9x.h
	touch $@

$(BUILD)/cpu/cosim/Vmt32_mcs96: $(BUILD)/cpu/cosim-src/.copied sim/cpu_run.cpp sim/cpu_shim.cpp $(CPU_RTL)
	mkdir -p $(@D)
	+$(VERILATE) --top-module mt32_mcs96 --Mdir $(@D) $(CPU_RTL) -CFLAGS "-DCPU_COSIM -I$(BUILD)/cpu/cosim-src" \
	    $(abspath sim/cpu_run.cpp sim/cpu_shim.cpp) $(addprefix $(BUILD)/cpu/cosim-src/,$(BOARD))

# Random programs on MAME's core and the RTL, on a 64 KiB RAM board.
$(BUILD)/cpu/fuzz-ref-src/.copied: $(CPU_SRC)/.patched sim/cpu_fuzz_board.h sim/cpu_shim.h
	rm -rf "$(BUILD)/cpu/fuzz-ref-src" "$(BUILD)/cpu/fuzz-rtl-src"
	mkdir -p "$(BUILD)/cpu/fuzz-ref-src/mame" "$(BUILD)/cpu/fuzz-rtl-src/mame"
	cp sim/cpu_fuzz_board.h "$(BUILD)/cpu/fuzz-ref-src/mt32.h"
	cp sim/cpu_fuzz_board.h "$(BUILD)/cpu/fuzz-rtl-src/mt32.h"
	cp $(CPU_SRC)/mame/* "$(BUILD)/cpu/fuzz-ref-src/mame/"
	cp $(CPU_SRC)/mame/emu.h "$(BUILD)/cpu/fuzz-rtl-src/mame/"
	cp sim/cpu_shim.h "$(BUILD)/cpu/fuzz-rtl-src/mame/i8x9x.h"
	touch $@

$(BUILD)/cpu/cpu_fuzz_ref: $(BUILD)/cpu/fuzz-ref-src/.copied sim/cpu_fuzz.cpp
	g++ -std=c++17 -O2 -I"$(BUILD)/cpu/fuzz-ref-src" sim/cpu_fuzz.cpp $(addprefix $(BUILD)/cpu/fuzz-ref-src/mame/,i8x9x.cpp mcs96.cpp) -o $@

$(BUILD)/cpu/fuzz/Vmt32_mcs96: $(BUILD)/cpu/fuzz-ref-src/.copied sim/cpu_fuzz.cpp sim/cpu_shim.cpp $(CPU_RTL)
	mkdir -p $(@D)
	+$(VERILATE) --top-module mt32_mcs96 --Mdir $(@D) $(CPU_RTL) -CFLAGS "-DCPU_COSIM -I$(BUILD)/cpu/fuzz-rtl-src" \
	    $(abspath sim/cpu_fuzz.cpp sim/cpu_shim.cpp)

# The sound chips. The recorder is the reference with a trace of the CPU's
# accesses to them and of every partial's state.
LA32_SRC := $(BUILD)/la32/src
$(LA32_SRC)/.patched: $(REFERENCE_SRC)/.patched sim/la32_trace.patch
	rm -rf "$(LA32_SRC)"
	mkdir -p "$(BUILD)/la32"
	cp -r "$(REFERENCE_SRC)" "$(LA32_SRC)"
	cd "$(LA32_SRC)" && patch -s -p1 < "$(abspath sim/la32_trace.patch)"
	touch $@

$(BUILD)/la32/recorder: $(LA32_SRC)/.patched sim/reference.cpp sim/la32_trace.h
	g++ -std=c++17 -O2 -I"$(LA32_SRC)" -I"$(abspath sim)" sim/reference.cpp $(addprefix $(LA32_SRC)/,$(REFERENCE_SOURCES)) -o $@

$(BUILD)/la32/sound/Vla32_tb: $(LA32_RTL) $(MEMORIES) sim/la32_tb.sv sim/la32_replay.cpp sim/la32_trace_reader.h
	mkdir -p $(@D)
	+$(VERILATE) --top-module la32_tb --Mdir $(@D) $(LA32_RTL) $(MEMORIES) sim/la32_tb.sv $(abspath sim/la32_replay.cpp)

$(BUILD)/la32/reverb/Vmt32_reverb: mt32_reverb.sv $(MEMORIES) sim/reverb_tb.sv sim/reverb_replay.cpp sim/la32_trace_reader.h
	mkdir -p $(@D)
	+$(VERILATE) --top-module reverb_tb --prefix Vmt32_reverb --Mdir $(@D) mt32_reverb.sv $(MEMORIES) sim/reverb_tb.sv $(abspath sim/reverb_replay.cpp)

$(BUILD)/la32/mix/Vmt32_mix: mt32_mix.sv sim/la32_mix_test.cpp
	mkdir -p $(@D)
	+$(VERILATE) --top-module mt32_mix --Mdir $(@D) mt32_mix.sv $(abspath sim/la32_mix_test.cpp)
