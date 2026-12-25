VIVADO ?= vivado
JOBS ?= $(shell nproc)
PICO_LINK_FABRIC_MHZ ?= 200
PICO_LINK_DIR := build/pico-link-bringup$(if $(filter-out 200,$(PICO_LINK_FABRIC_MHZ)),-$(PICO_LINK_FABRIC_MHZ))
# The display: the S3 ViRGE/DX (virge, rtl/video/virge), or the board's VGA
# with its VESA extension (vga). Each has its own bitstream directory and
# firmware image (the VGA's with a -vga suffix), whose video BIOS must match.
VIDEO ?= virge
ifeq ($(filter vga virge,$(VIDEO)),)
$(error VIDEO must be vga or virge)
endif
# The default has both synths, the ViRGE with its 2D engine, and the Voodoo.
# Every other choice adds its name to the bitstream directory's.
SC55 ?= 1
MT32 ?= 1
# A 3dfx Voodoo Graphics (rtl/video/voodoo) beside the ViRGE. It draws with
# the G3D core (rtl/video/g3d), of which it needs a part.
VOODOO ?= $(if $(filter virge,$(VIDEO)),1,0)
# Its texture units: 1, or 2 (only tested in simulation).
VOODOO_TMUS ?= 1
ifeq ($(filter 1 2,$(VOODOO_TMUS)),)
$(error VOODOO_TMUS must be 1 or 2)
endif
# All of the G3D core, with an interface of its own: experimental. It has
# not been built together with the ViRGE's 3D engine.
G3D ?= 0
# The ViRGE's own 3D engine.
VIRGE_3D ?= 0
ifneq ($(VIDEO),virge)
ifneq ($(filter 1,$(VOODOO) $(G3D)),)
$(error VOODOO=1 and G3D=1 need VIDEO=virge)
endif
endif
VARIANT := $(if $(filter 0,$(SC55)),-no-sc55)$(if $(filter 0,$(MT32)),-no-mt32)
ifeq ($(VIDEO)-$(VIRGE_3D),virge-1)
VARIANT := $(VARIANT)-virge-3d
endif
# Entries of the ViRGE's S3d FIFO: 16 as on the original chip, or 4096, which
# keeps its 3D engine busy.
VIRGE_FIFO ?= $(if $(filter 1,$(VIRGE_3D)),4096,16)
ifeq ($(filter 16 4096,$(VIRGE_FIFO)),)
$(error VIRGE_FIFO must be 16 or 4096)
endif
ifneq ($(VIRGE_FIFO),$(if $(filter 1,$(VIRGE_3D)),4096,16))
VARIANT := $(VARIANT)-fifo$(VIRGE_FIFO)
endif
ifeq ($(G3D),1)
VARIANT := $(VARIANT)-g3d
endif
ifneq ($(filter 1,$(VOODOO) $(G3D)),)
G3D_RTL := $(addprefix rtl/video/g3d/,g3d_pkg.sv g3d_util.sv g3d_fp.sv g3d_cp.sv g3d_commands.sv g3d_vfetch.sv g3d_vs.sv g3d_grad.sv g3d_prim.sv g3d_setup.sv g3d_raster.sv \
	g3d_z.sv g3d_color.sv g3d_interp.sv g3d_tmu.sv g3d_combine.sv g3d_clear.sv g3d_mem.sv g3d_counters.sv g3d.sv g3d_device.sv) rtl/debug/g3d_counters_jtag.sv
