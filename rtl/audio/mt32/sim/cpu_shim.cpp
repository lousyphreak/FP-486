// Drives the Verilated mt32_mcs96 with the calls that the Nuked-MT32 board
// code makes on MAME's CPU. clock() is called after every LA32 partial with
// the reference's target time; the RTL computes the same target itself, so
// the shim only checks it, pulses step and serves bus transfers until the
// CPU is idle again.
#include "mt32.h"
#include "mame/i8x9x.h"
#include "Vmt32_mcs96.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>

unsigned cpu_shim_wait_seed = 0;
unsigned cpu_shim_gap = 16;

static uint32_t wait_state = 1;

mcs96_device::mcs96_device(mt32_t *_mt32) : mt32(_mt32) {}

mcs96_device::~mcs96_device()
{
    if (steps) {
        std::fprintf(stderr, "steps %llu, fabric clocks per step: mean %.1f, max %llu (instruction at %04x); "
                     "gap %u; histogram by 8",
                     (unsigned long long)steps, double(busy_clocks) / double(steps),
                     (unsigned long long)max_step_clocks, max_step_pc, cpu_shim_gap);
        for (uint64_t h : step_histogram) std::fprintf(stderr, " %llu", (unsigned long long)h);
        std::fprintf(stderr, "\n");
    }
    if (top) {
        top->final();
        delete top;
    }
}

void mcs96_device::device_start()
{
    top = new Vmt32_mcs96;
    wait_state = cpu_shim_wait_seed ? cpu_shim_wait_seed : 1;
    top->clk = 0;
    top->reset = 1;
    top->step = 0;
    top->bus_ready = 0;
    top->extint = 0;
    top->la32_sh3 = 0;
    top->knob = 1020;
    top->rx_valid = 0;
    top->eval();
    for (int i = 0; i < 4; ++i) tick();
}

void mcs96_device::device_reset()
{
    top->reset = 0;
    while (top->busy) tick();
}

// One fabric clock. A pending bus request is answered before the rising edge,
// after an optional number of wait clocks.
void mcs96_device::tick()
{
    static int wait_left = -1;
    top->bus_ready = 0;
    if (top->bus_valid) {
        if (wait_left < 0) {
            if (cpu_shim_wait_seed) {
                wait_state = wait_state * 1103515245u + 12345u;
                wait_left = (wait_state >> 16) % 4;
            } else {
                wait_left = 0;
            }
        }
        if (wait_left == 0) {
            if (top->bus_write) {
                mt32->cpu_write(top->bus_addr, top->bus_wdata);
            } else {
                top->bus_rdata = mt32->cpu_read(top->bus_addr);
            }
            top->bus_ready = 1;
            wait_left = -1;
        } else {
            --wait_left;
        }
    }
    top->extint = extint;
    top->clk = 1;
    top->eval();
    top->clk = 0;
    top->eval();
    ++fabric_clocks;
    if (top->trace_irq && cpu_hooks) cpu_hooks->irq(top->cycles, top->trace_irq_level);
    if (top->trace_insn && cpu_hooks) cpu_hooks->insn(top->cycles, top->trace_pc, top->trace_psw);
    if (top->halted) {
        std::fprintf(stderr, "cpu halted at an unsupported opcode near %04x\n", top->trace_pc);
        std::exit(3);
    }
}

void mcs96_device::clock(uint64_t cycles)
{
    ++partials;
    if (cycles != (partials * 375) >> 5) {
        std::fprintf(stderr, "clock(%llu) after %llu partials does not follow the LA32 cadence\n",
                     (unsigned long long)cycles, (unsigned long long)partials);
        std::exit(3);
    }
    if (cpu_hooks) cpu_hooks->event(top->cycles, cpu_hooks_t::STEP, uint32_t(cycles));
    i8x9x_device *self = static_cast<i8x9x_device *>(this);
    top->la32_sh3 = self->la32_sh3 ? 1 : 0;
    top->knob = mt32->get_knob();
    for (unsigned i = 0; i < cpu_shim_gap; ++i) tick();
    top->step = 1;
    tick();
    top->step = 0;
    uint64_t start = fabric_clocks;
    while (top->busy) tick();
    uint64_t used = fabric_clocks - start + 1;
    ++steps;
    busy_clocks += used;
    if (used > max_step_clocks) {
        max_step_clocks = used;
        max_step_pc = top->trace_pc;
    }
    ++step_histogram[used / 8 < 9 ? used / 8 : 9];
}

uint64_t mcs96_device::total_cycles()
{
    return top->cycles;
}

void i8x9x_device::serial_w(u8 val)
{
    if (cpu_hooks) cpu_hooks->event(top->cycles, cpu_hooks_t::SERIAL, val);
    top->rx_valid = 1;
    top->rx_data = val;
    tick();
    top->rx_valid = 0;
}

u8 i8x9x_device::pwm_value()
{
    return top->pwm;
}

void i8x9x_device::execute_set_input(int linenum, int state)
{
    if (linenum == EXTINT_LINE) {
        if (cpu_hooks) cpu_hooks->event(top->cycles, cpu_hooks_t::EXTINT, uint32_t(state));
        extint = state != 0;
        top->extint = extint;
    }
}
