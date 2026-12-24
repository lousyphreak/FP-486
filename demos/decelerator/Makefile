# DECELERATOR: make        build/DECEL.EXE (Open Watcom, NASM, Python with Pillow)
#              make host   the same demo on the PC, drawing with the core's model
#              make song.wav   the music through Munt (MUNT=its build, ROMS=...)
WATCOM ?= /opt/watcom
MODEL := ../../rtl/video/virge/sim
ROMS ?= ../../firmware/roland/mt32
CONTROL ?= ctrl_mt32_1_07.rom
MUNT ?= munt
SHARED := virge ring tri mesh gfx city scenes
HEADERS := $(wildcard src/*.h) src/tri.inc
WCC := WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH

.PHONY: all host song.wav clean
.DELETE_ON_ERROR:
all: build/DECEL.EXE
host: build/decel-host

build:
	mkdir -p $@
build/font.h build/logo.h &: tools/assets.py | build
	python3 tools/assets.py build/font.h build/logo.h
build/song.h build/beats.h &: tools/song.py | build
	python3 tools/song.py build/song.h build/beats.h

build/copies.obj: src/copies.asm | build
	nasm -f obj -o $@ $<
build/%.obj: src/%.c $(HEADERS) build/font.h build/logo.h build/song.h build/beats.h
	$(WCC) wcc386 -q -bt=dos -mf -4r -fp3 -fpi87 -onatxhl+ -zp4 -za99 -w3 -we -wcd=201 -i=src -i=build -fo=$@ $<
build/textures.bin: build/decel-host
	build/decel-host textures $@
build/textures.obj: src/textures.asm build/textures.bin
	nasm -f obj -i build/ -o $@ $<
build/DECEL.EXE: $(addprefix build/,$(addsuffix .obj,main music $(SHARED) copies textures))
	$(WCC) wcl386 -q -bt=dos -l=dos32a -fe=$@ $^

build/decel-host: host/host.c $(addprefix src/,$(addsuffix .c,$(SHARED) textures)) $(HEADERS) build/font.h build/logo.h build/beats.h
	$(CC) -O2 -DHOST -fwrapv -fno-strict-aliasing -Wall -Wno-parentheses -Wno-unused-function -Isrc -Ibuild -I$(MODEL) \
	    -o $@ host/host.c $(addprefix src/,$(addsuffix .c,$(SHARED) textures)) $(MODEL)/virge_s3d_model.c -lm

build/munt: host/munt.c build/song.h
	$(CC) -O2 -Wall -Ibuild -I$(MUNT)/include -o $@ $< $(MUNT)/libmt32emu.a -lstdc++ -lm
song.wav: build/munt
	build/munt $(ROMS)/$(CONTROL) $(ROMS)/pcm_mt32.rom build/song.wav

clean:
	rm -rf build
