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
	audio/sc55_host.sv audio/sc55_rom_cache.sv audio/sc55_resampler.sv \
	storage/sd_link.sv storage/sd_host.sv storage/sd_disk.sv \
	debug/ram_counters.sv)
SC55_RTL := $(addprefix rtl/audio/sc55/,gp_math.sv h8_532.sv h8_peripherals.sv melps740.sv m37409.sv gp.sv midi_wire.sv sc55.sv)
RTL += $(SC55_RTL)
RTL += $(wildcard rtl/video/hdmi/*.sv) rtl/video/vga_types.sv \
       rtl/video/vga_registers.sv rtl/video/vesa_registers.sv rtl/video/vga_memory.sv rtl/video/vga_scanout.sv \
       rtl/video/vga_display.sv
DDR3_RTL := $(addprefix $(UBERDDR3_DIR)/rtl/,ddr3_top.v ddr3_controller.v ddr3_phy.v)
SEABIOS := firmware/seabios
SEABIOS_OUT := $(abspath build/seabios)
BOOT_MEM := build/bios/boot.mem build/bios/vga.mem

.PHONY: all bios bitstream pico dos midi-test cache-test shadow-test arbiter-test resampler-test sc55-test

all: bios

bios: $(BOOT_MEM)

bitstream: $(BITSTREAM)

# DOS tools, built with Open Watcom (WATCOM, default /opt/watcom).
WATCOM ?= /opt/watcom
dos: build/dos/SC55.EXE

build/dos/SC55.EXE: firmware/dos/sc55.c
	mkdir -p $(@D)
	cd $(@D) && WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$$PATH \
	    wcl -q -bt=dos -ms -3 -os -wx -we -fe=SC55.EXE $(abspath $<)

pico:
	cmake -S firmware/pico -B build/pico
	+cmake --build build/pico

MIDI_TB_RTL := rtl/io/sbpro_dsp.sv rtl/io/mpu401.sv rtl/io/midi_port.sv rtl/io/sim/midi_tb.sv

midi-test: build/midi-tb/Vmidi_tb
	$<

build/midi-tb/Vmidi_tb: $(MIDI_TB_RTL) rtl/io/sim/midi_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module midi_tb --Mdir $(@D) $(MIDI_TB_RTL) $(abspath rtl/io/sim/midi_tb.cpp)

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

resampler-test: build/resampler-tb/Vsc55_resampler
	$< rtl/audio/sc55_resampler.mem

build/resampler-tb/Vsc55_resampler: rtl/audio/sc55_resampler.sv rtl/audio/sc55_resampler.mem rtl/audio/sim/sc55_resampler_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 8 --top-module sc55_resampler --Mdir $(@D) \
	    -GCOEFFICIENT_FILE='"$(abspath rtl/audio/sc55_resampler.mem)"' \
	    rtl/audio/sc55_resampler.sv $(abspath rtl/audio/sim/sc55_resampler_tb.cpp)

# Uses your own SC-55 ROM dumps, one directory per release as in
# rtl/audio/sc55/README.md. Runs each model at typical and 200-clock DDR3 latency.
SC55_ROMS ?= $(wildcard firmware/roland/sc55/mk1-v1.21 firmware/roland/sc55/mk2-v1.01 firmware/roland/sc55/st-v1.01)
SC55_CASES ?= gm-note polyphony
SC55_HOST_TB_RTL := rtl/board/memory_map_pkg.sv $(SC55_RTL) rtl/audio/sc55_rom_cache.sv rtl/audio/sc55_host.sv \
	rtl/audio/sim/sc55_host_tb.sv

sc55-test: build/sc55-host-tb/Vsc55_host_tb
	$(if $(SC55_ROMS),,$(error Set SC55_ROMS to one or more SC-55 ROM directories))
	python3 rtl/audio/sim/sc55_host_test.py $< build/sc55-host-tb/run $(foreach rom,$(SC55_ROMS),--rom $(rom)) \
	    $(foreach case,$(SC55_CASES),--case $(case)) --latency typ --latency 200

build/sc55-host-tb/Vsc55_host_tb: $(SC55_HOST_TB_RTL) rtl/audio/sim/sc55_host_tb.cpp rtl/audio/sc55/sim/sim_inputs.h
	mkdir -p $(@D)
	+verilator --cc --exe --build -j 24 -O3 --top-module sc55_host_tb --Mdir $(@D) \
	    -CFLAGS "-O2 -I$(abspath rtl/audio/sc55/sim)" $(SC55_HOST_TB_RTL) $(abspath rtl/audio/sim/sc55_host_tb.cpp)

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

$(BITSTREAM): $(RTL) $(DDR3_RTL) constraints/pins.xdc constraints/ddr3_pins.xdc constraints/hdmi_pins_pico.xdc constraints/cpu_timing.tcl constraints/cpu_placement.tcl tools/build.tcl tools/clock_config.tcl Makefile $(BOOT_MEM) build/led_gamma.mem rtl/audio/sc55_resampler.mem rtl/audio/sc55/sc55_timing.tcl
	mkdir -p "$(@D)"
	cp $(BOOT_MEM) build/led_gamma.mem rtl/audio/sc55_resampler.mem "$(@D)/"
	cd "$(@D)" && $(VIVADO) -mode batch -source ../../tools/build.tcl -tclargs "$(WB_MHZ)" "$(CPU_DIV)" "$(ALLOW_OVERCLOCK)" "$(abspath $(UBERDDR3_DIR))" "$(RAM_CACHE)" $(foreach file,$(RTL),"$(abspath $(file))")
