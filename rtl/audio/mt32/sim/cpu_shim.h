// Replaces Nuked-MT32's mame/i8x9x.h in the co-simulation build. The board
// code (mt32.cpp, la32.cpp, lcd.cpp) talks to this class exactly as it talks
// to MAME's p8098_device; the implementation in cpu_shim.cpp runs the
// Verilated mt32_mcs96 instead.
#pragma once
#include <cstdint>
#include "emu.h"

class Vmt32_mcs96;

class mcs96_device
{
public:
    explicit mcs96_device(mt32_t *_mt32);
    virtual ~mcs96_device();

    void clock(uint64_t cycles);
    uint64_t total_cycles();

    virtual void device_start();
    virtual void device_reset();

    // Statistics for the test report.
    uint64_t steps = 0, fabric_clocks = 0, busy_clocks = 0, max_step_clocks = 0;
    uint16_t max_step_pc = 0;
    uint64_t step_histogram[10] = {};

protected:
    mt32_t *mt32;
    Vmt32_mcs96 *top = nullptr;
    uint64_t partials = 0;
    bool extint = false;

    void tick();
};

class i8x9x_device : public mcs96_device
{
public:
    enum {
        EXTINT_LINE = 0,
        HSI0_LINE,
        HSI1_LINE,
        HSI2_LINE,
        HSI3_LINE
    };

    explicit i8x9x_device(mt32_t *_mt32) : mcs96_device(_mt32) {}

    void serial_w(u8 val);
    u8 pwm_value();
    void execute_set_input(int linenum, int state);

    u8 la32_sh3 = 0;
};

class p8098_device : public i8x9x_device
{
public:
    explicit p8098_device(mt32_t *_mt32) : i8x9x_device(_mt32) {}
};

// Bus wait states for the co-simulation: none, or a pseudo-random number of
// clocks before each bus_ready.
extern unsigned cpu_shim_wait_seed;
// Idle fabric clocks before each step, standing in for the LA32 partial that
// precedes it on the board. The CPU prepares the next step during them.
extern unsigned cpu_shim_gap;
