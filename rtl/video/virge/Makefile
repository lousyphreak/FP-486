# S3 ViRGE/DX core: lint, tests and out-of-context synthesis.
#
#   make -C rtl/video/virge test      Verilator tests against 86Box
#   make -C rtl/video/virge lint      Verilator lint
#   make -C rtl/video/virge mutate    break the RTL on purpose; the tests must notice
#   make -C rtl/video/virge synth     Vivado out-of-context run, XC7K325T at 100 MHz
#   make -C rtl/video/virge ref-selftest   VGA modes set up and rendered by the reference alone
#   make -C rtl/video/virge s3d-xcheck     the 3D databook model against 86Box's 3D renderer
#
# The reference is 86Box's vid_s3_virge.c with its generic SVGA core
# (vid_svga.c, vid_svga_render.c; GPL-2.0-or-later) and the headers they
# need, fetched at a pinned master commit, checked against
# sim/reference.sha256 and patched by sim/virge_reference_patch.py.
# BIOS images are looked up in bios/ (see README.md).

VERILATOR ?= verilator
VIVADO ?= $(firstword $(wildcard $(HOME)/AMD/*/Vivado/bin/vivado) vivado)
BUILD := build
RTL := virge_pkg.sv virge_cdc.sv virge_fifo.sv virge_queue.sv virge_miu.sv virge_cpu_port.sv virge_regs.sv virge_status.sv virge_cmd_dma.sv \
       virge_s3d_regs.sv virge_s2d.sv virge_s3d_comb.sv virge_s3d_tags.sv virge_s3d_tex.sv virge_s3d.sv virge_vga_regs.sv virge_vga_mem.sv virge_display.sv virge.sv
DISPLAY_PKG := ../hdmi/hdmi_pkg.sv $(addprefix ../display/,display_pkg.sv view_pkg.sv scaler_pkg.sv crt_pkg.sv)
RTL := $(DISPLAY_PKG) $(filter-out $(DISPLAY_PKG),$(sort $(wildcard ../display/*.sv))) $(RTL)

# The style of ../display.
DISPLAY_LINT := -Wno-WIDTHEXPAND -Wno-DECLFILENAME -Wno-GENUNNAMED -Wno-PROCASSINIT -Wno-CMPCONST

REF_COMMIT := ac8929f0f8e26900dc648be4c6ad8660130931d2
REF_URL := https://raw.githubusercontent.com/86Box/86Box/$(REF_COMMIT)
REF_DIR := $(BUILD)/reference
REF_FILES := $(shell awk '{print $$2}' sim/reference.sha256)
REF_SOURCE := $(REF_DIR)/vid_s3_virge_tb.c
REF_SVGA := $(REF_DIR)/86box/src/video/vid_svga.c $(REF_DIR)/86box/src/video/vid_svga_render.c
REF_SELFTEST := $(BUILD)/ref/virge_ref_selftest
REF_CFLAGS := -O2 -std=gnu11 -w -I$(abspath $(REF_DIR))/86box/src/include -I$(abspath $(REF_DIR))/86box/src/cpu \
              -I$(abspath sim)

# Entries of the S3d FIFO. The board can also be built with the chip's 16;
# test that with S3D_FIFO=16 and a BUILD directory of its own.
S3D_FIFO ?= 4096

TB := $(BUILD)/tb/Vvirge_tb
TB_JOBS ?= $(shell nproc)
TB_SEEDS ?= 1 2 3 4
TB_LATENCIES ?= fast typical slow
TB_TESTS ?= regs mapping status s3d queue dma memory rom vga blit perf tri perf3d
# The tests of the picture. Some have less lines than real video modes, see VIDEO_MODES in
# sim/virge_tb.cpp; test-display-full has all of them, which takes minutes.
DISPLAY_TB := $(BUILD)/display-tb/Vvirge_tb
DISPLAY_MODES := 480p-short 720p-short 1080p-short 1200p-short
DISPLAY_FULL_MODES := 640x480 1280x720 1920x1080 1920x1200

.PHONY: test test-queue test-display test-display-full lint mutate synth reference ref-selftest s3d-xcheck capture replay clean

test: $(TB) test-queue test-display
	{ for t in $(TB_TESTS); do for s in $(TB_SEEDS); do for l in $(TB_LATENCIES); do \
	  echo "$$t $$s $$l"; done; done; done; } | \
	    VIRGE_BIOS_DIR=bios xargs -P $(TB_JOBS) -L 1 $(TB)

# The deep FIFO on its own, small enough to fill and drain often, and at its size on the board.
QUEUE_DEPTHS := 16 32 64 4096
test-queue: $(QUEUE_DEPTHS:%=$(BUILD)/queue-tb/%/Vvirge_queue)
	set -e; for t in $^; do $$t; done
$(BUILD)/queue-tb/%/Vvirge_queue: virge_queue.sv virge_fifo.sv sim/virge_queue_tb.cpp
	mkdir -p $(@D)
	$(VERILATOR) --cc --exe --build -O3 $(DISPLAY_LINT) --top-module virge_queue -GWIDTH=32 -GDEPTH=$* --Mdir $(@D) \
	    -CFLAGS "-O2 -std=c++20 -DDEPTH=$*" virge_queue.sv virge_fifo.sv $(abspath sim/virge_queue_tb.cpp)

display_tests = for t in display pictures; do for m in $1; do echo "$$t 1 typical $$m"; done; done
test-display: $(DISPLAY_TB)
	{ $(call display_tests,$(DISPLAY_MODES)); for part in 1 2 3 4; do echo "retrace $$part typical"; done; \
	  for t in display pictures; do echo "$$t 2 fast 1200p-short"; echo "$$t 3 slow 720p-short"; done; } | \
	    VIRGE_BIOS_DIR=bios xargs -P $(TB_JOBS) -L 1 $(DISPLAY_TB)
test-display-full: $(DISPLAY_TB)
	{ $(call display_tests,$(DISPLAY_FULL_MODES)); } | VIRGE_BIOS_DIR=bios xargs -P $(TB_JOBS) -L 1 $(DISPLAY_TB)

# A real S3D program captured on a patched 86Box (sim/virge_capture.py),
# then replayed into the core with its pictures compared (VIRGE_REPLAY_*
# variables in the replay test narrow it down). SCENARIO=bios captures the
# video BIOS from power-on through its text, VGA and VESA modes instead,
# with BIOS=s3 or BIOS=diamond.
SCENARIO ?= game
BIOS ?= s3
CAPTURE := $(BUILD)/$(if $(filter bios,$(SCENARIO)),capture-bios-$(BIOS),capture)
capture:
	python3 sim/virge_capture.py --build $(BUILD) --scenario $(SCENARIO) --bios $(BIOS)

replay: $(TB)
	mkdir -p $(CAPTURE)/replay
	VIRGE_BIOS_DIR=bios VIRGE_REPLAY=$(CAPTURE) $(TB) replay 1 typical
	python3 sim/virge_replay_pictures.py $(CAPTURE)

lint:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM $(DISPLAY_LINT) --top-module virge $(RTL)

mutate: $(BUILD)/ref/libvirgeref.a
	python3 sim/virge_mutate.py --build $(BUILD) --verilator $(VERILATOR)

reference: $(REF_SOURCE)

$(REF_SOURCE): sim/reference.sha256 sim/virge_reference_patch.py
	rm -rf $(REF_DIR)/86box
	for f in $(REF_FILES); do \
	    mkdir -p $(REF_DIR)/86box/$$(dirname $$f) && \
	    curl -sSfL -o $(REF_DIR)/86box/$$f $(REF_URL)/$$f || exit 1; done
	cd $(REF_DIR)/86box && sha256sum -c --quiet $(abspath sim/reference.sha256)
	python3 sim/virge_reference_patch.py $(REF_DIR)/86box/src/video/vid_s3_virge.c $@

# The SVGA core sources are fetched with the rest by the $(REF_SOURCE) rule.
$(BUILD)/ref/libvirgeref.a: $(REF_SOURCE) sim/virge_ref_env.c sim/virge_ref.h sim/virge_s3d_model.c \
                           sim/virge_s3d_model.h
	mkdir -p $(@D)
	$(CC) $(REF_CFLAGS) -c $(REF_SOURCE) -o $(@D)/vid_s3_virge.o
	for f in $(REF_SVGA); do \
	    $(CC) $(REF_CFLAGS) -c $$f -o $(@D)/$$(basename $$f .c).o || exit 1; done
	$(CC) $(REF_CFLAGS) -Wall -Wextra -c sim/virge_ref_env.c -o $(@D)/virge_ref_env.o
	$(CC) -O2 -std=gnu11 -Wall -Wextra -c sim/virge_s3d_model.c -o $(@D)/virge_s3d_model.o
	ar rcs $@ $(@D)/vid_s3_virge.o $(@D)/vid_svga.o $(@D)/vid_svga_render.o $(@D)/virge_ref_env.o \
	    $(@D)/virge_s3d_model.o

# VGA modes set up through the virge_ref.h API and rendered by the reference
# alone; the frames are written to $(BUILD)/ref/*.ppm.
ref-selftest: $(REF_SELFTEST)
	$(REF_SELFTEST) bios $(BUILD)/ref

$(REF_SELFTEST): sim/virge_ref_selftest.c sim/virge_ref.h $(BUILD)/ref/libvirgeref.a
	$(CC) -O2 -std=gnu11 -Wall -Wextra -Isim sim/virge_ref_selftest.c $(BUILD)/ref/libvirgeref.a -lm -o $@

# 3D triangles drawn by the databook model and by 86Box's renderer, on what
# the two should draw alike (see the file).
S3D_XCHECK := $(BUILD)/ref/virge_s3d_xcheck
s3d-xcheck: $(S3D_XCHECK)
	$(S3D_XCHECK) bios 3000 1

$(S3D_XCHECK): sim/virge_s3d_xcheck.c sim/virge_ref.h sim/virge_s3d_model.h $(BUILD)/ref/libvirgeref.a
	$(CC) -O2 -std=gnu11 -Wall -Wextra -Isim sim/virge_s3d_xcheck.c $(BUILD)/ref/libvirgeref.a -lm -o $@

$(TB): $(RTL) sim/virge_tb.cpp sim/virge_ref.h $(BUILD)/ref/libvirgeref.a
	mkdir -p $(@D)
	$(VERILATOR) --cc --exe --build -j $(TB_JOBS) -O3 $(DISPLAY_LINT) --top-module virge -GS3D_FIFO=$(S3D_FIFO) --public-flat-rw --Mdir $(@D)/obj \
	    -CFLAGS "-O2 -std=c++20 -DS3D_FIFO=$(S3D_FIFO) -I$(abspath sim)" -LDFLAGS "$(abspath $(BUILD)/ref/libvirgeref.a)" \
	    -o Vvirge_tb $(RTL) $(abspath sim/virge_tb.cpp)
	cp $(@D)/obj/Vvirge_tb $@

$(DISPLAY_TB): $(RTL) sim/virge_tb.cpp sim/virge_display.vlt sim/virge_ref.h $(BUILD)/ref/libvirgeref.a
	mkdir -p $(@D)
	$(VERILATOR) --cc --exe --build -j $(TB_JOBS) -O3 $(DISPLAY_LINT) -Wno-UNOPTFLAT +define+NO_VIRGE_3D --top-module virge \
	    --Mdir $(@D)/obj -CFLAGS "-O2 -std=c++20 -DDISPLAY_TB -I$(abspath sim)" \
	    -LDFLAGS "$(abspath $(BUILD)/ref/libvirgeref.a)" -o Vvirge_tb sim/virge_display.vlt $(RTL) $(abspath sim/virge_tb.cpp)
	cp $(@D)/obj/Vvirge_tb $@

synth:
	mkdir -p $(BUILD)/synth
	cd $(BUILD)/synth && $(VIVADO) -mode batch -nojournal -nolog -source $(abspath synth/virge_ooc.tcl) \
	    -tclargs $(abspath .) $(RTL)

clean:
	rm -rf $(BUILD)

# DMATEST.EXE compares the command DMA with direct register writes on the
# board, from DOS (Open Watcom).
WATCOM ?= /opt/watcom
.PHONY: dmatest
dmatest: build/dos/DMATEST.EXE
build/dos/DMATEST.EXE: dos/dmatest.c
	mkdir -p $(@D)
	WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH \
	    wcl386 -q -bt=dos -mf -4r -fpi87 -fp3 -onatx -w3 -l=dos32a -fo=$(@D)/ -fe=$@ $<
