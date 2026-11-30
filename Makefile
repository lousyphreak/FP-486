VIVADO ?= vivado
UBERDDR3_DIR ?= UberDDR3
WB_MHZ ?= 100
ifeq ($(WB_MHZ),120)
CPU_DIV ?= 3
ALLOW_OVERCLOCK ?= $(if $(filter 3,$(CPU_DIV)),1,0)
RAM_CACHE ?= combine
else
CPU_DIV ?= $(if $(filter 100,$(WB_MHZ)),3,6)
RAM_CACHE ?= assoc
endif
ALLOW_OVERCLOCK ?= 0
BITSTREAM := build/wb-$(WB_MHZ)-div-$(CPU_DIV)$(if $(filter 1,$(ALLOW_OVERCLOCK)),-oc)-cache-$(RAM_CACHE)/qmtech_486.bit
OPL3_PKG := rtl/audio/opl3/opl3_pkg.sv
RTL := $(OPL3_PKG) $(filter-out $(OPL3_PKG),$(sort $(wildcard rtl/audio/opl3/*.sv)))
RTL += $(addprefix rtl/,board/memory_map_pkg.sv board/qmtech_486.sv board/qmtech_clocks.sv \
	bus/wb_mem_decode.sv bus/wb_io_decode.sv bus/wb_ram_arbiter.sv cpu/cpu486_wishbone.sv \
	memory/rom_shadow.sv memory/ddr3_ram.sv memory/ddr_arbiter.sv memory/ddr_write_buffer.sv memory/ram_cache.sv \
	io/dual_pic.sv io/pic8259.sv io/pit8254.sv io/pit_counter.sv io/pc_rtc.sv io/isa_dma.sv \
	io/i8042.sv io/ps2_host.sv io/led_pwm.sv io/uart16550.sv io/uart16550_line.sv \
	io/sbpro_mixer.sv io/sbpro_fm.sv io/sbpro_dsp.sv io/mpu401.sv io/midi_port.sv \
	audio/pc_speaker_audio.sv audio/hdmi_audio.sv \
	audio/synth_host.sv audio/synth_rom_cache.sv audio/synth_resampler.sv \
	storage/sd_link.sv storage/sd_host.sv storage/sd_disk.sv \
	debug/ram_counters.sv)
SC55_RTL := $(addprefix rtl/audio/sc55/,gp_math.sv h8_532.sv h8_peripherals.sv melps740.sv m37409.sv gp.sv midi_wire.sv sc55.sv)
RTL += $(SC55_RTL)
MT32_RTL := $(addprefix rtl/audio/mt32/,mt32.sv mcs96.sv mcs96_cpu.sv mcs96_io.sv la32_sound.sv la32.sv \
	la32_tables.sv mt32_reverb.sv mt32_mix.sv)
RTL += $(MT32_RTL)
RTL += $(wildcard rtl/video/hdmi/*.sv) rtl/video/vga_types.sv \
       rtl/video/vga_registers.sv rtl/video/vesa_registers.sv rtl/video/vga_memory.sv rtl/video/vga_scanout.sv \
       rtl/video/vga_display.sv
DDR3_RTL := $(addprefix $(UBERDDR3_DIR)/rtl/,ddr3_top.v ddr3_controller.v ddr3_phy.v)
SEABIOS := firmware/seabios
SEABIOS_OUT := $(abspath build/seabios)
BOOT_MEM := build/bios/boot.mem build/bios/vga.mem

.PHONY: all bios bitstream pico dos midi-test mpu-test mpu-mutate cache-test shadow-test arbiter-test resampler-test synth-test

all: bios

bios: $(BOOT_MEM)

bitstream: $(BITSTREAM)

# DOS tools, built with Open Watcom (WATCOM, default /opt/watcom).
WATCOM ?= /opt/watcom
dos: build/dos/SYNTH.EXE

build/dos/SYNTH.EXE: firmware/dos/synth.c
	mkdir -p $(@D)
	cd $(@D) && WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$$PATH \
	    wcl -q -bt=dos -ms -3 -os -wx -we -fe=SYNTH.EXE $(abspath $<)

pico:
	cmake -S firmware/pico -B build/pico
	+cmake --build build/pico

MIDI_TB_RTL := rtl/io/sbpro_dsp.sv rtl/io/mpu401.sv rtl/io/midi_port.sv rtl/io/sim/midi_tb.sv

midi-test: build/midi-tb/Vmidi_tb
	$<

build/midi-tb/Vmidi_tb: $(MIDI_TB_RTL) rtl/io/sim/midi_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module midi_tb --Mdir $(@D) $(MIDI_TB_RTL) $(abspath rtl/io/sim/midi_tb.cpp)

# The MPU-401 against DOSBox Staging's MPU-401 (GPL-2.0-or-later), fetched at
# release v0.83.1 and checked, and compiled into the testbench. The main runs
# use a 2 MHz clock so that MPU ticks come often; a shorter set runs at the
# board's 100 MHz. Runs go in parallel. mpu-mutate breaks the RTL on purpose
# and checks that the testbench notices each change.
MPU_REF_COMMIT := 8888ea1b2578a0ee099600eb6aba1eb85542078f
MPU_REF_SHA256 := ac376b20587e98413dbab573759d053bc0da6efd28c092d2dd5afdf0b1c15dde
MPU_REF := build/mpu-tb/reference/mpu401.cpp
MPU_REF_STUBS := config/setup.h cpu/cpu.h dosbox.h hardware/pic.h hardware/port.h midi/midi.h utils/math_utils.h mpu401.h
MPU_TB_RTL := rtl/io/mpu401.sv rtl/io/sim/mpu_tb.sv
MPU_SCENARIOS := uart reset song tempo clock counters send stop conductor backpressure
MPU_FAST_SCENARIOS := uart reset song clock send stop backpressure
MPU_FUZZ_SEEDS ?= 1 2 3 4 5 6 7 8
MPU_FUZZ_ACCESSES ?= 40000
MPU_JOBS ?= $(shell nproc)

mpu-test: build/mpu-tb/2000000/Vmpu_tb build/mpu-tb/100000000/Vmpu_tb
	{ printf '2000000 %s\n' $(MPU_SCENARIOS); printf '2000000 fuzz %s $(MPU_FUZZ_ACCESSES)\n' $(MPU_FUZZ_SEEDS); \
	  printf '100000000 %s\n' $(MPU_FAST_SCENARIOS); echo '100000000 fuzz 99 4000'; } | \
	    xargs -P $(MPU_JOBS) -L 1 sh -c 'exec build/mpu-tb/$$0/Vmpu_tb "$$@"'

mpu-mutate: $(MPU_REF)
	python3 rtl/io/sim/mpu_mutate.py --build build/mpu-tb

$(MPU_REF):
	mkdir -p $(@D) $(addprefix $(@D)/stub/,$(sort $(dir $(MPU_REF_STUBS))))
	touch $(addprefix $(@D)/stub/,$(MPU_REF_STUBS))
	curl -sSfL -o $@.tmp https://raw.githubusercontent.com/dosbox-staging/dosbox-staging/$(MPU_REF_COMMIT)/src/hardware/audio/mpu401.cpp
	echo "$(MPU_REF_SHA256)  $@.tmp" | sha256sum -c --quiet
	mv $@.tmp $@

build/mpu-tb/%/Vmpu_tb: $(MPU_TB_RTL) rtl/io/sim/mpu_tb.cpp rtl/io/sim/mpu_dosbox.h $(MPU_REF)
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module mpu_tb -GCLOCK_HZ=$* --Mdir $(@D) \
	    -CFLAGS "-O2 -DCLOCK_HZ=$* -I$(abspath rtl/io/sim) -I$(abspath $(dir $(MPU_REF))) -I$(abspath $(dir $(MPU_REF))stub)" \
	    $(MPU_TB_RTL) $(abspath rtl/io/sim/mpu_tb.cpp)

# A 64-line cache forces evictions. 16,384 lines in two ways matches the board.
CACHE_TB_RTL := rtl/board/memory_map_pkg.sv rtl/memory/sim/xpm_memory_sdpram.sv rtl/memory/ddr_write_buffer.sv \
	rtl/memory/ram_cache.sv rtl/memory/sim/ram_cache_tb.sv
CACHE_TB_LINES := 64 16384

cache-test: $(foreach lines,$(CACHE_TB_LINES),build/cache-tb-$(lines)/Vram_cache_tb)
	set -e; $(foreach lines,$(CACHE_TB_LINES),echo "$(lines) lines:"; build/cache-tb-$(lines)/Vram_cache_tb;)

ARBITER_TB_RTL := rtl/memory/ddr_arbiter.sv rtl/memory/sim/ddr_arbiter_tb.sv

arbiter-test: build/arbiter-tb/Vddr_arbiter_tb
	$<

build/arbiter-tb/Vddr_arbiter_tb: $(ARBITER_TB_RTL) rtl/memory/sim/ddr_arbiter_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module ddr_arbiter_tb --Mdir $(@D) \
	    $(ARBITER_TB_RTL) $(abspath rtl/memory/sim/ddr_arbiter_tb.cpp)

resampler-test: build/resampler-tb/Vsynth_resampler
	$< rtl/audio/synth_resampler.mem

build/resampler-tb/Vsynth_resampler: rtl/audio/synth_resampler.sv rtl/audio/synth_resampler.mem rtl/audio/sim/synth_resampler_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module synth_resampler --Mdir $(@D) \
	    -GCOEFFICIENT_FILE='"$(abspath rtl/audio/synth_resampler.mem)"' \
	    rtl/audio/synth_resampler.sv $(abspath rtl/audio/sim/synth_resampler_tb.cpp)

# Uses your own ROM dumps: SC-55 directories as in rtl/audio/sc55/README.md,
# and MT-32 family control, PCM and reverb ROMs as in rtl/audio/mt32/README.md.
# Runs each SC-55 at typical and 200-clock DDR3 latency with the core's
# playback checks, and each MT-32 family model against the Nuked-MT32
# reference, byte for byte.
SC55_ROMS ?= $(wildcard firmware/roland/sc55/mk1-v1.21 firmware/roland/sc55/mk2-v1.01 firmware/roland/sc55/st-v1.01)
SC55_CASES ?= gm-note polyphony
LA32_ROMS ?= mt32 firmware/roland/mt32/ctrl_mt32_2_04.rom firmware/roland/mt32/pcm_mt32.rom \
	firmware/roland/mt32/chip-dumps/r15179857.ic13.bin \
	cm32l firmware/roland/cm32l/ctrl_cm32l_1_00.rom firmware/roland/cm32l/pcm_cm32l.rom \
	firmware/roland/cm32l/chip-dumps/r15179917.ic19.bin \
	mt32old firmware/roland/mt32/ctrl_mt32_1_07.rom firmware/roland/mt32/pcm_mt32.rom \
	firmware/roland/mt32/chip-dumps/r15179857.ic13.bin
SYNTH_HOST_TB_RTL := rtl/board/memory_map_pkg.sv $(SC55_RTL) $(MT32_RTL) rtl/audio/synth_rom_cache.sv \
	rtl/audio/synth_host.sv rtl/audio/sim/synth_host_tb.sv

synth-test: build/synth-host-tb/Vsynth_host_tb
	$(MAKE) -C rtl/audio/mt32 reference
	python3 rtl/audio/sim/synth_host_test.py $< build/synth-host-tb/run $(foreach rom,$(SC55_ROMS),--rom $(rom)) \
	    $(foreach case,$(SC55_CASES),--case $(case)) --reference rtl/audio/mt32/.build/reference/reference \
	    $(foreach i,1 5 9,--la32 $(wordlist $(i),$(shell expr $(i) + 3),$(LA32_ROMS))) --latency typ --latency 200

build/synth-host-tb/Vsynth_host_tb: $(SYNTH_HOST_TB_RTL) rtl/audio/sim/synth_host_tb.cpp rtl/audio/sc55/sim/sim_inputs.h
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 24 -O3 --top-module synth_host_tb --Mdir $(@D) \
	    -CFLAGS "-O2 -I$(abspath rtl/audio/sc55/sim)" $(SYNTH_HOST_TB_RTL) $(abspath rtl/audio/sim/synth_host_tb.cpp)

SHADOW_TB_RTL := rtl/board/memory_map_pkg.sv rtl/memory/ddr_write_buffer.sv rtl/memory/ram_cache.sv \
	rtl/bus/wb_ram_arbiter.sv rtl/memory/rom_shadow.sv rtl/memory/sim/rom_shadow_tb.sv

# The testbench writes random BIOS and VGA BIOS images into its directory.
shadow-test: build/shadow-tb/Vrom_shadow_tb
	cd $(<D) && ./Vrom_shadow_tb

build/shadow-tb/Vrom_shadow_tb: $(SHADOW_TB_RTL) rtl/memory/sim/rom_shadow_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module rom_shadow_tb --Mdir $(@D) \
	    $(SHADOW_TB_RTL) $(abspath rtl/memory/sim/rom_shadow_tb.cpp)

build/cache-tb-%/Vram_cache_tb: $(CACHE_TB_RTL) rtl/memory/sim/ram_cache_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module ram_cache_tb -GLINES=$* -GWAYS=2 --Mdir $(@D) \
	    $(CACHE_TB_RTL) $(abspath rtl/memory/sim/ram_cache_tb.cpp)

$(SEABIOS_OUT)/.config: firmware/seabios.config $(SEABIOS)/src/Kconfig $(SEABIOS)/vgasrc/Kconfig
	mkdir -p $(@D)
	cp $< $@
	$(MAKE) -C $(SEABIOS) OUT=$(SEABIOS_OUT)/ KCONFIG_CONFIG=$@ olddefconfig

build/bios/boot.bin build/bios/vga.bin &: $(SEABIOS_OUT)/.config $(shell find $(SEABIOS)/src $(SEABIOS)/scripts $(SEABIOS)/vgasrc -type f ! -name '*.pyc') $(SEABIOS)/.version $(SEABIOS)/Makefile
	$(MAKE) -C $(SEABIOS) OUT=$(SEABIOS_OUT)/ KCONFIG_CONFIG=$(SEABIOS_OUT)/.config PYTHON='python3 -B' EXTRAVERSION=-qmtech-486 $(SEABIOS_OUT)/bios.bin $(SEABIOS_OUT)/vgabios.bin
	mkdir -p $(@D)
	cp $(SEABIOS_OUT)/bios.bin build/bios/boot.bin
	python3 -c 'from pathlib import Path; Path("build/bios/vga.bin").write_bytes(Path("$(SEABIOS_OUT)/vgabios.bin").read_bytes().ljust(65536, b"\xff"))'

build/%.mem: build/%.bin
	python3 -c 'from pathlib import Path; from struct import iter_unpack; import sys; Path(sys.argv[2]).write_text("".join(f"{word:08x}\n" for word, in iter_unpack("<I", Path(sys.argv[1]).read_bytes())))' $< $@

build/led_gamma.mem: Makefile
	mkdir -p build
	python3 -c 'for level in range(256): print(f"{round(4096 * (level / 255) ** 2.2):04x}")' > $@

$(BITSTREAM): $(RTL) $(DDR3_RTL) constraints/pins.xdc constraints/ddr3_pins.xdc constraints/hdmi_pins_pico.xdc constraints/cpu_timing.tcl constraints/cpu_placement.tcl tools/build.tcl tools/clock_config.tcl Makefile $(BOOT_MEM) build/led_gamma.mem rtl/audio/synth_resampler.mem rtl/audio/sc55/sc55_timing.tcl
	mkdir -p "$(@D)"
	cp $(BOOT_MEM) build/led_gamma.mem rtl/audio/synth_resampler.mem "$(@D)/"
	cd "$(@D)" && $(VIVADO) -mode batch -source ../../tools/build.tcl -tclargs "$(WB_MHZ)" "$(CPU_DIV)" "$(ALLOW_OVERCLOCK)" "$(abspath $(UBERDDR3_DIR))" "$(RAM_CACHE)" $(foreach file,$(RTL),"$(abspath $(file))")
