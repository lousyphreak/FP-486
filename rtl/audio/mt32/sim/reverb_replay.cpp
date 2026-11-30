// Replays the reverb chip alone: the LA32 samples it received and the CPU
// control writes from a reference trace, checking both outputs per sample.
// The time between steps and around writes is random, so the chip sometimes
// finishes its look-ahead before a step and sometimes not.
//
//   Vmt32_reverb TRACE [REVERB.rom]
//
// With REVERB.rom the ROM loads through the load port; without it the
// model must have been built with ROM_INIT naming the ROM as hex words.
#include "Vmt32_reverb.h"
#include "la32_trace_reader.h"
#include "verilated.h"
#include <cinttypes>
#include <cstdio>
#include <random>

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    if (argc < 2) {
        std::fprintf(stderr, "usage: %s TRACE [REVERB.rom]\n", argv[0]);
        return 2;
    }
    la32_trace::Reader reader(argv[1]);
    auto *t = new Vmt32_reverb;
    uint64_t cycles = 0;
    auto tick = [&] {
        t->clk = 1;
        t->eval();
        t->clk = 0;
        t->eval();
        ++cycles;
    };
    t->clk = 0;
    t->reset = 1;
    t->start = 0;
    t->ctrl_write = 0;
    t->rom_load = 0;
    t->eval();
    tick();
    if (argc > 2) {
        auto rom = la32_trace::load_file(argv[2]);
        for (size_t a = 0; a < rom.size(); ++a) {
            t->rom_load = 1;
            t->rom_load_address = uint16_t(a);
            t->rom_load_data = rom[a];
            tick();
        }
        t->rom_load = 0;
    }
    t->reset = 0;
    t->eval();
    while (t->busy) tick();

    std::mt19937 rng(1);
    auto gap = [&] {
        for (int n = rng() % 3 ? 0 : int(rng() % 12); n > 0; --n) tick();
    };
    la32_trace::Sample s;
    uint64_t samples = 0, writes = 0;
    while (reader.next(s)) {
        size_t next = 0;
        t->input4 = uint16_t(s.rv_input[0] * 2);
        t->input20 = uint16_t(s.rv_input[1] * 2);
        for (unsigned i = 0; i < 32; ++i) {
            gap();
            t->start = 1;
            tick();
            t->start = 0;
            while (t->busy) tick();
            for (; next < s.accesses.size() && s.accesses[next].partial == i; ++next) {
                const auto &a = s.accesses[next];
                unsigned page = a.address >> 7;
                if (!a.write || (page != 4 && page != 8 && page != 16)) continue;
                gap();
                t->ctrl_write = 1;
                t->ctrl_select = page == 4 ? 0 : page == 8 ? 1 : 2;
                t->ctrl_data = a.data;
                tick();
                t->ctrl_write = 0;
                ++writes;
            }
        }
        if (int16_t(t->out0) != s.rv_output[0] || int16_t(t->out1) != s.rv_output[1]) {
            std::printf("FAIL sample %" PRIu64 ": reverb output %d %d, expected %d %d\n", samples,
                        int16_t(t->out0), int16_t(t->out1), s.rv_output[0], s.rv_output[1]);
            return 1;
        }
        ++samples;
    }
    std::printf("PASS %" PRIu64 " samples, %" PRIu64 " control writes, %.1f clocks per sample\n", samples, writes,
                double(cycles) / double(samples));
    delete t;
    return 0;
}
