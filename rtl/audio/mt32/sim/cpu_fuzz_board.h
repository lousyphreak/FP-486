// Board for the random-program test: replaces Nuked-MT32's mt32.h, so that
// MAME's p8098 core and the co-simulation shim both run against 64 KiB of
// RAM. cpu_fuzz.cpp defines the methods.
#pragma once
#include <stdint.h>

class mcs96_device;
class i8x9x_device;
class p8098_device;

// The trace hooks of cpu_reference.patch.
struct cpu_hooks_t
{
    virtual ~cpu_hooks_t() {}
    virtual void bus(uint64_t cycle, uint16_t address, uint8_t data, bool write) = 0;
    virtual void insn(uint64_t cycle, uint16_t pc, uint16_t psw) = 0;
    virtual void irq(uint64_t cycle, int level) = 0;
    enum { STEP = 4, EXTINT, SERIAL };
    virtual void event(uint64_t cycle, int kind, uint32_t value) = 0;
};
extern cpu_hooks_t *cpu_hooks;

class mt32_t
{
    friend class mcs96_device;
    friend class i8x9x_device;
    friend class p8098_device;

    uint8_t cpu_read(uint16_t address);
    void cpu_write(uint16_t address, uint8_t data);
    uint32_t get_knob() { return knob > 1020 ? 1020 : knob; }

public:
    i8x9x_device *mcu = nullptr;
    uint8_t mem[0x10000];
    uint32_t knob = 0;
};
