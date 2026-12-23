# SPDX-License-Identifier: GPL-2.0-or-later
#
# How the synth tests build their simulations. clang's models run about 1.6
# times as fast as gcc's.
SIM_CXX ?= $(or $(shell command -v clang++),g++)
JOBS ?= $(shell nproc)
VERILATOR ?= verilator
VERILATE = $(VERILATOR) --cc --exe --build -j $(JOBS) -O3 --x-assign fast --x-initial fast --no-assert \
	-MAKEFLAGS "OPT_FAST=-O3 CXX=$(SIM_CXX) LINK=$(SIM_CXX)" -CFLAGS "-std=c++20 -O3 -march=native"
