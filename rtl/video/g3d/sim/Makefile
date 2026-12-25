# make            the test program
# make test       scenes and random state against the model
# make perf       measurements with the DDR3 controller
# make pictures   the scenes drawn by the model
B ?= /tmp/g3d-sim
RTL := $(addprefix ../,g3d_pkg.sv g3d_util.sv g3d_fp.sv g3d_cp.sv g3d_commands.sv g3d_vfetch.sv g3d_vs.sv g3d_grad.sv g3d_prim.sv g3d_setup.sv g3d_raster.sv g3d_z.sv \
       g3d_color.sv g3d_interp.sv g3d_tmu.sv g3d_combine.sv g3d_clear.sv g3d_mem.sv g3d.sv)
TABLES := ../g3d_sfu.mem ../g3d_rcp.mem ../g3d_trc.mem
TRACEFLAG ?=
JOBS ?= 16

$(B)/tb: $(RTL) g3d_log.sv g3d_tb.cpp g3d_model.cpp g3d_model.h g3d_voodoo_tex.h g3d_scenes.h g3d_gradients.h ../lib/g3d.c ../lib/g3d.h $(TABLES)
	mkdir -p $(B)
	cp $(TABLES) $(B)
	gcc -O2 -c ../lib/g3d.c -o $(B)/lib.o
	verilator --cc --exe --build -j $(JOBS) -O3 --x-assign fast --x-initial fast $(TRACEFLAG) -Wno-fatal -Wno-WIDTH --top-module g3d --Mdir $(B)/o \
	  --output-split 15000 --output-split-cfuncs 3000 -CFLAGS -std=c++20 -MAKEFLAGS "OPT_FAST=-O2 OPT_SLOW=-O0 OPT_GLOBAL=-O2" \
	  $(abspath $(RTL)) $(abspath g3d_log.sv g3d_tb.cpp g3d_model.cpp) $(B)/lib.o -o ../tb > $(B)/log 2>&1 || (grep -m10 -A5 -i error $(B)/log; false)

# The same tests through the board's side of the core
$(B)/device: $(RTL) ../g3d_counters.sv ../g3d_device.sv g3d_tb.cpp g3d_device_tb.h g3d_model.cpp g3d_model.h g3d_voodoo_tex.h g3d_scenes.h g3d_gradients.h ../lib/g3d.c ../lib/g3d.h $(TABLES)
	mkdir -p $(B)
	cp $(TABLES) $(B)
	gcc -O2 -c ../lib/g3d.c -o $(B)/libd.o
	verilator --cc --exe --build -j $(JOBS) -O3 --x-assign fast --x-initial fast $(TRACEFLAG) -Wno-fatal -Wno-WIDTH --top-module g3d_device --Mdir $(B)/od \
	  --output-split 15000 --output-split-cfuncs 3000 -CFLAGS "-std=c++20 -DDEVICE" -MAKEFLAGS "OPT_FAST=-O2 OPT_SLOW=-O0 OPT_GLOBAL=-O2" \
	  $(abspath $(RTL) ../g3d_counters.sv ../g3d_device.sv) $(abspath g3d_tb.cpp g3d_model.cpp) $(B)/libd.o -o ../device > $(B)/logd 2>&1 || (grep -m10 -A5 -i error $(B)/logd; false)

# The measurements need the board's DDR3 controller, patched as in its build.
DDR3 := ../../../../UberDDR3/rtl
$(B)/perf: $(RTL) g3d_perf.sv g3d_perf.cpp g3d_bench.h g3d_model.cpp g3d_model.h g3d_voodoo_tex.h g3d_scenes.h g3d_gradients.h ../lib/g3d.c ../lib/g3d.h $(TABLES)
	mkdir -p $(B)/ddr3
	cp $(TABLES) $(B)
	cp $(DDR3)/ddr3_controller.v $(DDR3)/ddr3_top.v $(DDR3)/ddr3_phy.v $(B)/ddr3
	patch -s -d $(B)/ddr3 -p1 --batch --fuzz=0 < ../../../memory/uberddr3-100.patch
	sed -i '/AUX_WIDTH-5/s/=.*;/= 0;/' $(B)/ddr3/ddr3_controller.v
	gcc -O2 -c ../lib/g3d.c -o $(B)/lib.o
	verilator --cc --exe --build --timing -j $(JOBS) -O3 --x-assign fast --x-initial fast -Wno-fatal -Wno-WIDTH -Wno-lint --top-module g3d_perf --Mdir $(B)/operf \
	  --output-split 15000 --output-split-cfuncs 3000 -CFLAGS -std=c++20 -MAKEFLAGS "OPT_FAST=-O2 OPT_SLOW=-O0 OPT_GLOBAL=-O2" \
	  $(abspath $(RTL)) $(B)/ddr3/ddr3_controller.v $(abspath g3d_perf.sv g3d_perf.cpp g3d_model.cpp) $(B)/lib.o -o ../perf > $(B)/logp 2>&1 || (grep -m10 -A5 -i error $(B)/logp; false)
