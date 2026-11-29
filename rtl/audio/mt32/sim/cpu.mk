# Lockstep co-simulation of the 8098 core (mcs96*.sv) against the MAME CPU in
# Nuked-MT32. Included by the Makefile.
#
#   make cpu-lint     Verilator lint of the CPU
#   make cpu-test     MT-32 and CM-32L ROMs, all scenarios: traces and PCM
#   make cpu-fuzz     random and directed programs against MAME's core
#   make cpu-mutate   deliberately broken CPUs must fail the test
VERILATOR ?= verilator
CPU_BUILD := $(BUILD)/cpu
CPU_SRC := $(CPU_BUILD)/src
CPU_RTL := mcs96.sv mcs96_cpu.sv mcs96_io.sv
CPU_BOARD := mt32.cpp la32.cpp rv2.cpp lcd.cpp
CPU_JOBS ?= $(shell nproc)

.PHONY: cpu-lint cpu-test cpu-mutate cpu-ref cpu-cosim cpu-fuzz
cpu-lint:
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module mt32_mcs96 $(CPU_RTL)

# Our copy of the reference with the trace hooks on top of reference.patch.
$(CPU_SRC)/.patched: $(REFERENCE_SRC)/.patched sim/reference.patch sim/cpu_reference.patch
	rm -rf "$(CPU_SRC)"
	git clone -q "$(REFERENCE_SRC)" "$(CPU_SRC)"
	git -C "$(CPU_SRC)" checkout -q $(REFERENCE_COMMIT)
	git -C "$(CPU_SRC)" apply "$(abspath sim/reference.patch)"
	git -C "$(CPU_SRC)" apply "$(abspath sim/cpu_reference.patch)"
	touch $@

# Captures the uninitialized LA32 ram2 of an unmodified reference run.
$(CPU_BUILD)/cpu_ram2_probe.so: $(REFERENCE_SRC)/.patched sim/cpu_ram2_probe.cpp
	mkdir -p "$(CPU_BUILD)"
	g++ -std=c++17 -O2 -shared -fPIC -Wno-invalid-offsetof -I"$(REFERENCE_SRC)" sim/cpu_ram2_probe.cpp -o $@

cpu-ref: $(CPU_BUILD)/cpu_ref
$(CPU_BUILD)/cpu_ref: $(CPU_SRC)/.patched sim/cpu_run.cpp
	g++ -std=c++17 -O2 -I"$(CPU_SRC)" sim/cpu_run.cpp \
	    $(addprefix $(CPU_SRC)/,$(CPU_BOARD) mame/i8x9x.cpp mame/mcs96.cpp) -o $@

