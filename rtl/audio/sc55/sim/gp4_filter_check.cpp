// Compares the RTL GP4 voice filter with the non-Mk I filter of the pinned
// Nuked-SC55 fork (src/backend/pcm.cpp), including inputs that overflow 20 bits.
#include "Vsc55_gp4_filter_tb.h"
#include <cstdint>
#include <cstdio>
#include <random>

struct Result { int32_t band, low, out; };

// Reference arithmetic, copied from pcm.cpp. Build with -fwrapv.
static Result reference(int32_t reg1, int32_t reg3, uint16_t filter, int reg2_6, int32_t test, bool highpass)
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
    return {v5, v1, (highpass ? v3 : v1) & 0xfffff};
}

int main()
{
    Vsc55_gp4_filter_tb dut;
    std::mt19937_64 rng(0x5c55);
    const int32_t edges[] = {0, 1, -1, 0x7ffff, -0x80000, 0x80000, 0xfffff, 0x7fffffff, INT32_MIN, 0x12345678};
    uint64_t errors = 0, cases = 0;
    for (uint64_t i = 0; i < 4000000; ++i) {
        const uint64_t r = rng();
        int32_t band, low;
        switch (i % 4) {
        case 0: band = (int32_t)(rng() << 44 >> 44); low = (int32_t)(rng() << 44 >> 44); break; // 20-bit range
        case 1: band = (int32_t)(rng() << 40 >> 40); low = (int32_t)(rng() << 40 >> 40); break; // past 20 bits
        case 2: band = (int32_t)rng(); low = (int32_t)rng(); break;                              // full width
        default: band = edges[r % 10]; low = edges[(r >> 4) % 10]; break;
        }
        const uint16_t filter = (uint16_t)(r >> 8);
        const int reg2_6 = (int)(r >> 24) & 127;
        const int32_t test = (int32_t)(r >> 32) & 0xfffff;
        const bool highpass = (r >> 60) & 1;
        dut.band_in = (uint32_t)band;
        dut.low_in = (uint32_t)low;
        dut.sample = test;
        dut.coarse = filter >> 8;
        dut.fine = (filter >> 1) & 127;
        dut.resonance = reg2_6;
        dut.select_highpass = highpass;
        dut.eval();
        const Result expected = reference(band, low, filter, reg2_6, test, highpass);
        ++cases;
        if ((int32_t)dut.band != expected.band || (int32_t)dut.low != expected.low ||
            (int32_t)dut.out != expected.out) {
            if (errors++ < 8)
                std::printf("band %08x low %08x filter %04x res %02x test %05x hp %d: ref %08x %08x %05x RTL %08x %08x %05x\n",
                            band, low, filter, reg2_6, test, highpass, expected.band, expected.low, expected.out,
                            dut.band, dut.low, dut.out);
        }
    }
    std::printf("%llu GP4 filter cases, %llu differences\n", (unsigned long long)cases, (unsigned long long)errors);
    dut.final();
    return errors != 0;
}
