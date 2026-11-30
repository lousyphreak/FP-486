BUILD := $(abspath .build)
PYTHON ?= python3
ROMS := $(abspath ../../../firmware/roland)

# Nuked-MT32 is the reference for the CPU, LA32 and reverb chip. The patch
# fixes a Windows include path and lets the LA32 read a 1 MiB PCM ROM.
REFERENCE_URL := https://github.com/nukeykt/Nuked-MT32.git
REFERENCE_COMMIT := 5b4e239c68526ae9d7f83eb48fa72bde828330a3
REFERENCE_SRC := $(BUILD)/reference/src
REFERENCE_SOURCES := mt32.cpp la32.cpp rv2.cpp lcd.cpp mame/i8x9x.cpp mame/mcs96.cpp

# Your own ROM images. The control ROM selects the model.
MT32_CONTROL ?= $(ROMS)/mt32/ctrl_mt32_2_04.rom
MT32_PCM ?= $(ROMS)/mt32/pcm_mt32.rom
MT32_REVERB ?= $(ROMS)/mt32/chip-dumps/r15179857.ic13.bin
CM32L_CONTROL ?= $(ROMS)/cm32l/ctrl_cm32l_1_00.rom
CM32L_PCM ?= $(ROMS)/cm32l/pcm_cm32l.rom
CM32L_REVERB ?= $(ROMS)/cm32l/chip-dumps/r15179917.ic19.bin
MT32OLD_CONTROL ?= $(ROMS)/mt32/ctrl_mt32_1_07.rom
MT32OLD_PCM ?= $(MT32_PCM)
MT32OLD_REVERB ?= $(MT32_REVERB)

# Every ROM set: second-generation MT-32, CM-32L, first-generation MT-32.
ROM_ARGS = --rom mt32 "$(MT32_CONTROL)" "$(MT32_PCM)" "$(MT32_REVERB)" \
           --rom cm32l "$(CM32L_CONTROL)" "$(CM32L_PCM)" "$(CM32L_REVERB)" \
           --rom mt32old "$(MT32OLD_CONTROL)" "$(MT32OLD_PCM)" "$(MT32OLD_REVERB)"

.PHONY: reference render
reference: $(BUILD)/reference/reference

$(REFERENCE_SRC)/.patched: sim/reference.patch
	rm -rf "$(REFERENCE_SRC)"
	git clone -q "$(REFERENCE_URL)" "$(REFERENCE_SRC)"
	git -C "$(REFERENCE_SRC)" checkout -q $(REFERENCE_COMMIT)
	git -C "$(REFERENCE_SRC)" apply "$(abspath sim/reference.patch)"
	touch $@

$(BUILD)/reference/reference: $(REFERENCE_SRC)/.patched sim/reference.cpp
	g++ -std=c++17 -O2 -I"$(REFERENCE_SRC)" sim/reference.cpp \
	    $(addprefix $(REFERENCE_SRC)/,$(REFERENCE_SOURCES)) -o $@

# Render the scenarios on every ROM set and check basic playback.
render: $(BUILD)/reference/reference
	$(PYTHON) sim/scenarios.py $< $(BUILD)/render $(ROM_ARGS)

# Block tests add their targets in sim/*.mk.
-include sim/*.mk