perf: $(B)/perf
	cd $(B) && ./perf g3d_sfu.mem

# The Voodoo's combine modes on the model's combiners, against its formulas
$(B)/voodoo-combine: g3d_voodoo_combine_tb.cpp g3d_voodoo_combine.h g3d_model.cpp g3d_model.h
	mkdir -p $(B)
	g++ -std=c++20 -O2 g3d_voodoo_combine_tb.cpp g3d_model.cpp -o $@ -lpthread

$(B)/counters: ../g3d_counters.sv g3d_counters_tb.cpp
	mkdir -p $(B)
	verilator --cc --exe --build -O3 -Wno-fatal -Wno-WIDTH -GN=109 -CFLAGS "-std=c++20 -O2" --top-module g3d_counters --Mdir $(B)/ocounters $(abspath $^) -o ../counters > $(B)/logcounters 2>&1 \
	  || (grep -m10 -A5 -i error $(B)/logcounters; false)

# Tests that do not depend on each other run side by side.
test: $(B)/tb $(B)/device $(B)/voodoo-combine $(B)/counters
	$(B)/counters
	$(B)/voodoo-combine
	cd $(B) && (for i in $$(seq 0 5 75); do echo random:$$i:5:6:30 vdepth:$$i:2:6:30; done; for i in 200 203 206 209; do echo vtex:$$i:3:8:30; done) | xargs -P $(JOBS) -n 1 ./device g3d_sfu.mem
	cd $(B) && (for s in lit textured effects voodootex vcomb gradients; do echo $$s; done; for i in $$(seq 0 15 165); do echo vtex:$$i:15 vtexgrad:$$i:5; done; for i in $$(seq 0 20 380); do echo random:$$i:20; done; for i in $$(seq 0 20 180); do echo grad:$$i:20 vdepth:$$i:20; done; for i in $$(seq 0 40 160); do echo vcomb:$$i:40; done) | xargs -P $(JOBS) -n 1 ./tb g3d_sfu.mem

pictures:
	mkdir -p $(B)/pictures
	gcc -O2 -c ../lib/g3d.c -o $(B)/lib.o
	g++ -std=c++20 -O2 g3d_pictures.cpp g3d_model.cpp $(B)/lib.o -o $(B)/draw
	$(B)/draw ../g3d_sfu.mem $(B)/pictures
.PHONY: test perf pictures

# For the board: the DOS test (Open Watcom) and what it replays
WATCOM ?= /opt/watcom
board: $(B)/dos/G3DTEST.EXE $(B)/dos/G3DTEST.DAT
$(B)/dos/G3DTEST.EXE: ../dos/g3dtest.c ../lib/g3d.c ../lib/g3d.h
	mkdir -p $(@D)
	WATCOM=$(WATCOM) INCLUDE=$(WATCOM)/h PATH=$(WATCOM)/binl64:$(WATCOM)/binl:$(WATCOM)/binw:$$PATH \
	  wcl386 -q -bt=dos -mf -4r -fpi87 -fp3 -onatx -w3 -wcd=201 -l=dos32a -fo=$(@D)/ -fe=$@ $(abspath ../dos/g3dtest.c ../lib/g3d.c)
$(B)/dos/G3DTEST.DAT: g3d_record.cpp g3d_bench.h g3d_scenes.h g3d_gradients.h g3d_model.cpp g3d_model.h g3d_voodoo_tex.h ../lib/g3d.c ../lib/g3d.h
	mkdir -p $(@D)
	gcc -O2 -c ../lib/g3d.c -o $(B)/librec.o
	g++ -std=c++20 -O2 g3d_record.cpp g3d_model.cpp $(B)/librec.o -o $(B)/record
	$(B)/record ../g3d_sfu.mem $@
.PHONY: board
