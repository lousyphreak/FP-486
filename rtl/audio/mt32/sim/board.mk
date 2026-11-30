# The MT-32 board module against the reference renderer.
BOARD_RTL := mt32.sv mcs96.sv mcs96_cpu.sv mcs96_io.sv la32_sound.sv la32.sv la32_tables.sv \
	mt32_reverb.sv mt32_mix.sv

.PHONY: board-test
board-test: $(BUILD)/board/obj/Vmt32 $(BUILD)/reference/reference
	$(PYTHON) sim/board_test.py $< $(BUILD)/reference/reference $(BUILD)/board/test \
	    --rom mt32 "$(MT32_CONTROL)" "$(MT32_PCM)" "$(MT32_REVERB)" \
	    --rom cm32l "$(CM32L_CONTROL)" "$(CM32L_PCM)" "$(CM32L_REVERB)"

$(BUILD)/board/obj/Vmt32: $(BOARD_RTL) sim/board_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 16 -O3 --top-module mt32 --Mdir $(@D) $(BOARD_RTL) $(abspath sim/board_tb.cpp)
