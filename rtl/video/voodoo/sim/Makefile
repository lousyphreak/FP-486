# make test      the Voodoo's parts, then traces through it with the G3D core and
#                with the model of the core: the pictures have to be the same
# make compare   the traces of TRACES (reference/Makefile) against 86Box
# make adjusted  the generated ones of TRACES with start values at the vertex (adjust.cpp),
#                in $(B)/adjusted; PLAYER is the reference's program `play`
B ?= /tmp/voodoo-sim
JOBS ?= 16
G3D := ../../g3d
VOODOO := ../voodoo_pkg.sv $(filter-out ../voodoo_pkg.sv,$(wildcard ../*.sv))
UTIL := $(G3D)/g3d_pkg.sv $(G3D)/g3d_util.sv
VERILATE := verilator --cc --exe --build -j $(JOBS) -O3 --x-assign fast --x-initial fast $(TRACEFLAG) -Wno-fatal -Wno-WIDTH -Wno-SYMRSVDWORD \
  -MAKEFLAGS "OPT_FAST=-O2 OPT_SLOW=-O0 OPT_GLOBAL=-O2"

$(B)/parts: $(VOODOO) voodoo_parts_tb.sv voodoo_parts_tb.cpp $(G3D)/sim/g3d_voodoo_combine.h $(G3D)/sim/g3d_voodoo_tex.h
	mkdir -p $(B)
	$(VERILATE) -CFLAGS "-std=c++20 -I$(CURDIR)" --top-module voodoo_parts_tb --Mdir $(B)/oparts $(abspath $(UTIL) $(VOODOO) voodoo_parts_tb.sv voodoo_parts_tb.cpp) \
	  -o ../parts > $(B)/logparts 2>&1 || (grep -m10 -A5 -i error $(B)/logparts; false)

# voodoo.sv with the model of the G3D core: one texture unit, two
MODEL ?= $(G3D)/sim
define alone
$(B)/voodoo$(1): $(VOODOO) $(UTIL) voodoo_tb.cpp reference/trace.h $(MODEL)/g3d_model.cpp $(MODEL)/g3d_model.h
	mkdir -p $(B)
	cp $(G3D)/g3d_sfu.mem $(B)
	$(VERILATE) -GTWO_TMUS=$(2) -GLINE_CLOCKS=76 -CFLAGS "-std=c++20 -I$(CURDIR) -I$(abspath $(MODEL)) -I$(abspath $(G3D)/sim)" --top-module voodoo --Mdir $(B)/ovoodoo$(1) \
	  $(abspath $(UTIL) $(VOODOO) voodoo_tb.cpp $(MODEL)/g3d_model.cpp) -o ../voodoo$(1) > $(B)/logvoodoo$(1) 2>&1 || (grep -m10 -A5 -i error $(B)/logvoodoo$(1); false)
endef
$(eval $(call alone,1,0))
$(eval $(call alone,2,1))

# All of g3d_device with a memory that takes its time: the core with only the
# Voodoo's part, one texture unit and two, and the full one
CORE := $(G3D)/g3d_pkg.sv $(filter-out $(G3D)/g3d_pkg.sv,$(wildcard $(G3D)/*.sv))
define whole
$(B)/$(1): $(VOODOO) $(CORE) voodoo_tb.cpp reference/trace.h $(wildcard $(G3D)/*.mem)
	mkdir -p $(B)
	cp $(G3D)/*.mem $(B)
	$(VERILATE) --output-split 15000 --output-split-cfuncs 3000 -GVOODOO=1 -GVOODOO_TWO_TMUS=$(2) -GFULL=$(3) -CFLAGS "-std=c++20 -DDEVICE $(if $(filter 0,$(3)),-DVOODOO_ONLY) -I$(CURDIR)" --top-module g3d_device \
	  --Mdir $(B)/o$(1) $(abspath $(CORE) $(VOODOO) voodoo_tb.cpp) -o ../$(1) > $(B)/log$(1) 2>&1 || (grep -m10 -A5 -i error $(B)/log$(1); false)
endef
$(eval $(call whole,device,0,0))
$(eval $(call whole,device2,1,0))
$(eval $(call whole,full,0,1))
$(eval $(call whole,full2,1,1))

$(B)/adjust: adjust.cpp reference/trace.h
	mkdir -p $(B)
	g++ -std=c++20 -O2 $< -o $@
$(B)/made/ready: $(B)/adjust reference/generate.cpp reference/trace.h
	$(MAKE) -C reference B=$(B) $(B)/generate
	mkdir -p $(B)/made/plain
	$(B)/generate $(B)/made/plain
	cd $(B)/made && for t in plain/*.trace; do $(B)/adjust $$t $$(basename $$t); done
	touch $@

# The longest first, those for two texture units with their own programs
play = ls -S $(1)/*.trace | grep -v tmu2 | xargs -P $(JOBS) -I{} $(B)/$(2)
play2 = ls $(1)/*tmu2*.trace | xargs -r -P $(JOBS) -I{} $(B)/$(2)
test: $(B)/parts $(B)/voodoo1 $(B)/voodoo2 $(B)/device $(B)/device2 $(B)/full $(B)/full2 $(B)/made/ready
	cd $(B) && ./parts
	mkdir -p $(B)/one $(B)/two
	cd $(B) && $(call play,made,voodoo1 -keep one {}) > one.txt; $(call play2,made,voodoo2 -keep one {}) >> one.txt; true
	cd $(B) && $(call play,made,device -keep two {}) > two.txt; $(call play2,made,device2 -keep two {}) >> two.txt; true
	diff -r $(B)/one $(B)/two
	cd $(B) && $(call play,made,full -keep two {}) > full.txt; $(call play2,made,full2 -keep two {}) >> full.txt; true
	diff -r $(B)/one $(B)/two
	cd $(B) && $(call play,made,full -share -keep two {}) > shared.txt || true
	diff -r $(B)/one $(B)/two
	cd $(B) && $(call play,made,device -pauses -keep two {}) > paused.txt || true
	diff -r $(B)/one $(B)/two && ls $(B)/one | wc -l | sed 's/$$/ buffers are the same with the G3D core, with only its Voodoo part and with its model, also while the core is shared and with pauses/'
compare: $(B)/voodoo1 $(B)/voodoo2
	cd $(B) && ($(call play,$(TRACES),voodoo1 {}); $(call play2,$(TRACES),voodoo2 {}))
adjusted: $(B)/adjust
	mkdir -p $(B)/adjusted
	cd $(TRACES) && for t in $$(ls *.trace | grep -v glide); do $(B)/adjust $$t $(B)/adjusted/$$t; done
	cd $(B)/adjusted && ls *.trace | xargs -P $(JOBS) -n 1 $(PLAYER) -fill
.PHONY: test compare adjusted
