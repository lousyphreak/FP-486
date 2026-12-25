# The reference of the Voodoo: 86Box's code plays traces and writes what a
# card would have in its buffers.
#   make            the player and the generator of the hand-written traces
#   make traces     all traces and references in $(TRACES); with GLIDE set also
#                   those of programs that run on 3dfx' Glide 2.x
#   make fetch      gets 86Box's sources (GPL-2.0-or-later) into $(BOX86)
# BOX86 holds 86Box's vid_voodoo*.c and .h, GLIDE
# the src directory of a clone of github.com/sezero/glide.
B ?= /tmp/voodoo-reference
BOX86 ?= $(B)/86box
TRACES ?= $(B)/traces
JOBS ?= 8
BOX86_COMMIT := d4a4f0d52a735b103972bd66f47302f8624cbd36
SOURCES := vid_voodoo.c vid_voodoo_blitter.c vid_voodoo_display.c vid_voodoo_fb.c vid_voodoo_reg.c vid_voodoo_render.c vid_voodoo_setup.c vid_voodoo_texture.c
TAKEN := $(addprefix vid_voodoo_,common.h dither.h regs.h render.h banshee.h banshee_blitter.h blitter.h display.h fb.h fifo.h reg.h setup.h texture.h)
SHIMMED := 86box.h machine.h device.h mem.h pci.h rom.h timer.h plat.h thread.h video.h vid_svga.h bswap.h
HERE := $(abspath .)
ALL := $(B)/play $(B)/generate
all: $(ALL)

$(B)/include/ready: shim.h Makefile $(addprefix $(BOX86)/,$(TAKEN))
	mkdir -p $(B)/include/86box $(B)/64 $(B)/32
	cd $(B)/include/86box && for h in $(SHIMMED); do ln -sf $(HERE)/shim.h $$h; done && for h in $(TAKEN); do ln -sf $(abspath $(BOX86))/$$h $$h; done
	ln -sf $(HERE)/shim.h $(B)/include/cpu.h
	touch $@
# without __amd64__ there is no recompiler
CFLAGS := -O2 -U__amd64__ -std=gnu17 -fwrapv -fno-strict-aliasing -w -msse2 -mfpmath=sse -I$(B)/include -I$(HERE) -I$(BOX86) -include $(HERE)/shim.h
$(B)/%/box86.o: box86.c box86.h shim.h $(BOX86)/vid_voodoo_fifo.c $(B)/include/ready
	gcc -m$* $(CFLAGS) -c $< -o $@
define compiled
$(B)/$(1)/$(2:.c=.o): $(BOX86)/$(2) shim.h $(B)/include/ready
	gcc -m$(1) $(CFLAGS) -c $$< -o $$@
endef
$(foreach bits,32 64,$(foreach source,$(SOURCES),$(eval $(call compiled,$(bits),$(source)))))
objects = $(B)/$(1)/box86.o $(addprefix $(B)/$(1)/,$(SOURCES:.c=.o))

$(B)/play: play.cpp trace.h box86.h $(call objects,64)
	g++ -std=c++20 -O2 play.cpp $(call objects,64) -o $@
$(B)/generate: generate.cpp trace.h
	g++ -std=c++20 -O2 generate.cpp -o $@

# Glide for this machine: its sources with the accesses to the card redirected
# by glide.sed, without assembler. Its pointers are of 32 bits.
G := $(B)/glide/glide2x/sst1
GLIDE_CODE := $(addprefix $(G)/glide/src/,gsplash.c g3df.c gu.c guclip.c gpci.c gump.c diglide.c disst.c ditex.c gbanner.c gerror.c gmovie.c digutex.c ddgump.c \
	gaa.c gdraw.c gglide.c glfb.c gsst.c gtex.c gtexdl.c gutex.c gxdraw.c) $(addprefix $(G)/init/,init.c gdebug.c vgdrvr.c) \
	$(addprefix $(G)/init/initvg/,gamma.c dac.c video.c parse.c sli.c util.c info.c print.c sst1init.c) $(addprefix $(B)/glide/swlibs/fxmisc/,fxos.c fximg.c)
GLIDE_FLAGS := -m32 -msse2 -mfpmath=sse -DINIT_LINUX -DGLIDE_HARDWARE -DGLIDE_DEFAULT_GAMMA=1.3f -DGLIDE_LIB=1 -DSST1 -DGLIDE_PLUG -DGLIDE_SPLASH \
	-DGLIDE_USE_C_TRISETUP -I$(G)/glide/src -I$(G)/incsrc -I$(G)/init -I$(G)/init/initvg $(addprefix -I$(B)/glide/swlibs/,fxmisc newpci/pcilib fxmemmap)
$(B)/glide/ready: glide.sed Makefile
	test -d "$(GLIDE)/glide2x/sst1"
	rm -rf $(B)/glide && mkdir -p $(B)/glide/glide2x && cp -r $(GLIDE)/swlibs $(B)/glide/ && cp -r $(GLIDE)/glide2x/sst1 $(B)/glide/glide2x/
	sed -i -f $(HERE)/glide.sed $(addprefix $(G)/,incsrc/sst.h glide/src/glfb.c glide/src/gbanner.c init/initvg/util.c init/initvg/info.c)
	gcc $(GLIDE_FLAGS) -w $(G)/glide/src/fxgasm.c -o $(B)/glide/fxgasm
	$(B)/glide/fxgasm -inline > $(G)/glide/src/fxinline.h
	$(B)/glide/fxgasm -hex > $(G)/glide/src/fxgasm.h
	touch $@
$(B)/glide/libglide.a: $(B)/glide/ready
	cd $(B)/glide && printf '%s\n' $(GLIDE_CODE) | xargs -P $(JOBS) -n 1 gcc $(GLIDE_FLAGS) -std=gnu89 -O1 -fno-strict-aliasing -fwrapv -w -c
	cd $(B)/glide && ar rcs $@ *.o
$(B)/glide-programs: glide_programs.cpp glide_card.cpp glide_card.h trace.h box86.h $(B)/glide/libglide.a $(call objects,32)
	g++ -std=c++20 -O1 -w $(GLIDE_FLAGS) glide_programs.cpp glide_card.cpp $(B)/glide/libglide.a $(call objects,32) -lm -o $@

$(BOX86)/%:
	mkdir -p $(BOX86)
	curl -sf https://raw.githubusercontent.com/86Box/86Box/$(BOX86_COMMIT)/src/$(if $(filter %.h,$*),include/86box,video)/$* -o $@
fetch: $(addprefix $(BOX86)/,$(SOURCES) $(TAKEN) vid_voodoo_fifo.c)
traces: $(ALL) $(if $(GLIDE),$(B)/glide-programs)
	mkdir -p $(TRACES)
	$(B)/generate $(TRACES)
	$(if $(GLIDE),$(B)/glide-programs $(TRACES))
	cd $(TRACES) && rm -f *.trace.*.ref && ls *.trace | xargs -P $(JOBS) -n 1 $(B)/play -fill
.PRECIOUS: $(BOX86)/%
.PHONY: all fetch traces