# The co-simulation compiles the board code against cpu_shim.h in place of
# MAME's i8x9x.h.
$(CPU_BUILD)/cosim-src/.copied: $(CPU_SRC)/.patched sim/cpu_shim.h
	rm -rf "$(CPU_BUILD)/cosim-src"
	mkdir -p "$(CPU_BUILD)/cosim-src/mame"
	cp $(CPU_SRC)/*.h $(addprefix $(CPU_SRC)/,$(CPU_BOARD)) "$(CPU_BUILD)/cosim-src/"
	cp $(CPU_SRC)/mame/emu.h "$(CPU_BUILD)/cosim-src/mame/"
	cp sim/cpu_shim.h "$(CPU_BUILD)/cosim-src/mame/i8x9x.h"
	touch $@

# Build a co-simulation from RTL sources in a directory: $(1) output dir, $(2) RTL dir.
define cpu_cosim_rule
$(1)/Vmt32_mcs96: $(CPU_BUILD)/cosim-src/.copied sim/cpu_run.cpp sim/cpu_shim.cpp $(addprefix $(2)/,$(CPU_RTL))
	mkdir -p "$(1)"
	+$(VERILATOR) --cc --exe --build -j $(CPU_JOBS) -O3 --x-assign fast --x-initial fast \
	    --top-module mt32_mcs96 --Mdir "$(1)" $(addprefix $(abspath $(2))/,$(CPU_RTL)) \
	    -CFLAGS "-std=c++17 -O2 -DCPU_COSIM -I$(CPU_BUILD)/cosim-src" \
	    $(abspath sim/cpu_run.cpp) $(abspath sim/cpu_shim.cpp) \
	    $(addprefix $(CPU_BUILD)/cosim-src/,$(CPU_BOARD))
endef
$(eval $(call cpu_cosim_rule,$(CPU_BUILD)/cosim,.))

cpu-cosim: $(CPU_BUILD)/cosim/Vmt32_mcs96

CPU_ROM_ARGS = --rom mt32 "$(MT32_CONTROL)" "$(MT32_PCM)" "$(MT32_REVERB)" \
               --rom cm32l "$(CM32L_CONTROL)" "$(CM32L_PCM)" "$(CM32L_REVERB)"

CPU_TEST_DEPS = $(CPU_BUILD)/cpu_ref $(CPU_BUILD)/cpu_ram2_probe.so $(BUILD)/reference/reference
CPU_TEST_ARGS = --jobs $(CPU_JOBS) --tracer $(CPU_BUILD)/cpu_ref --probe $(CPU_BUILD)/cpu_ram2_probe.so \
                --reference $(BUILD)/reference/reference $(CPU_ROM_ARGS)

cpu-test: $(CPU_BUILD)/cosim/Vmt32_mcs96 $(CPU_TEST_DEPS)
	$(PYTHON) sim/cpu_test.py $(CPU_TEST_ARGS) --build "$(CPU_BUILD)/test" \
	    --cosim $(CPU_BUILD)/cosim/Vmt32_mcs96 $(if $(CASE),--case $(CASE))

cpu-mutate: $(CPU_BUILD)/cosim-src/.copied $(CPU_TEST_DEPS)
	$(PYTHON) sim/cpu_mutate.py $(CPU_TEST_ARGS) --build "$(CPU_BUILD)/mutate" \
	    --verilator "$(VERILATOR)" --cosim-src "$(CPU_BUILD)/cosim-src"

# Random programs against MAME's core on a 64 KiB RAM board (cpu_fuzz.cpp).
CPU_FUZZ_SEEDS ?= 2000
CPU_FUZZ_DIRECTED ?= 400
CPU_FUZZ_STEPS ?= 200000
$(CPU_BUILD)/fuzz-ref-src/.copied: $(CPU_SRC)/.patched sim/cpu_fuzz_board.h
	rm -rf "$(CPU_BUILD)/fuzz-ref-src" "$(CPU_BUILD)/fuzz-rtl-src"
	mkdir -p "$(CPU_BUILD)/fuzz-ref-src/mame" "$(CPU_BUILD)/fuzz-rtl-src/mame"
	cp sim/cpu_fuzz_board.h "$(CPU_BUILD)/fuzz-ref-src/mt32.h"
	cp sim/cpu_fuzz_board.h "$(CPU_BUILD)/fuzz-rtl-src/mt32.h"
	cp $(CPU_SRC)/mame/* "$(CPU_BUILD)/fuzz-ref-src/mame/"
	cp $(CPU_SRC)/mame/emu.h "$(CPU_BUILD)/fuzz-rtl-src/mame/"
	cp sim/cpu_shim.h "$(CPU_BUILD)/fuzz-rtl-src/mame/i8x9x.h"
	touch $@

$(CPU_BUILD)/cpu_fuzz_ref: $(CPU_BUILD)/fuzz-ref-src/.copied sim/cpu_fuzz.cpp
	g++ -std=c++17 -O2 -I"$(CPU_BUILD)/fuzz-ref-src" sim/cpu_fuzz.cpp \
	    $(CPU_BUILD)/fuzz-ref-src/mame/i8x9x.cpp $(CPU_BUILD)/fuzz-ref-src/mame/mcs96.cpp -o $@

$(CPU_BUILD)/fuzz/Vmt32_mcs96: $(CPU_BUILD)/fuzz-ref-src/.copied sim/cpu_fuzz.cpp sim/cpu_shim.cpp $(CPU_RTL)
	mkdir -p "$(CPU_BUILD)/fuzz"
	+$(VERILATOR) --cc --exe --build -j $(CPU_JOBS) -O3 --x-assign fast --x-initial fast \
	    --top-module mt32_mcs96 --Mdir "$(CPU_BUILD)/fuzz" $(abspath $(CPU_RTL)) \
	    -CFLAGS "-std=c++17 -O2 -DCPU_COSIM -I$(CPU_BUILD)/fuzz-rtl-src" \
	    $(abspath sim/cpu_fuzz.cpp) $(abspath sim/cpu_shim.cpp)

cpu-fuzz: $(CPU_BUILD)/fuzz/Vmt32_mcs96 $(CPU_BUILD)/cpu_fuzz_ref
	$(PYTHON) sim/cpu_fuzz.py --jobs $(CPU_JOBS) --seeds $(CPU_FUZZ_SEEDS) --directed $(CPU_FUZZ_DIRECTED) \
	    --steps $(CPU_FUZZ_STEPS) --build "$(CPU_BUILD)/fuzz-programs" \
	    --rtl $(CPU_BUILD)/fuzz/Vmt32_mcs96 --ref $(CPU_BUILD)/cpu_fuzz_ref
