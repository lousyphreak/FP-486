// Compares the GP4 voice filter with the non-Mk I filter of the pinned
// Nuked-SC55 fork (src/backend/pcm.cpp), including state that overflows 20
// bits. The GP computes whole frames whose voices start from random filter
// state, one case for each voice.
#include "Vsc55_gp_tb.h"
#include "Vsc55_gp_tb___024root.h"
#include <cstdint>
#include <cstdio>
#include <random>
#include <stdexcept>
#include <string>

struct Result { int32_t band, low; };

// Reference arithmetic, copied from pcm.cpp. Build with -fwrapv.
static Result reference(int32_t reg1, int32_t reg3, uint16_t filter, int reg2_6, int32_t test)
{
    int mult1 = reg1 * (int8_t)(filter >> 8);
    int mult2 = reg1 * (int8_t)((filter >> 1) & 127);
    int mult3 = reg1 * (int8_t)reg2_6;
    int v2 = reg3 + (mult1 >> 6) + ((mult1 >> 5) & 1);
    int v1 = v2 + (mult2 >> 13) + ((mult2 >> 12) & 1);
    int subvar = v1 + (mult3 >> 6) + ((mult3 >> 5) & 1);
    int tests = (int32_t)((uint32_t)test << 12) >> 12;
    int v3 = tests - subvar;
    int mult4 = v3 * (int8_t)(filter >> 8);
    int mult5 = v3 * (int8_t)((filter >> 1) & 127);
    int v4 = reg1 + (mult4 >> 6) + ((mult4 >> 5) & 1);
    int v5 = v4 + (mult5 >> 13) + ((mult5 >> 12) & 1);
    return {v5, v1};
}

struct Bench {
    Vsc55_gp_tb dut;
    void clock()
    {
        dut.clk = 0;
        dut.eval();
        dut.clk = 1;
        dut.eval();
    }
    void ready()
    {
        for (int n = 0; dut.clk = 0, dut.eval(), !dut.reg_ready; ++n) {
            if (n == 20000) throw std::runtime_error("GP did not return to idle");
            clock();
        }
    }
    void transfer(bool write, int address, int data)
    {
        dut.reg_valid = 1;
        dut.reg_write = write;
        dut.reg_address = address;
        dut.reg_wdata = data;
        ready();
        clock();
        dut.reg_valid = 0;
    }
    // Both ticks of a frame, back to back with the voice processing.
    void frame()
    {
        for (int half = 0; half < 2; ++half) {
            dut.sample_tick = 1;
            clock();
            dut.sample_tick = 0;
            clock();
            ready();
        }
    }
};

int main(int argc, char **argv)
{
    constexpr int VOICES = 28;
    const int frames = argc > 1 ? std::stoi(argv[1]) : 40000;
    Bench bench;
    Vsc55_gp_tb &dut = bench.dut;
    auto &bank_a = dut.rootp->sc55_gp_tb__DOT__gp__DOT__bank_a__DOT__memory;
    auto &bank_b = dut.rootp->sc55_gp_tb__DOT__gp__DOT__bank_b__DOT__memory;
    dut.gp4 = 1;
    dut.pcm_ready = 1;
    // Silent wave data: the filter input is the voice's sample history.
    dut.wave_ready = 1;
    dut.wave_data = 0;
    dut.reset = 1;
    bench.clock();
    dut.reset = 0;
    bench.transfer(true, 0x3d, VOICES - 1);
    for (int i = 0; i < 4; ++i) bench.transfer(true, i, 0xff);
    bench.transfer(false, 0, 0);

    std::mt19937_64 rng(0x5c55);
    const int32_t edges[] = {0, 1, -1, 0x7ffff, -0x80000, 0x80000, 0xfffff, 0x7fffffff, INT32_MIN, 0x12345678};
    uint64_t errors = 0, cases = 0;
    struct Case { int32_t band, low, test; uint16_t filter; int resonance; } voice[VOICES];
    for (int f = 0; f < frames; ++f) {
        for (int slot = 0; slot < VOICES; ++slot) {
            const uint64_t r = rng();
            int32_t band, low;
            switch ((f + slot) % 4) {
            case 0: band = (int32_t)(rng() << 44 >> 44); low = (int32_t)(rng() << 44 >> 44); break; // 20-bit range
            case 1: band = (int32_t)(rng() << 40 >> 40); low = (int32_t)(rng() << 40 >> 40); break; // past 20 bits
            case 2: band = (int32_t)rng(); low = (int32_t)rng(); break;                              // full width
            default: band = edges[r % 10]; low = edges[(r >> 4) % 10]; break;
            }
            voice[slot] = {band, low, (int32_t)(r >> 32) & 0xfffff, (uint16_t)(r >> 8), (int)(r >> 24) & 127};
            const auto &c = voice[slot];
            bank_a[slot * 8 + 1] = c.band;
            bank_a[slot * 8 + 3] = c.low;
            bank_a[slot * 8 + 5] = c.test;
            bank_b[slot * 16 + 6] = c.resonance << 8 | (r >> 59 & 2);   // resonance, output selection
            bank_b[slot * 16 + 7] = 0x20;                               // the key was on in the last frame
            bank_b[slot * 16 + 8] = 0;
            bank_b[slot * 16 + 11] = c.filter;                          // the filter envelope's level
        }
        bench.frame();
        for (int slot = 0; slot < VOICES; ++slot) {
            const auto &c = voice[slot];
            const Result expected = reference(c.band, c.low, c.filter, c.resonance, c.test);
            const int32_t band = bank_a[slot * 8 + 1], low = bank_a[slot * 8 + 3];
            ++cases;
            if ((band != expected.band || low != expected.low) && errors++ < 8)
                std::printf("band %08x low %08x filter %04x res %02x test %05x: ref %08x %08x RTL %08x %08x\n",
                            c.band, c.low, c.filter, c.resonance, c.test, expected.band, expected.low, band, low);
        }
    }
    std::printf("%llu GP4 filter cases, %llu differences\n", (unsigned long long)cases, (unsigned long long)errors);
    dut.final();
    return errors != 0;
}
