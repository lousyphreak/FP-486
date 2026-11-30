# LA32, reverb chip and output mix replays against the reference.
#
#   make la32-test       record traces of every scenario (and of the fuzz
#                        cases in sim/la32_test.py) on every ROM set, replay
#                        them on la32_sound with random PCM latency and on
#                        the reverb chip alone, and check the output mix
#   make la32-lint       Verilator lint of the sound chips
#   make la32-mutate     break the RTL on purpose and check the replays fail
#
# The trace recorder is a copy of the reference with sim/la32_trace.patch on
# top of sim/reference.patch, in $(BUILD)/la32/src. The traces, with every
# partial's state, take about 5 GB in $(BUILD)/la32/traces. Both targets
# record them afresh and delete them when they pass; set LA32_KEEP_TRACES=1
# to keep them, and a failing run keeps them for inspection.
LA32_BUILD := $(BUILD)/la32
LA32_SRC := $(LA32_BUILD)/src
LA32_RTL := la32_tables.sv la32.sv mt32_reverb.sv mt32_mix.sv la32_sound.sv
LA32_ROMS = $(ROM_ARGS)
VERILATOR ?= verilator
LA32_SEED ?= 1
LA32_KEEP_TRACES ?=

.PHONY: la32-test la32-lint la32-mutate la32-record

$(LA32_SRC)/.patched: $(REFERENCE_SRC)/.patched sim/la32_trace.patch
	rm -rf "$(LA32_SRC)"
	mkdir -p "$(LA32_BUILD)"
	cp -r "$(REFERENCE_SRC)" "$(LA32_SRC)"
	cd "$(LA32_SRC)" && patch -s -p1 < "$(abspath sim/la32_trace.patch)"
	touch $@

$(LA32_BUILD)/recorder: $(LA32_SRC)/.patched sim/reference.cpp sim/la32_trace.h
	g++ -std=c++17 -O2 -I"$(LA32_SRC)" -I"$(abspath sim)" sim/reference.cpp \
	    $(addprefix $(LA32_SRC)/,$(REFERENCE_SOURCES)) -o $@

$(LA32_BUILD)/sound/Vla32_tb: $(LA32_RTL) sim/la32_tb.sv sim/la32_replay.cpp sim/la32_trace_reader.h
	mkdir -p "$(LA32_BUILD)/sound"
	+$(VERILATOR) --cc --exe --build -j 0 -O3 --top-module la32_tb --Mdir "$(LA32_BUILD)/sound" \
	    -CFLAGS "-O2 -std=c++17" $(LA32_RTL) sim/la32_tb.sv "$(abspath sim/la32_replay.cpp)"

$(LA32_BUILD)/reverb/Vmt32_reverb: mt32_reverb.sv sim/reverb_replay.cpp sim/la32_trace_reader.h
	mkdir -p "$(LA32_BUILD)/reverb"
	+$(VERILATOR) --cc --exe --build -j 0 -O3 --top-module mt32_reverb --Mdir "$(LA32_BUILD)/reverb" \
	    -CFLAGS "-O2 -std=c++17" mt32_reverb.sv "$(abspath sim/reverb_replay.cpp)"

# The same with the ROM from $$readmemh of reverb.hex in the working directory.
$(LA32_BUILD)/reverb-hex/Vmt32_reverb: mt32_reverb.sv sim/reverb_replay.cpp sim/la32_trace_reader.h
	mkdir -p "$(LA32_BUILD)/reverb-hex"
	+$(VERILATOR) --cc --exe --build -j 0 -O3 --top-module mt32_reverb --Mdir "$(LA32_BUILD)/reverb-hex" \
	    -GROM_INIT='"reverb.hex"' -CFLAGS "-O2 -std=c++17" mt32_reverb.sv "$(abspath sim/reverb_replay.cpp)"

$(LA32_BUILD)/mix/Vmt32_mix: mt32_mix.sv sim/la32_mix_test.cpp
	mkdir -p "$(LA32_BUILD)/mix"
	+$(VERILATOR) --cc --exe --build -j 0 -O3 --top-module mt32_mix --Mdir "$(LA32_BUILD)/mix" \
	    -CFLAGS "-O2 -std=c++17" mt32_mix.sv "$(abspath sim/la32_mix_test.cpp)"

la32-lint:
	$(VERILATOR) --lint-only -Wall --top-module la32_sound $(LA32_RTL)

la32-record: $(LA32_BUILD)/recorder $(BUILD)/reference/reference
	$(PYTHON) sim/la32_test.py record --build "$(LA32_BUILD)" --recorder "$(LA32_BUILD)/recorder" \
	    --reference "$(BUILD)/reference/reference" $(LA32_ROMS) $(if $(CASE),--case $(CASE))

la32-test: la32-lint la32-record $(LA32_BUILD)/sound/Vla32_tb $(LA32_BUILD)/reverb/Vmt32_reverb \
           $(LA32_BUILD)/reverb-hex/Vmt32_reverb $(LA32_BUILD)/mix/Vmt32_mix
	$(LA32_BUILD)/mix/Vmt32_mix
	$(PYTHON) sim/la32_test.py replay --build "$(LA32_BUILD)" --seed $(LA32_SEED) $(LA32_ROMS) \
	    $(if $(CASE),--case $(CASE))
	$(LA32_CLEAN_TRACES)

la32-mutate: la32-record
	$(PYTHON) sim/la32_mutate.py --build "$(LA32_BUILD)" $(LA32_ROMS)
	$(LA32_CLEAN_TRACES)

LA32_CLEAN_TRACES = $(if $(LA32_KEEP_TRACES),,rm -rf "$(LA32_BUILD)/traces")