G3D_TABLES := $(addprefix rtl/video/g3d/,g3d_sfu.mem g3d_rcp.mem g3d_trc.mem)
endif
ifeq ($(VIDEO)-$(VOODOO),virge-0)
VARIANT := $(VARIANT)-no-voodoo
endif
ifeq ($(VOODOO)-$(VOODOO_TMUS),1-2)
VARIANT := $(VARIANT)-2tmu
endif
ifeq ($(VOODOO),1)
VOODOO_PKG := rtl/video/voodoo/voodoo_pkg.sv
VOODOO_RTL := $(VOODOO_PKG) $(filter-out $(VOODOO_PKG),$(sort $(wildcard rtl/video/voodoo/*.sv)))
endif
BITSTREAM := build/qmtech_486$(if $(filter vga,$(VIDEO)),-vga)$(VARIANT)/qmtech_486.bit
OPL3_PKG := rtl/audio/opl3/opl3_pkg.sv
RTL := $(OPL3_PKG) $(filter-out $(OPL3_PKG),$(sort $(wildcard rtl/audio/opl3/*.sv)))
RTL += $(addprefix rtl/,board/memory_map_pkg.sv audio/mixer_pkg.sv board/qmtech_486.sv board/qmtech_clocks.sv \
	board/pico_link_phy.sv board/pico_frame_io.sv board/pico_peripherals.sv \
	bus/wb_mem_decode.sv bus/wb_io_decode.sv bus/wb_ram_arbiter.sv bus/dma_line_mux.sv bus/ring_guard.sv bus/pci_config.sv \
	cpu/cpu486_wishbone.sv cpu/picorv32.v \
	memory/flash_loader.sv memory/ddr3_ram.sv memory/ddr_arbiter.sv memory/ddr_write_buffer.sv memory/ram_cache.sv \
	io/dual_pic.sv io/pic8259.sv io/pit8254.sv io/pit_counter.sv io/pc_rtc.sv io/isa_dma.sv io/media_keys.sv \
	io/i8042.sv io/ps2_host.sv io/uart16550.sv io/uart16550_line.sv \
	io/sb_mixer.sv io/sbpro_fm.sv io/sb_dsp.sv io/mpu401.sv io/midi_port.sv io/fdc.sv io/rtl8029.sv \
	audio/pc_speaker_audio.sv audio/hdmi_audio.sv \
	audio/synth_host.sv audio/synth_core.sv audio/synth_rom_cache.sv audio/synth_rate.sv audio/synth_work_ram.sv audio/synth_image_ram.sv \
	audio/synth_delay_ram.sv audio/synth_resampler.sv audio/sb_resampler.sv audio/audio_mixer.sv \
	storage/sd_link.sv storage/sd_host.sv storage/sd_disk.sv storage/ide_disk.sv storage/ide_busmaster.sv \
	storage/cdrom_drive.sv storage/cd_audio.sv debug/ram_counters.sv debug/vga_capture.sv video/vga_pacer.sv)
SC55_RTL := $(addprefix rtl/audio/sc55/,gp_math.sv gp_microcode.sv h8_532.sv h8_peripherals.sv melps740.sv m37409.sv gp.sv midi_wire.sv sc55.sv)
RTL += $(if $(filter 1,$(SC55)),$(SC55_RTL))
MT32_RTL := $(addprefix rtl/audio/mt32/,mt32.sv mcs96.sv mcs96_cpu.sv mcs96_io.sv la32_sound.sv la32.sv \
	la32_tables.sv mt32_reverb.sv mt32_mix.sv)
RTL += $(if $(filter 1,$(MT32)),$(MT32_RTL))
HDMI_PKG := rtl/video/hdmi/hdmi_pkg.sv
DISPLAY_PKG := $(addprefix rtl/video/display/,display_pkg.sv view_pkg.sv scaler_pkg.sv crt_pkg.sv)
DISPLAY_RTL := $(HDMI_PKG) $(DISPLAY_PKG) $(filter-out $(DISPLAY_PKG),$(sort $(wildcard rtl/video/display/*.sv))) \
	rtl/video/display_port.sv
RTL := $(HDMI_PKG) $(DISPLAY_PKG) $(RTL)
RTL += $(filter-out $(HDMI_PKG) $(DISPLAY_PKG),$(DISPLAY_RTL)) $(filter-out $(HDMI_PKG),$(sort $(wildcard rtl/video/hdmi/*.sv))) rtl/video/vga_types.sv \
       rtl/video/vga_registers.sv rtl/video/vesa_registers.sv rtl/video/vga_memory.sv \
       rtl/video/vga_display.sv rtl/video/mmcm_settings_pkg.sv rtl/video/video_clock.sv rtl/video/video_output.sv rtl/video/video_virge.sv
VIRGE_RTL := $(addprefix rtl/video/virge/,virge_pkg.sv virge_cdc.sv virge_fifo.sv virge_queue.sv virge_miu.sv virge_cpu_port.sv \
	virge_regs.sv virge_status.sv virge_cmd_dma.sv virge_s3d_regs.sv virge_s2d.sv \
	$(if $(filter 1,$(VIRGE_3D)),virge_s3d_comb.sv virge_s3d_tags.sv virge_s3d_tex.sv virge_s3d.sv) \
	virge_vga_regs.sv virge_vga_mem.sv virge_display.sv virge.sv)
RTL += $(VIRGE_RTL) $(G3D_RTL) $(VOODOO_RTL)
DDR3_RTL := $(addprefix UberDDR3/rtl/,ddr3_top.v ddr3_controller.v ddr3_phy.v)
SEABIOS := firmware/seabios
SEABIOS_OUT := $(abspath build/seabios)
# The firmware area of the configuration flash: the pieces flash_loader.sv
# loads into RAM at every full reset (tools/flash_image.py).
FIRMWARE_IMAGE := build/bios/firmware$(if $(filter vga,$(VIDEO)),-vga).bin
# Diamond Stealth 3D 2000 Pro (VBE 2.0). Supply the ROM locally or override
# VIRGE_BIOS with the path to another ViRGE/DX BIOS.
VIRGE_BIOS ?= rtl/video/virge/bios/virgedxdiamond.vbi
FIRMWARE_OFFSET := 0xc00000

.PHONY: all help clean test bios bitstream pico dos os2 win win-sim fp486-test midi-test mpu-test mpu-mutate dma-test dma-mutate ring-test ring-mutate sb-test sb-mutate cache-test loader-test arbiter-test display-bandwidth-test vga-test voodoo-display-test resampler-test sb-resampler-test mixer-test media-keys-test pci-test pic-test net-test synth-test ide-test ide-mutate sd-host-test fdc-test fdc-mutate
.PHONY: pico-link program flash flash-firmware FORCE

all: bios

help:
	@printf '%s\n' \
		'Targets:' \
		'  bios            Build SeaBIOS + video BIOS firmware image (VIDEO=virge|vga)' \
		'  bitstream       Build CD-ROM firmware + Kintex-7 FPGA bitstream (Vivado)' \
		'                   Set SC55=0, MT32=0 or VOODOO=0 to omit individual cores,' \
		'                   VIRGE_3D=1 for the 3D engine of the ViRGE,' \
		'                   VIRGE_FIFO=16|4096 for the depth of its command FIFO,' \
		'                   VOODOO_TMUS=2 for a second texture unit,' \
		'                   G3D=1 for the whole experimental G3D core' \
		'  pico            Build Raspberry Pi Pico 2 W firmware (build/pico/fp486.uf2)' \
		'  dos             Build FP486.EXE DOS utility (Open Watcom)' \
		'  rambench        Build RAMBENCH.EXE memory benchmark (Open Watcom + NASM)' \
		'  g3dtest         Build G3DTEST.EXE and G3DTEST.DAT, the board test of the G3D core' \
		'  g3d-test        Test the G3D core against its model' \
		'  os2             Build FP486PM.EXE + FP486PM.IMG OS/2 Warp utility (Open Watcom)' \
		'  win             Build FP486W.EXE + FP486W.IMG Windows 95/98 utility (Open Watcom)' \
		'  program         Load bitstream into FPGA SRAM via openFPGALoader' \
		'  flash           Write bitstream and BIOS firmware image to SPI flash' \
		'  flash-firmware  Write only the BIOS firmware image to SPI flash' \
		'  test            Run all non-ROM Verilator and host testbenches' \
		'  synth-test      Run SC-55 and MT-32 tests (requires local Roland ROM dumps)' \
		'  clean           Remove build/'

clean:
	rm -rf build

test: loader-test dma-test ring-test arbiter-test display-bandwidth-test vga-test voodoo-display-test cache-test pci-test pic-test net-test midi-test mpu-test sb-test \
      resampler-test sb-resampler-test mixer-test media-keys-test ide-test sd-host-test fdc-test \
      cd-fw-native-test cd-test fp486-test

bios: $(FIRMWARE_IMAGE)

bitstream: $(BITSTREAM)

# DOS tools, built with Open Watcom (WATCOM, default /opt/watcom).
WATCOM ?= /opt/watcom
dos: build/dos/FP486.EXE

.PHONY: rambench g3d-test g3dtest
rambench: build/dos/RAMBENCH.EXE

build/dos/RAMBENCH.EXE: firmware/dos/rambench.c firmware/dos/ramloops.asm
	mkdir -p $(@D)
	nasm -f obj -o $(@D)/ramloops.obj firmware/dos/ramloops.asm
	WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binw:$$PATH \
	    wcl386 -q -bt=dos -l=dos32a -4r -ox -za99 -wx -we -fo="$(@D)/*.obj" -fe=$@ $< $(@D)/ramloops.obj

# SeaBIOS and the board tools read the SD card's FAT32 volume with ChaN's FatFs R0.15a
# (BSD-1-clause style), fetched and checked; its configuration is ours.
# One fix: R0.15a looks for FSInfo's trail signature at offset 498, where the
# FAT32 specification (and every formatter) puts it at 508, so it ignored the
# card's FSInfo and left its free cluster count stale after allocating.
FATFS_URL := http://elm-chan.org/fsw/ff/arc/ff15a.zip
FATFS_SHA256 := 74737b1cafa1a67a3f722dd0d1a44767c5b54d37b6300ad3825a904cbe88fc3c
FATFS_DIR := build/fatfs
FP486_SRC := $(addprefix firmware/dos/fp486/,fp486.c disks.c sound.c video.c modes.c pace.c card.c cfg.c wlan.c fetch.c netlink.c ntp.c clock.c usblink.c ui.c setup.c dosdir.c)
FP486_HDR := $(wildcard firmware/dos/fp486/*.h) firmware/seabios/src/hw/qmtech_cue.h firmware/seabios/src/hw/fp486_ports.h

$(FATFS_DIR)/fetched:
	rm -rf $(@D) && mkdir -p $(@D)
	curl -sSfL -o $(@D)/ff15a.zip $(FATFS_URL)
	echo "$(FATFS_SHA256)  $(@D)/ff15a.zip" | sha256sum -c --quiet
	cd $(@D) && unzip -q -j ff15a.zip source/ff.c source/ff.h source/diskio.h source/ffunicode.c
	sed -i 's/^\(#define FSI_TrailSig[[:space:]]*\)498/\1508/' $(@D)/ff.c
	grep -q '^#define FSI_TrailSig[[:space:]]*508' $(@D)/ff.c
	touch $@

# FP486.EXE's commands on Linux, against a model of the board's ports and a
# FAT32 card image (needs mkfs.fat, mtools and fsck.fat).
fp486-test: $(FATFS_DIR)/fetched
	firmware/dos/fp486/test/run.sh $(FATFS_DIR) build/fp486-test

build/dos/FP486.EXE: $(FP486_SRC) $(FP486_HDR) $(FATFS_DIR)/fetched
	mkdir -p $(@D)/fp486
	cd $(@D)/fp486 && WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH \
	    wcl386 -q -c -bt=dos -3r -os -za99 -w3 -wcd=201 -i=$(abspath firmware/dos/fp486) \
	        $(abspath $(FATFS_DIR)/ff.c) $(abspath $(FATFS_DIR)/ffunicode.c) && \
	    WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH \
	    wcl386 -q -bt=dos -l=dos32a -3r -os -za99 -wx -we -i=$(abspath firmware/dos/fp486) \
	        -i=$(abspath $(FATFS_DIR)) -fe=../FP486.EXE $(abspath $(FP486_SRC)) ff.o ffunicode.o
	# DOS/32A's banner off: bit 3 of its second misc byte in the bound ID32 header.
	python3 -c "import sys; p = sys.argv[1]; d = bytearray(open(p, 'rb').read()); \
	    assert d[0x80:0x84] == b'ID32'; d[0x95] &= ~8; open(p, 'wb').write(d)" $@

# FP486W.EXE, FP486.EXE's counterpart for Windows 95 and 98, and a floppy
# image with it. FP486W-SIM.EXE runs on the model of the board's ports that
# the tests use, for a look at it in Wine.
WIN_DIR := firmware/win/fp486w
GUI_CORE := $(addprefix firmware/dos/fp486/,disks.c sound.c video.c modes.c card.c cfg.c wlan.c fetch.c usblink.c ntp.c clock.c)
WIN_SRC := $(addprefix $(WIN_DIR)/,main.c pages.c files.c work.c links.c mixer.c ansi.c) $(GUI_CORE)
WIN_ENV := WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h:$(WATCOM)/h/nt PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH
WIN_FLAGS := -q -bt=nt -bm -3r -os -za99 -dFP486_WIN -dFP486_GUI -dWINVER=0x0400 -d_WIN32_WINDOWS=0x0400 -d_WIN32_IE=0x0200 \
	-dWIN32_LEAN_AND_MEAN -i=$(abspath $(WIN_DIR)) -i=$(abspath firmware/dos/fp486) -i=$(abspath $(FATFS_DIR))
win: build/win/FP486W.EXE build/win/FP486W.IMG
win-sim: build/win/sim/FP486W.EXE

build/win/sim/FP486W.EXE: WIN_FLAGS += -dFP486_SIM
build/win/sim/FP486W.EXE: WIN_SRC += firmware/dos/fp486/test/host.c
build/win/FP486W.EXE build/win/sim/FP486W.EXE: $(WIN_SRC) $(wildcard $(WIN_DIR)/*.h) $(WIN_DIR)/fp486w.rc \
    $(WIN_DIR)/icons.py $(FP486_HDR) firmware/dos/fp486/test/host.c firmware/dos/fp486/test/host.h $(FATFS_DIR)/fetched
	rm -rf $(@D)/obj && mkdir -p $(@D)/obj
	python3 $(WIN_DIR)/icons.py $(@D)/obj
	cd $(@D)/obj && export $(WIN_ENV) && \
	    wcc386 $(WIN_FLAGS) -w0 $(abspath $(FATFS_DIR)/ff.c) && \
	    wcc386 $(WIN_FLAGS) -w0 -dff_uni2oem=dos_uni2oem -dff_oem2uni=dos_oem2uni $(abspath $(FATFS_DIR)/ffunicode.c) && \
	    for source in $(abspath $(WIN_SRC)); do wcc386 $(WIN_FLAGS) -w3 -we $$source || exit 1; done && \
	    wlink option quiet, map, stack=64k system nt_win name ../FP486W.EXE library winmm $(addprefix file ,$(notdir $(WIN_SRC:.c=.o)) ff.o ffunicode.o) && \
	    wrc -q -bt=nt -i=. -i=$(abspath $(WIN_DIR)) -fo=fp486w.res $(abspath $(WIN_DIR)/fp486w.rc) ../FP486W.EXE

build/win/FP486W.IMG: build/win/FP486W.EXE
	mkfs.fat -C $@.new 1440 -n FP486W > /dev/null
	mcopy -i $@.new $< ::FP486W.EXE
	mv $@.new $@

# Native OS/2 Warp Presentation Manager and 16-bit IOPL DLL.
PM_DIR := firmware/os2
PM_SRC := $(PM_DIR)/main.c $(PM_DIR)/links.c $(GUI_CORE)
PM_FLAGS := -q -bt=os2 -bm -3r -os -za99 -dFP486_PM -dFP486_GUI \
	-i=$(abspath $(PM_DIR)) -i=$(abspath firmware/dos/fp486) -i=$(abspath $(FATFS_DIR))
os2: build/os2/FP486PM.IMG

build/os2/FP486PM.EXE build/os2/FP486IO.DLL &: $(WIN_DIR)/icons.py $(wildcard $(PM_DIR)/*) $(GUI_CORE) $(FP486_HDR) $(FATFS_DIR)/fetched
	python3 $(WIN_DIR)/icons.py build/os2/obj --os2
	cd build/os2/obj && export $(subst /h/nt,/h/os2,$(WIN_ENV)) && \
	    wasm -q $(abspath $(PM_DIR)/entry.asm) && wasm -q $(abspath $(PM_DIR)/ports.asm) && \
	    wlink system os2_dll option quiet,nod file ports.o name ../FP486IO.DLL segment PORTS iopl shared export BoardIO.1 export PortIO.2 12 && \
	    wcc386 $(PM_FLAGS) -w0 $(abspath $(FATFS_DIR)/ff.c) && \
	    wcc386 $(PM_FLAGS) -w0 $(abspath $(FATFS_DIR)/ffunicode.c) && \
	    for source in $(abspath $(PM_SRC)); do wcc386 $(PM_FLAGS) -w3 -we $$source || exit 1; done && \
	    wlink system os2v2_pm option quiet,map,stack=128k,start=pm_start name ../FP486PM.EXE \
	        file entry.o $(addprefix file ,$(notdir $(PM_SRC:.c=.o)) ff.o ffunicode.o) import BOARDIO FP486IO.1 && \
	    wrc -q -bt=os2 -i=. -i=$(abspath $(PM_DIR)) -fo=fp486.res $(abspath $(PM_DIR)/fp486.rc) ../FP486PM.EXE

build/os2/FP486PM.IMG: build/os2/FP486PM.EXE build/os2/FP486IO.DLL $(PM_DIR)/INSTALL.CMD $(PM_DIR)/S3720.CMD
	mkfs.fat -C $@.new 1440 -n FP486PM > /dev/null
	mcopy -i $@.new $(filter build/%,$^) ::
	mcopy -t -i $@.new $(filter %.CMD,$^) ::
	mv $@.new $@

pico:
	cmake -S firmware/pico -B build/pico
	+cmake --build build/pico

pico-link: $(PICO_LINK_DIR)/pico_link_bringup.bit build/pico-link-bringup/jtag

$(PICO_LINK_DIR)/pico_link_bringup.bit: rtl/board/pico_link_phy.sv rtl/debug/pico_link_bringup.sv constraints/pico_link.xdc tools/build_pico_link.tcl
	mkdir -p $(@D)
	cd $(@D) && $(VIVADO) -mode batch -source $(abspath tools/build_pico_link.tcl) -tclargs $(PICO_LINK_FABRIC_MHZ)

build/pico-link-bringup/jtag: tools/pico_link_jtag.c
	mkdir -p $(@D)
	$(CC) $(CFLAGS) $$(pkg-config --cflags libusb-1.0) $< -o $@ $$(pkg-config --libs libusb-1.0)

MIDI_TB_RTL := rtl/io/sb_dsp.sv rtl/io/mpu401.sv rtl/io/midi_port.sv rtl/io/sim/midi_tb.sv

midi-test: build/midi-tb/Vmidi_tb
	$<

build/midi-tb/Vmidi_tb: $(MIDI_TB_RTL) rtl/io/sim/midi_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module midi_tb --Mdir $(@D) $(MIDI_TB_RTL) $(abspath rtl/io/sim/midi_tb.cpp)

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
MPU_SCENARIOS := uart reset song tempo clock counters send stop conductor backpressure resets
MPU_FAST_SCENARIOS := uart reset song clock send stop backpressure resets
MPU_FUZZ_SEEDS ?= 1 2 3 4 5 6 7 8
MPU_FUZZ_ACCESSES ?= 40000
MPU_JOBS ?= $(JOBS)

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
	+verilator --cc --exe --build -j $(JOBS) --top-module mpu_tb -GCLOCK_HZ=$* --Mdir $(@D) \
	    -CFLAGS "-O2 -DCLOCK_HZ=$* -I$(abspath rtl/io/sim) -I$(abspath $(dir $(MPU_REF))) -I$(abspath $(dir $(MPU_REF))stub)" \
	    $(MPU_TB_RTL) $(abspath rtl/io/sim/mpu_tb.cpp)

# Both DMA controllers behind the I/O decode, the RAM arbiter and a 64-line
# RAM cache, against an 8237A model and a memory model. Seeds run in
# parallel. dma-mutate breaks the RTL on purpose and checks that the
# testbench notices each change.
DMA_TB_RTL := rtl/board/memory_map_pkg.sv rtl/bus/wb_io_decode.sv rtl/bus/wb_ram_arbiter.sv rtl/io/isa_dma.sv \
	rtl/memory/ddr_write_buffer.sv rtl/memory/ram_cache.sv rtl/io/sim/dma_tb.sv
DMA_SEEDS ?= 1 2 3 4 5 6 7 8
DMA_RUNS ?= 300
DMA_FUZZ ?= 20000

dma-test: build/dma-tb/Vdma_tb
	printf '%s\n' $(DMA_SEEDS) | xargs -P $(MPU_JOBS) -I{} $< {} $(DMA_RUNS) $(DMA_FUZZ)

dma-mutate:
	python3 rtl/io/sim/dma_mutate.py --build build/dma-tb

build/dma-tb/Vdma_tb: $(DMA_TB_RTL) rtl/io/sim/dma_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module dma_tb --Mdir $(@D) -CFLAGS "-O2 -std=c++20" \
	    $(DMA_TB_RTL) $(abspath rtl/io/sim/dma_tb.cpp)

# The ViRGE's command ring between a 486 with a write-back L1 and DDR3: the
# bus bridge, the RAM arbiter, a 64-line RAM cache and ring_guard, against a
# model of the CPU's pins. Seeds run in parallel. ring-mutate breaks the RTL on
# purpose and checks that the testbench notices each change.
RING_TB_RTL := rtl/board/memory_map_pkg.sv rtl/bus/ring_guard.sv rtl/bus/dma_line_mux.sv rtl/bus/wb_mem_decode.sv \
	rtl/bus/wb_ram_arbiter.sv rtl/cpu/cpu486_wishbone.sv rtl/memory/ddr_write_buffer.sv rtl/memory/ram_cache.sv \
	rtl/memory/ddr_arbiter.sv rtl/memory/sim/xpm_memory_sdpram.sv rtl/bus/sim/ring_tb.sv
RING_SEEDS ?= 1 2 3 4 5 6 7 8
RING_RUNS ?= 40

ring-test: build/ring-tb/Vring_tb
	printf '%s\n' $(RING_SEEDS) | xargs -P $(MPU_JOBS) -I{} $< {} $(RING_RUNS)

ring-mutate:
	python3 rtl/bus/sim/ring_mutate.py --build build/ring-tb

build/ring-tb/Vring_tb: $(RING_TB_RTL) rtl/bus/sim/ring_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module ring_tb -Wno-CASEINCOMPLETE --Mdir $(@D) -CFLAGS "-O2 -std=c++20" \
	    $(RING_TB_RTL) $(abspath rtl/bus/sim/ring_tb.cpp)

# The Sound Blaster DSP and mixer against DOSBox Staging's Sound Blaster
# (GPL-2.0-or-later) at the MPU-401's release, checked, prepared by
# sb_reference_patch.py and compiled into the testbench. Each card type runs
# the scenarios and random runs at the board's 100 MHz. sb-mutate breaks the
# RTL on purpose and checks that the testbench notices each change.
SB_REF_URL := https://raw.githubusercontent.com/dosbox-staging/dosbox-staging/$(MPU_REF_COMMIT)/src/hardware/audio
SB_REF_SHA256 := 34ce7e3e958a1ec40ce42c811601ceb12be49a2263098ad611e7e6e17be4f3df
SB_REF_HEADER_SHA256 := 3caef525cb2666b1b31df4b753932e337c03807a46f46c4d7d18f1263ebfeb5f
SB_REF_DIR := build/sb-tb/reference
SB_REF := $(SB_REF_DIR)/soundblaster_tb.cpp
SB_REF_STUBS := private/cms.h private/gus.h hardware/audio/opl.h audio/mixer.h audio/channel_names.h \
	config/config.h config/setup.h hardware/dma.h hardware/pic.h hardware/port.h hardware/timer.h ints/bios.h \
	midi/midi.h misc/messages.h misc/notifications.h misc/support.h shell/autoexec.h shell/shell.h \
	utils/bit_view.h utils/bitops.h utils/math_utils.h utils/rwqueue.h utils/string_utils.h
SB_TB_RTL := rtl/audio/mixer_pkg.sv rtl/io/sb_mixer.sv rtl/io/sb_dsp.sv rtl/io/sim/sb_tb.sv
SB_SCENARIOS := detect pcm8 stereo highspeed adpcm pcm16 pause irq record speaker midi
SB_CARDS := 3 4 6
SB_FUZZ_SEEDS ?= 1 2 3 4 5 6 7 8
SB_FUZZ_STEPS ?= 3000
SB_JOBS ?= $(JOBS)

sb-test: build/sb-tb/Vsb_tb
	{ for card in $(SB_CARDS); do printf "$$card %s\n" $(SB_SCENARIOS); \
	  printf "$$card fuzz %s $(SB_FUZZ_STEPS)\n" $(SB_FUZZ_SEEDS); done; echo 6 config; } | \
	    xargs -P $(SB_JOBS) -L 1 $<

sb-mutate: $(SB_REF)
	python3 rtl/io/sim/sb_mutate.py --build build/sb-tb

$(SB_REF): rtl/io/sim/sb_reference_patch.py
	mkdir -p $(@D)/private $(addprefix $(@D)/stub/,$(sort $(dir $(SB_REF_STUBS))))
	touch $(addprefix $(@D)/stub/,$(SB_REF_STUBS))
	curl -sSfL -o $(@D)/soundblaster.cpp.tmp $(SB_REF_URL)/soundblaster.cpp
	echo "$(SB_REF_SHA256)  $(@D)/soundblaster.cpp.tmp" | sha256sum -c --quiet
	curl -sSfL -o $(@D)/private/soundblaster.h.tmp $(SB_REF_URL)/private/soundblaster.h
	echo "$(SB_REF_HEADER_SHA256)  $(@D)/private/soundblaster.h.tmp" | sha256sum -c --quiet
	mv $(@D)/private/soundblaster.h.tmp $(@D)/private/soundblaster.h
	mv $(@D)/soundblaster.cpp.tmp $(@D)/soundblaster.cpp
	python3 rtl/io/sim/sb_reference_patch.py $(@D)/soundblaster.cpp $@

build/sb-tb/Vsb_tb: $(SB_TB_RTL) rtl/io/sim/sb_tb.cpp rtl/io/sim/sb_dosbox.h $(SB_REF)
	mkdir -p $(@D)/obj
	+verilator --cc --exe --build -j $(JOBS) --top-module sb_tb -GCLOCK_HZ=100000000 --Mdir $(@D)/obj \
	    -CFLAGS "-O2 -std=c++20 -DNDEBUG -DCLOCK_HZ=100000000 -I$(abspath rtl/io/sim) -I$(abspath $(SB_REF_DIR)) \
	    -I$(abspath $(SB_REF_DIR))/stub" $(SB_TB_RTL) $(abspath rtl/io/sim/sb_tb.cpp)
	cp $(@D)/obj/Vsb_tb $@

# The IDE hard disk against 86Box's IDE controller (GPL-2.0-or-later) at
# release v6.0: hdc_ide.c and the headers it needs, each fetched and checked,
# compiled as fetched with ide_86box.c, which stands in for the rest of 86Box.
# Every image size runs random accesses with each seed, in parallel.
# ide-mutate breaks the RTL on purpose and checks that the testbench notices
# each change.
IDE_REF_TAG := 4fef696a4eead1d55a28d6ac0e5bd2864e5454da
IDE_REF_DIR := build/ide-tb/reference
IDE_REF_FILES := \
	disk/hdc_ide.c:b97bc422d62b4f83c80a5bbd5357206975a2695359947ad03901f74b323b6480 \
	disk/hdc_ide_sff8038i.c:00d553089489f1e3b9a8cc3755bba349ca2252b847da6c5aa780576addd20dae \
	include/86box/86box.h:fffcc646df84cf0b7ae948d140a8191d9f3d5f93f7975c2e337c8a82743610a1 \
	include/86box/device.h:52057b63c3939a034ecee512ae8700668a3e69daa3516d066185506bd123a1d0 \
	include/86box/hdc.h:a952431755534e309fc7e35206bcf9d22fcaaafae67f3d89b5e08a60f330319a \
	include/86box/hdc_ide.h:99fe02932376a6c162b0f8b1aa16094b123927d3a936250b18e1087e3e915fd0 \
	include/86box/hdc_ide_sff8038i.h:64a512dc138f1b85b46c2d9f68d06ac3cd09be846d490abff9f6611b7abf14ff \
	include/86box/hdd.h:3828225f3645468d6f048e5a0179299656173e1675b6c402f51b1c29ce2cdcb9 \
	include/86box/scsi_device.h:8a896b9f0b2936211fe011a4f8463891acf4cad7321d77e09cb790628e0cf323 \
	include/86box/timer.h:68cb966361fd1ff49b9251fd335b1bcc0cf394bddc0564978a61374420b9a224
IDE_REF_STUBS := cpu.h $(addprefix 86box/,machine.h io.h mca.h mem.h pic.h rom.h pci.h isapnp.h cdrom.h plat.h ui.h \
	rdisk.h version.h scsi_disk.h scsi_cdrom.h dma.h keyboard.h mo.h plat_unused.h)
IDE_TB_RTL := rtl/storage/ide_disk.sv rtl/storage/ide_busmaster.sv rtl/storage/sim/ide_tb.sv
IDE_SCENARIOS := absent tiny small hdd big huge
IDE_SEEDS ?= 1 2 3 4
IDE_STEPS ?= 3000
# sd_disk sharing the card between the BIOS engine, the IDE drive and the floppy controller.
SD_IDE_TB_RTL := rtl/storage/sim/sd_host_model.sv rtl/storage/sd_disk.sv rtl/storage/ide_disk.sv rtl/io/fdc.sv \
	rtl/storage/sim/sd_ide_tb.sv

ide-test: build/ide-tb/Vide_tb build/sd-ide-tb/Vsd_ide_tb
	{ for scenario in $(IDE_SCENARIOS); do printf "$$scenario %s $(IDE_STEPS)\n" $(IDE_SEEDS); done; echo errors; } | \
	    xargs -P $(MPU_JOBS) -L 1 $<
	printf "%s $(IDE_STEPS)\n" $(IDE_SEEDS) | xargs -P $(MPU_JOBS) -L 1 build/sd-ide-tb/Vsd_ide_tb

ide-mutate: $(IDE_REF_DIR)/ide_86box.o
	python3 rtl/storage/sim/ide_mutate.py --build build/ide-tb --reference $<

$(IDE_REF_DIR)/fetched:
	mkdir -p $(@D)/src/disk $(@D)/src/include/86box $(addprefix $(@D)/stub/,$(sort $(dir $(IDE_REF_STUBS))))
	touch $(addprefix $(@D)/stub/,$(IDE_REF_STUBS))
	set -e; for entry in $(IDE_REF_FILES); do \
	    file=$${entry%%:*}; \
	    curl -sSfL -o $(@D)/src/$$file.tmp https://raw.githubusercontent.com/86Box/86Box/$(IDE_REF_TAG)/src/$$file; \
	    echo "$${entry##*:}  $(@D)/src/$$file.tmp" | sha256sum -c --quiet; \
	    mv $(@D)/src/$$file.tmp $(@D)/src/$$file; \
	done
	touch $@

$(IDE_REF_DIR)/ide_86box.o: rtl/storage/sim/ide_86box.c rtl/storage/sim/ide_ref.h $(IDE_REF_DIR)/fetched
	$(CC) -std=gnu11 -D_GNU_SOURCE -O2 -w -c -o $@ -I$(IDE_REF_DIR)/src/disk -I$(IDE_REF_DIR)/src/include \
	    -I$(IDE_REF_DIR)/stub -Irtl/storage/sim $<

build/ide-tb/Vide_tb: $(IDE_TB_RTL) rtl/storage/sim/ide_tb.cpp rtl/storage/sim/ide_ref.h $(IDE_REF_DIR)/ide_86box.o
	mkdir -p $(@D)/obj
	+verilator --cc --exe --build -j $(JOBS) --top-module ide_tb --Mdir $(@D)/obj \
	    -CFLAGS "-O2 -std=c++20 -I$(abspath rtl/storage/sim)" $(IDE_TB_RTL) $(abspath rtl/storage/sim/ide_tb.cpp) \
	    $(abspath $(IDE_REF_DIR)/ide_86box.o)
	cp $(@D)/obj/Vide_tb $@

build/sd-ide-tb/Vsd_ide_tb: $(SD_IDE_TB_RTL) rtl/storage/sim/sd_ide_tb.cpp
	mkdir -p $(@D)/obj
	+verilator --cc --exe --build -j $(JOBS) --top-module sd_ide_tb --Mdir $(@D)/obj -CFLAGS "-O2 -std=c++20" \
	    $(SD_IDE_TB_RTL) $(abspath rtl/storage/sim/sd_ide_tb.cpp)
	cp $(@D)/obj/Vsd_ide_tb $@

# The ATAPI CD-ROM reference: 86Box's IDE controller, bus master, CD-ROM
# drive, image loader and MMC command set (GPL-2.0-or-later) at the same
# release as the IDE reference, each fetched and checked, compiled as fetched
# with cd_86box.c, which stands in for the rest of 86Box. All but the ref_cd_
# symbols are made local so that it links beside ide_86box.o.
# cd-ref-smoke drives it through an ISO and a BIN/CUE image.
CD_REF_DIR := build/cd-tb/reference
CD_REF_FILES := \
	disk/hdc_ide.c:b97bc422d62b4f83c80a5bbd5357206975a2695359947ad03901f74b323b6480 \
	disk/hdc_ide_sff8038i.c:00d553089489f1e3b9a8cc3755bba349ca2252b847da6c5aa780576addd20dae \
	cdrom/cdrom.c:854438c710720eabebe78665151128c7ca7eaf61b3694efff65d966f0f3fb23f \
	cdrom/cdrom_image.c:276df5fe27f9fde150ebd0d4914e7ddd93e5e26a04b415ad4e5acb3286f66bf5 \
	scsi/scsi_cdrom.c:c1663877bf68fad1030884a562a7fe018f5ed12249110ae0a4c47459fab81996 \
	utils/crc32.c:0c6c9103b142890a749c19702b0baa1d5d3417d0d09a62c16fee2f678c013e8e \
	utils/crc32.h:277cfa205a45d5919e9ec53e40da4c3365046753c53ec4bd71da3bbc51172be9 \
	utils/defines.h:be11dc69df638c897acbf70a79837793278f5781247c32d2784e652375e05497 \
	utils/mds.h:9ac8382ed80de98eef01ff194fcf5d5255b9837f93c63efa986597994ed8f79e \
	include/86box/86box.h:fffcc646df84cf0b7ae948d140a8191d9f3d5f93f7975c2e337c8a82743610a1 \
	include/86box/cdrom.h:4aa334f5c69ee1895686206f6e20db5ce4ab2d28f0a637b0b866890ccdcd0cc9 \
	include/86box/cdrom_image.h:93f252d2d769255c252c4d2971b89f7625d8b7022714421425da7c3ffb9cfceb \
	include/86box/cdrom_image_viso.h:6eb0e0b8a85d10f3aacf3bb9f85ee4a0855487b0ed90bd911d1d5e929dc1b7d9 \
	include/86box/cdrom_interface.h:af2c5ed0b1a4cbcfbeaafefe86f4a00fe14cc140c611ad90f95b661eab106cd2 \
	include/86box/cdrom_mke.h:5255c3bfd575aca96c662a05f64468503023050f372990f9017d73291a9ecb49 \
	include/86box/device.h:52057b63c3939a034ecee512ae8700668a3e69daa3516d066185506bd123a1d0 \
	include/86box/filters.h:ad8bd3a20618bafbf4978657fa6894f82097aa900e4c59084122d47bc3b06f92 \
	include/86box/hdc.h:a952431755534e309fc7e35206bcf9d22fcaaafae67f3d89b5e08a60f330319a \
	include/86box/hdc_ide.h:99fe02932376a6c162b0f8b1aa16094b123927d3a936250b18e1087e3e915fd0 \
	include/86box/hdc_ide_sff8038i.h:64a512dc138f1b85b46c2d9f68d06ac3cd09be846d490abff9f6611b7abf14ff \
	include/86box/hdd.h:3828225f3645468d6f048e5a0179299656173e1675b6c402f51b1c29ce2cdcb9 \
	include/86box/log.h:bfe9c0c51bfa9994e7271e2e0489657ff59dd8414c7b5855588a76907a9f8a06 \
	include/86box/path.h:399c113e813dd7c6631aa741ecfa5ac8c45395913383f82625228d2f9c2fce9d \
	include/86box/plat.h:1e8943f2eccc91cb832d145de6fad10fd5d1a2d64edf1145d26155694a5195b3 \
	include/86box/plat_cdrom_ioctl.h:07ef887eedc09681c04390475f7a740e91948a7ce0606bb79312eb94e716176d \
	include/86box/scsi.h:44be655fdcb8cce5c49f71acce511bba627dc5ce7c2332b52249f790f8d1b5ff \
	include/86box/scsi_cdrom.h:42d23bd9189b776abab0885994730fc60189d62775990376d1d99df3ba1455b5 \
	include/86box/scsi_device.h:8a896b9f0b2936211fe011a4f8463891acf4cad7321d77e09cb790628e0cf323 \
	include/86box/timer.h:68cb966361fd1ff49b9251fd335b1bcc0cf394bddc0564978a61374420b9a224
CD_REF_STUBS := cpu.h zlib.h sndfile.h $(addprefix 86box/,machine.h io.h mca.h mem.h pic.h rom.h pci.h isapnp.h \
	ui.h version.h config.h sound.h nvr.h plat_unused.h dma.h keyboard.h scsi_disk.h rdisk.h mo.h)

.PHONY: cd-ref-smoke
cd-ref-smoke: build/cd-tb/cd_ref_smoke
	$<

$(CD_REF_DIR)/fetched:
	mkdir -p $(addprefix $(@D)/src/,disk cdrom scsi utils include/86box) \
	    $(addprefix $(@D)/stub/,$(sort $(dir $(CD_REF_STUBS))))
	touch $(addprefix $(@D)/stub/,$(CD_REF_STUBS))
	set -e; for entry in $(CD_REF_FILES); do \
	    file=$${entry%%:*}; \
	    curl -sSfL -o $(@D)/src/$$file.tmp https://raw.githubusercontent.com/86Box/86Box/$(IDE_REF_TAG)/src/$$file; \
	    echo "$${entry##*:}  $(@D)/src/$$file.tmp" | sha256sum -c --quiet; \
	    mv $(@D)/src/$$file.tmp $(@D)/src/$$file; \
	done
	touch $@

$(CD_REF_DIR)/cd_86box.o: rtl/storage/sim/cd_86box.c rtl/storage/sim/cd_ref.h $(CD_REF_DIR)/fetched
	$(CC) -std=gnu11 -D_GNU_SOURCE -O2 -w -c -o $@ -I$(CD_REF_DIR)/src/disk -I$(CD_REF_DIR)/src/cdrom \
	    -I$(CD_REF_DIR)/src/scsi -I$(CD_REF_DIR)/src/utils -I$(CD_REF_DIR)/src/include -I$(CD_REF_DIR)/stub \
	    -Irtl/storage/sim $<
	objcopy -w --keep-global-symbol='ref_cd_*' $@

build/cd-tb/cd_ref_smoke: rtl/storage/sim/cd_ref_smoke.c rtl/storage/sim/cd_ref.h $(CD_REF_DIR)/cd_86box.o
	$(CC) -std=gnu11 -O2 -Wall -Wextra -o $@ -Irtl/storage/sim $< $(CD_REF_DIR)/cd_86box.o

# The CD-ROM drive's firmware (picorv32 in rtl/storage/cdrom_drive.sv), a C
# port of 86Box's IDE/ATAPI CD-ROM code. cd-fw-native-test builds the same
# sources natively behind a model of the drive's hardware and compares them
# with the 86Box reference.
CD_FW_SRC := $(addprefix firmware/cdrom/,main.c ide.c sff.c scsi_cdrom.c cdrom.c image.c lib.c)
CD_FW_HDR := $(addprefix firmware/cdrom/,fw.h hal.h)
CD_FW_CFLAGS := --target=riscv32-unknown-elf -march=rv32imc -mabi=ilp32 -Os -ffreestanding -nostdlib -fno-builtin \
	-ffunction-sections -fdata-sections -Wall -Wno-unused-function
.PHONY: cdrom-firmware cd-fw-native-test
cdrom-firmware: build/cdrom/cdrom_firmware.mem

build/cdrom/cdrom_firmware.elf: firmware/cdrom/start.S firmware/cdrom/link.ld $(CD_FW_SRC) $(CD_FW_HDR)
	mkdir -p $(@D)/obj
	set -e; for f in firmware/cdrom/start.S $(CD_FW_SRC); do \
	    clang $(CD_FW_CFLAGS) -c -o $(@D)/obj/$$(basename $$f).o $$f; done
	ld.lld -T firmware/cdrom/link.ld --gc-sections -o $@ $(@D)/obj/start.S.o $(addprefix $(@D)/obj/,$(addsuffix .o,$(notdir $(CD_FW_SRC))))
	llvm-size $@

build/cdrom/cdrom_firmware.mem: build/cdrom/cdrom_firmware.elf firmware/cdrom/mkmem.py
	llvm-objcopy -O binary $< build/cdrom/cdrom_firmware.bin
	python3 firmware/cdrom/mkmem.py build/cdrom/cdrom_firmware.bin $@ 64

# The differential test's random part: CD_SEED, and CD_STEPS actions after
# the fixed smoke test (0 for the smoke test only).
CD_SEED ?= 1
CD_STEPS ?= 1000
cd-fw-native-test: build/cd-tb/cd_fw_native
	build/cd-tb/cd_fw_native -s $(CD_SEED) -n $(CD_STEPS)

build/cd-tb/cd_fw_native: rtl/storage/sim/cd_gen.c rtl/storage/sim/cd_native.c rtl/storage/sim/cd_dut.h rtl/storage/sim/cd_ref.h \
	    firmware/seabios/src/hw/qmtech_cue.h \
	    $(CD_FW_SRC) $(CD_FW_HDR) $(CD_REF_DIR)/cd_86box.o
	$(CC) -std=gnu11 -O2 -g -Wall -Wno-unused-function -DCD_NATIVE -o $@ -Irtl/storage/sim -Ifirmware/cdrom \
	    rtl/storage/sim/cd_gen.c rtl/storage/sim/cd_native.c $(CD_FW_SRC) $(CD_REF_DIR)/cd_86box.o

# The same generator against the RTL: cdrom_drive running the firmware, and its
# audio output (cd_rtl_top.sv), with card and memory models (cd_rtl.cpp).
# cd_gen.c's DUT is swapped at compile time.
.PHONY: cd-test
cd-test: build/cd-tb/Vcdrom_drive
	build/cd-tb/Vcdrom_drive -s $(CD_SEED) -n $(CD_STEPS)

build/cd-tb/cd_gen_rtl.o: rtl/storage/sim/cd_gen.c rtl/storage/sim/cd_dut.h rtl/storage/sim/cd_ref.h \
	    firmware/seabios/src/hw/qmtech_cue.h
	mkdir -p $(@D)
	$(CC) -std=gnu11 -O2 -g -Wall -Wno-unused-function -Dcd_native_dut=cd_rtl_dut -c -o $@ -Irtl/storage/sim $<

build/cd-tb/Vcdrom_drive: rtl/storage/cdrom_drive.sv rtl/storage/cd_audio.sv rtl/storage/sim/cd_rtl_top.sv \
	    rtl/cpu/picorv32.v rtl/storage/sim/cd_rtl.cpp rtl/storage/sim/cd_rtl.h \
	    rtl/storage/sim/cd_dut.h build/cd-tb/cd_gen_rtl.o $(CD_REF_DIR)/cd_86box.o build/cdrom/cdrom_firmware.mem
	+verilator --cc --exe --build -j $(JOBS) --top-module cd_rtl_top --Mdir $(@D)/obj -Wno-fatal -Wno-lint -Wno-style \
	    -GFIRMWARE='"$(abspath build/cdrom/cdrom_firmware.mem)"' -CFLAGS "-O2 -I$(abspath rtl/storage/sim)" \
	    rtl/storage/sim/cd_rtl_top.sv rtl/storage/cdrom_drive.sv rtl/storage/cd_audio.sv rtl/cpu/picorv32.v \
	    $(abspath rtl/storage/sim/cd_rtl.cpp) $(abspath build/cd-tb/cd_gen_rtl.o $(CD_REF_DIR)/cd_86box.o)
	cp $(@D)/obj/Vcd_rtl_top $@

# sd_host and sd_link against a model of the card on the CMD and DAT0 lines.
SD_HOST_TB_RTL := rtl/storage/sd_link.sv rtl/storage/sd_host.sv rtl/storage/sim/sd_host_tb.sv
SD_HOST_SEEDS ?= 1 2 3 4
SD_HOST_OPS ?= 300

sd-host-test: build/sd-host-tb/Vsd_host_tb
	printf "%s $(SD_HOST_OPS)\n" $(SD_HOST_SEEDS) | xargs -P $(MPU_JOBS) -L 1 $<

build/sd-host-tb/Vsd_host_tb: $(SD_HOST_TB_RTL) rtl/storage/sim/sd_host_tb.cpp
	mkdir -p $(@D)/obj
	+verilator --cc --exe --build -j $(JOBS) --top-module sd_host_tb --Mdir $(@D)/obj -CFLAGS "-O2 -std=c++20" \
	    $(SD_HOST_TB_RTL) $(abspath rtl/storage/sim/sd_host_tb.cpp)
	cp $(@D)/obj/Vsd_host_tb $@

# The floppy controller against QEMU's (MIT licence) at release v9.2.0:
# fdc.c and the headers it needs, each fetched and checked, compiled as
# fetched with fdc_qemu.c, which stands in for the rest of QEMU. fdc_qemu_stub.h
# replaces qemu/osdep.h; the other headers fdc.c includes are left empty.
# Every scenario (image sizes, read-only, no disk at first) runs random
# accesses with each seed, in parallel. fdc-mutate breaks the RTL on purpose
# and checks that the testbench notices each change.
FDC_REF_TAG := v9.2.0
FDC_REF_DIR := build/fdc-tb/reference
FDC_REF_FILES := \
	hw/block/fdc.c:1d900e1a7dc9e12fb2c9b5e7b7aec7a44f9d3dce961985a9c52a49ea2fe9e69d \
	hw/block/fdc-internal.h:a8de567e7c578260194bf2c0eaf4766c069164c8673b066daf6b343c7c594c2c \
	include/hw/block/fdc.h:f91896f9fdfaf0eac5687bdd0ced98955c6042fe986cc173e6c4a261725a970a
FDC_REF_STUBS := trace.h exec/hwaddr.h hw/block/block.h hw/irq.h hw/isa/isa.h hw/qdev-properties.h \
	hw/qdev-properties-system.h migration/vmstate.h qapi/error.h qapi/qapi-types-block.h qemu/error-report.h \
	qemu/log.h qemu/main-loop.h qemu/memalign.h qemu/module.h qemu/timer.h qom/object.h \
	sysemu/block-backend.h sysemu/blockdev.h sysemu/sysemu.h

FDC_TB_RTL := rtl/io/fdc.sv
FDC_SCENARIOS := 144 ro 720 ss 288 odd tiny empty
FDC_SEEDS ?= 1 2 3 4
FDC_STEPS ?= 4000

fdc-test: build/fdc-tb/Vfdc_tb
	for scenario in $(FDC_SCENARIOS); do printf "$$scenario %s $(FDC_STEPS)\n" $(FDC_SEEDS); done | \
	    xargs -P $(MPU_JOBS) -L 1 $<

fdc-mutate: $(FDC_REF_DIR)/fdc_qemu.o
	python3 rtl/io/sim/fdc_mutate.py --build build/fdc-tb --reference $<

build/fdc-tb/Vfdc_tb: $(FDC_TB_RTL) rtl/io/sim/fdc_tb.cpp rtl/io/sim/fdc_ref.h $(FDC_REF_DIR)/fdc_qemu.o
	mkdir -p $(@D)/obj
	+verilator --cc --exe --build -j $(JOBS) --top-module fdc -GREADID_CLOCKS=3000 --Mdir $(@D)/obj \
	    -CFLAGS "-O2 -std=c++20 -I$(abspath rtl/io/sim)" $(FDC_TB_RTL) $(abspath rtl/io/sim/fdc_tb.cpp) \
	    $(abspath $(FDC_REF_DIR)/fdc_qemu.o)
	cp $(@D)/obj/Vfdc $@

$(FDC_REF_DIR)/fetched:
	mkdir -p $(addprefix $(@D)/,src/hw/block src/include/hw/block) $(addprefix $(@D)/stub/,$(sort $(dir $(FDC_REF_STUBS))))
	touch $(addprefix $(@D)/stub/,$(FDC_REF_STUBS))
	set -e; for entry in $(FDC_REF_FILES); do \
	    file=$${entry%%:*}; \
	    curl -sSfL -o $(@D)/src/$$file.tmp https://raw.githubusercontent.com/qemu/qemu/$(FDC_REF_TAG)/$$file; \
	    echo "$${entry##*:}  $(@D)/src/$$file.tmp" | sha256sum -c --quiet; \
	    mv $(@D)/src/$$file.tmp $(@D)/src/$$file; \
	done
	touch $@

$(FDC_REF_DIR)/fdc_qemu.o: rtl/io/sim/fdc_qemu.c rtl/io/sim/fdc_qemu_stub.h rtl/io/sim/fdc_ref.h $(FDC_REF_DIR)/fetched
	cp rtl/io/sim/fdc_qemu_stub.h $(FDC_REF_DIR)/stub/qemu/osdep.h
	$(CC) -std=gnu11 -D_GNU_SOURCE -O2 -w -c -o $@ -I$(FDC_REF_DIR)/stub -I$(FDC_REF_DIR)/src/include \
	    -I$(FDC_REF_DIR)/src/hw/block -Irtl/io/sim $<

# A 64-line cache forces evictions. 16,384 lines in two ways matches the board.
CACHE_TB_RTL := rtl/memory/sim/xpm_memory_sdpram.sv rtl/memory/ddr_write_buffer.sv \
	rtl/memory/ram_cache.sv rtl/memory/sim/ram_cache_tb.sv
CACHE_TB_LINES := 64 16384

cache-test: $(foreach lines,$(CACHE_TB_LINES),build/cache-tb-$(lines)/Vram_cache_tb)
	set -e; $(foreach lines,$(CACHE_TB_LINES),echo "$(lines) lines:"; build/cache-tb-$(lines)/Vram_cache_tb;)

ARBITER_TB_RTL := rtl/memory/ddr_arbiter.sv rtl/memory/sim/ddr_arbiter_tb.sv

arbiter-test: build/arbiter-tb/Vddr_arbiter_tb
	$<

build/arbiter-tb/Vddr_arbiter_tb: $(ARBITER_TB_RTL) rtl/memory/sim/ddr_arbiter_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module ddr_arbiter_tb --Mdir $(@D) \
	    $(ARBITER_TB_RTL) $(abspath rtl/memory/sim/ddr_arbiter_tb.cpp)

# The display at 1920x1200 with 32 bits beside other traffic, on the DDR3 controller itself.
# Verilator does not take a part of its error correction with 4 AUX bits, which is not used.
DISPLAY_TB := build/display-bandwidth-tb
DISPLAY_TB_RTL := $(DISPLAY_RTL) rtl/memory/ddr_arbiter.sv
DISPLAY_TB_LOADS := rtl/memory/sim/display_bandwidth.txt

display-bandwidth-test: $(DISPLAY_TB)/obj/display_bandwidth
	xargs -P $(JOBS) -L 1 $< < $(DISPLAY_TB_LOADS) > $(DISPLAY_TB)/log 2>&1 || { grep "^ram\|Fatal" $(DISPLAY_TB)/log; false; }
	grep "^ram" $(DISPLAY_TB)/log

$(DISPLAY_TB)/obj/display_bandwidth: $(DISPLAY_TB_RTL) $(DDR3_RTL) rtl/memory/uberddr3-100.patch rtl/memory/sim/display_bandwidth_tb.sv
	mkdir -p $(@D) $(DISPLAY_TB)/ddr3
	cp $(DDR3_RTL) $(DISPLAY_TB)/ddr3/
	patch -s -d $(DISPLAY_TB)/ddr3 -p1 --batch --fuzz=0 < rtl/memory/uberddr3-100.patch
	sed -i '/AUX_WIDTH-5/s/=.*;/= 0;/' $(DISPLAY_TB)/ddr3/ddr3_controller.v
	+verilator --binary -j $(JOBS) -O3 --timescale 1ps/1ps -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-ALWNEVER \
	    -CFLAGS -O2 --top-module display_bandwidth_tb --Mdir $(@D) -o $(@F) $(DISPLAY_TB_RTL) \
	    $(DISPLAY_TB)/ddr3/ddr3_controller.v rtl/memory/sim/display_bandwidth_tb.sv

# The board's VGA and the HDMI output with its port. The ViRGE's display is the reference.
VGA_TB_RTL := rtl/board/memory_map_pkg.sv rtl/memory/ddr_write_buffer.sv \
	$(filter rtl/video/%,$(filter-out $(VIRGE_RTL) $(G3D_RTL) $(VOODOO_RTL) rtl/video/vga_pacer.sv rtl/video/video_virge.sv,$(RTL))) \
	rtl/video/virge/virge_pkg.sv rtl/video/virge/virge_display.sv

# The Voodoo's picture on the HDMI output, in place of the ViRGE's
VOODOO_DISPLAY_TB_RTL := $(HDMI_PKG) $(DISPLAY_PKG) rtl/video/virge/virge_pkg.sv $(filter rtl/video/%,$(filter-out $(HDMI_PKG) $(DISPLAY_PKG) \
	rtl/video/virge/virge_pkg.sv $(G3D_RTL) $(VOODOO_RTL) rtl/video/vga_display.sv rtl/video/vga_memory.sv \
	rtl/video/vga_registers.sv rtl/video/vesa_registers.sv rtl/video/vga_pacer.sv,$(RTL)))
voodoo-display-test: build/voodoo-display-tb/voodoo_display
	printf "+part=%s\n" 1 2 3 4 5 6 | xargs -P $(JOBS) -L 1 $<

build/voodoo-display-tb/voodoo_display: $(VOODOO_DISPLAY_TB_RTL) rtl/video/sim/voodoo_display_tb.sv
	mkdir -p $(@D)
	+verilator --binary -j $(JOBS) -O3 --timescale 1ns/1ps -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-BLKANDNBLK -CFLAGS -O2 -MAKEFLAGS OPT_FAST=-O2 \
	    --top-module voodoo_display_tb --Mdir $(@D) -o $(@F) $^

vga-test: build/vga-tb/vga_display
	$<

build/vga-tb/vga_display: $(VGA_TB_RTL) rtl/video/sim/vga_display_tb.sv
	mkdir -p $(@D)
	+verilator --binary -j $(JOBS) -O3 --timescale 1ns/1ps -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-BLKANDNBLK \
	    -CFLAGS -O2 --top-module vga_display_tb --Mdir $(@D) -o $(@F) $(VGA_TB_RTL) rtl/video/sim/vga_display_tb.sv

resampler-test: build/resampler-tb/Vsynth_resampler
	$< rtl/audio/synth_resampler.mem

build/resampler-tb/Vsynth_resampler: rtl/audio/synth_resampler.sv rtl/audio/synth_resampler.mem rtl/audio/sim/synth_resampler_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module synth_resampler --Mdir $(@D) \
	    -GCOEFFICIENT_FILE='"$(abspath rtl/audio/synth_resampler.mem)"' \
	    rtl/audio/synth_resampler.sv $(abspath rtl/audio/sim/synth_resampler_tb.cpp)

sb-resampler-test: build/sb-resampler-tb/Vsb_resampler
	$< rtl/audio/sb_resampler.mem

build/sb-resampler-tb/Vsb_resampler: rtl/audio/sb_resampler.sv rtl/audio/sb_resampler.mem rtl/audio/sim/sb_resampler_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) -O3 --top-module sb_resampler --Mdir $(@D) -CFLAGS -O2 \
	    -GCOEFFICIENT_FILE='"$(abspath rtl/audio/sb_resampler.mem)"' \
	    rtl/audio/sb_resampler.sv $(abspath rtl/audio/sim/sb_resampler_tb.cpp)

mixer-test: build/mixer-tb/Vaudio_mixer
	$<

build/mixer-tb/Vaudio_mixer: rtl/audio/audio_mixer.sv rtl/audio/sim/audio_mixer_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module audio_mixer --Mdir $(@D) -CFLAGS -O2 \
	    rtl/audio/audio_mixer.sv $(abspath rtl/audio/sim/audio_mixer_tb.cpp)

# The RTL8029 behind the Pico link, against a pin-level model of the Pico
# firmware (rtl/io/sim/net_tb.cpp).
NET_TB_RTL := rtl/board/pico_link_phy.sv rtl/board/pico_frame_io.sv rtl/board/pico_peripherals.sv \
	rtl/io/rtl8029.sv rtl/io/sim/net_tb.sv
net-test: build/net-tb/Vnet_tb
	printf "%s\n" 1 2 3 4 | xargs -P 4 -L 1 $<

build/net-tb/Vnet_tb: $(NET_TB_RTL) rtl/io/sim/net_tb.cpp
	@mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module net_tb --Mdir $(@D) -Wno-fatal -Wno-lint -Wno-style \
	    -CFLAGS "-O2 -std=c++20" $(NET_TB_RTL) $(abspath rtl/io/sim/net_tb.cpp)

# The G3D core against its model, a few minutes; and what tests it on the
# board: G3DTEST.EXE (Open Watcom) with the recording it replays
g3d-test:
	$(MAKE) -C rtl/video/g3d/sim B=$(abspath build/g3d) test

g3dtest:
	$(MAKE) -C rtl/video/g3d/sim B=$(abspath build/g3d) WATCOM=$(WATCOM) board

pci-test: build/pci-tb/Vpci_tb
	printf "%s 200000\n" 1 2 3 4 | xargs -P 4 -L 1 $<

build/pci-tb/Vpci_tb: rtl/bus/pci_config.sv rtl/bus/wb_io_decode.sv rtl/bus/sim/pci_tb.sv rtl/bus/sim/pci_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module pci_tb --Mdir $(@D) -CFLAGS -O2 \
	    rtl/bus/pci_config.sv rtl/bus/wb_io_decode.sv rtl/bus/sim/pci_tb.sv $(abspath rtl/bus/sim/pci_tb.cpp)

pic-test: build/pic-tb/Vdual_pic
	$<

build/pic-tb/Vdual_pic: rtl/io/dual_pic.sv rtl/io/pic8259.sv rtl/io/sim/pic_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module dual_pic --Mdir $(@D) -CFLAGS -O2 \
	    rtl/io/dual_pic.sv rtl/io/pic8259.sv $(abspath rtl/io/sim/pic_tb.cpp)

media-keys-test: build/media-keys-tb/Vmedia_keys
	$<

build/media-keys-tb/Vmedia_keys: rtl/io/media_keys.sv rtl/io/sim/media_keys_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module media_keys --Mdir $(@D) -CFLAGS -O2 \
	    rtl/io/media_keys.sv $(abspath rtl/io/sim/media_keys_tb.cpp)

# Uses your own ROM dumps: SC-55 directories as in rtl/audio/sc55/README.md,
# and MT-32 family control, PCM and reverb ROMs as in rtl/audio/mt32/README.md.
# ONLY=text runs the tests whose name contains the text.
SC55_ROMS ?= $(wildcard firmware/roland/sc55/mk1-v1.21 firmware/roland/sc55/mk2-v1.01 firmware/roland/sc55/st-v1.01)
LA32_ROMS ?= mt32 firmware/roland/mt32/ctrl_mt32_2_04.rom firmware/roland/mt32/pcm_mt32.rom \
	firmware/roland/mt32/chip-dumps/r15179857.ic13.bin \
	cm32l firmware/roland/cm32l/ctrl_cm32l_1_00.rom firmware/roland/cm32l/pcm_cm32l.rom \
	firmware/roland/cm32l/chip-dumps/r15179917.ic19.bin \
	mt32old firmware/roland/mt32/ctrl_mt32_1_07.rom firmware/roland/mt32/pcm_mt32.rom \
	firmware/roland/mt32/chip-dumps/r15179857.ic13.bin
# synth_core and all it needs (docs/synth-core.md).
SYNTH_CORE_RTL := $(SC55_RTL) $(MT32_RTL) $(addprefix rtl/audio/,synth_rom_cache.sv synth_rate.sv synth_work_ram.sv \
	synth_image_ram.sv synth_delay_ram.sv synth_core.sv)
SYNTH_HOST_TB_RTL := rtl/board/memory_map_pkg.sv $(SYNTH_CORE_RTL) rtl/audio/synth_host.sv rtl/audio/sim/synth_host_tb.sv
include rtl/audio/sim/verilate.mk

# The core must stand on its own, with either synth left out.
SYNTH_LINT := $(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-PINCONNECTEMPTY -Wno-GENUNNAMED \
	-Wno-VARHIDDEN -Wno-PROCASSINIT --top-module synth_core
.PHONY: synth-test-core synth-lint
synth-lint:
	$(SYNTH_LINT) $(SYNTH_CORE_RTL)
	$(SYNTH_LINT) -GMT32=0 $(filter-out $(MT32_RTL),$(SYNTH_CORE_RTL))
	$(SYNTH_LINT) -GSC55=0 -GCLOCK_HZ=50000000 $(filter-out $(SC55_RTL),$(SYNTH_CORE_RTL))

synth-test-core: synth-lint
	$(MAKE) -C rtl/audio/sc55 -j$(JOBS) lint tests
	$(MAKE) -C rtl/audio/mt32 -j$(JOBS) lint tests

synth-test: build/synth-host-tb/Vsynth_host_tb synth-test-core
	python3 rtl/audio/sim/synth_test.py $< build/synth-test $(foreach rom,$(SC55_ROMS),--sc55 $(rom)) \
	    $(foreach i,1 5 9,--mt32 $(wordlist $(i),$(shell expr $(i) + 3),$(LA32_ROMS))) $(if $(ONLY),--only "$(ONLY)")

build/synth-host-tb/Vsynth_host_tb: $(SYNTH_HOST_TB_RTL) rtl/audio/sim/synth_host_tb.cpp rtl/audio/sc55/sim/sim_inputs.h
	mkdir -p $(@D)
	+$(VERILATE) --top-module synth_host_tb --Mdir $(@D) -CFLAGS "-I$(abspath rtl/audio/sc55/sim)" \
	    $(SYNTH_HOST_TB_RTL) $(abspath rtl/audio/sim/synth_host_tb.cpp)

LOADER_TB_RTL := rtl/board/memory_map_pkg.sv rtl/memory/ddr_write_buffer.sv rtl/memory/ram_cache.sv \
	rtl/bus/wb_ram_arbiter.sv rtl/memory/flash_loader.sv rtl/memory/sim/flash_loader_tb.sv

loader-test: build/loader-tb/Vflash_loader_tb
	./$<

build/loader-tb/Vflash_loader_tb: $(LOADER_TB_RTL) rtl/memory/sim/flash_loader_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module flash_loader_tb --Mdir $(@D) -CFLAGS -O2 \
	    $(LOADER_TB_RTL) $(abspath rtl/memory/sim/flash_loader_tb.cpp)

build/cache-tb-%/Vram_cache_tb: $(CACHE_TB_RTL) rtl/memory/sim/ram_cache_tb.cpp
	mkdir -p $(@D)
	+verilator --cc --exe --build -j $(JOBS) --top-module ram_cache_tb -GLINES=$* --Mdir $(@D) \
	    $(CACHE_TB_RTL) $(abspath rtl/memory/sim/ram_cache_tb.cpp)

$(SEABIOS_OUT)/.config: firmware/seabios.config $(SEABIOS)/src/Kconfig $(SEABIOS)/vgasrc/Kconfig
	mkdir -p $(@D)
	cp $< $@
	$(MAKE) -C $(SEABIOS) OUT=$(SEABIOS_OUT)/ KCONFIG_CONFIG=$@ olddefconfig

build/bios/boot.bin build/bios/vga.bin &: $(SEABIOS_OUT)/.config $(FATFS_DIR)/fetched $(addprefix firmware/dos/fp486/,ffconf.h fetch.c netlink.c ntp.c ntp.h usblink.c link.h wlan.c wlan.h) $(shell find $(SEABIOS)/src $(SEABIOS)/scripts $(SEABIOS)/vgasrc -type f ! -name '*.pyc') $(SEABIOS)/.version $(SEABIOS)/Makefile
	$(MAKE) -C $(SEABIOS) OUT=$(SEABIOS_OUT)/ KCONFIG_CONFIG=$(SEABIOS_OUT)/.config FATFS_DIR=$(abspath $(FATFS_DIR)) PYTHON='python3 -B' EXTRAVERSION=-qmtech-486 $(SEABIOS_OUT)/bios.bin $(SEABIOS_OUT)/vgabios.bin
	mkdir -p $(@D)
	cp $(SEABIOS_OUT)/bios.bin build/bios/boot.bin
	python3 -c 'from pathlib import Path; Path("build/bios/vga.bin").write_bytes(Path("$(SEABIOS_OUT)/vgabios.bin").read_bytes().ljust(65536, b"\xff"))'

# The VGA BIOS fills C0000-CFFFF, so the option ROM scan finds nothing after it.
build/bios/firmware-vga.bin: build/bios/boot.bin build/bios/vga.bin tools/flash_image.py
	python3 tools/flash_image.py $@ bios:build/bios/boot.bin 0xc0000:build/bios/vga.bin

# The S3 BIOS (32 KiB) is padded to fill C0000-CFFFF as well. The rule
# always runs and rewrites the file only when its contents change, so naming
# another VIRGE_BIOS repacks the firmware even though the image is older.
build/bios/virge.bin: FORCE
	@test -f "$(VIRGE_BIOS)" || { echo "$(VIRGE_BIOS): the ViRGE BIOS image is missing (see rtl/video/virge/README.md, or build with VIDEO=vga)"; exit 1; }
	@mkdir -p $(@D)
	@python3 -c 'from pathlib import Path; d = Path("$(VIRGE_BIOS)").read_bytes().ljust(65536, b"\xff"); p = Path("$@"); p.exists() and p.read_bytes() == d or p.write_bytes(d)'

FORCE:

build/bios/firmware.bin: build/bios/boot.bin build/bios/virge.bin tools/flash_image.py
	python3 tools/flash_image.py $@ bios:build/bios/boot.bin 0xc0000:build/bios/virge.bin

OPENFPGALOADER ?= openFPGALoader
JTAG_CABLE ?= dirtyJtag
JTAG_FREQ ?= 16000000
FPGALOADER := $(OPENFPGALOADER) -c $(JTAG_CABLE) --freq $(JTAG_FREQ)

# Loads the bitstream into the FPGA until the next power cycle. The BIOS
# still comes from the flash's firmware area.
program: $(BITSTREAM)
	$(FPGALOADER) --write-sram $<

# Writes the bitstream and the firmware area to the core board's
# configuration flash and verifies them. The bitstream reads the flash four
# bits at a time, which needs the flash's QE bit; QMTECH ships the board with
# it set. The firmware area lies past the largest bitstream (11.5 MB).
flash: $(BITSTREAM) $(FIRMWARE_IMAGE)
	$(FPGALOADER) --fpga-part xc7k325tffg676 --write-flash --verify $<
	$(FPGALOADER) --fpga-part xc7k325tffg676 --write-flash --verify --file-type bin --offset $(FIRMWARE_OFFSET) $(FIRMWARE_IMAGE)

# Writes only the firmware area: a new BIOS without a new bitstream. The
# FPGA reloads afterwards, so the board starts over with it.
flash-firmware: $(FIRMWARE_IMAGE)
	$(FPGALOADER) --fpga-part xc7k325tffg676 --write-flash --verify --file-type bin --offset $(FIRMWARE_OFFSET) $<

ROUTED := $(dir $(BITSTREAM))routed.dcp
# Only the implementation needs the RTL; configuration options are applied
# by tools/bitstream.tcl.
$(BITSTREAM): $(ROUTED) tools/bitstream.tcl
	cd "$(@D)" && $(VIVADO) -mode batch -source ../../tools/bitstream.tcl

$(ROUTED): $(RTL) $(DDR3_RTL) rtl/memory/uberddr3-100.patch constraints/pins.xdc constraints/ddr3_pins.xdc constraints/hdmi_pins_pico.xdc constraints/pico_link.xdc constraints/cpu_timing.tcl constraints/cpu_placement.tcl tools/build.tcl tools/messages.tcl Makefile rtl/audio/synth_resampler.mem rtl/audio/sb_resampler.mem build/cdrom/cdrom_firmware.mem $(G3D_TABLES)
	mkdir -p "$(@D)/ddr3"
	cp rtl/audio/synth_resampler.mem rtl/audio/sb_resampler.mem build/cdrom/cdrom_firmware.mem $(G3D_TABLES) "$(@D)/"
	cp $(DDR3_RTL) "$(@D)/ddr3/"
	patch -d "$(@D)/ddr3" -p1 --batch --fuzz=0 < rtl/memory/uberddr3-100.patch
	cd "$(@D)" && $(VIVADO) -mode batch -source ../../tools/build.tcl -tclargs \
	    "$(VIDEO)" "$(SC55)" "$(MT32)" "$(VIRGE_3D)" "$(VIRGE_FIFO)" "$(G3D)" "$(VOODOO)" "$(VOODOO_TMUS)" $(foreach file,$(RTL),"$(abspath $(file))") \
	    $(addprefix ddr3/,$(notdir $(DDR3_RTL)))
