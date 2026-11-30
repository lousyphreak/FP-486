// Checks mt32_mix against the reference's output mix (the end of
// la32_t::clock) for random and extreme inputs at every PWM value, on both
// board generations.
#include "Vmt32_mix.h"
#include "verilated.h"
#include <cinttypes>
#include <cstdio>
#include <random>

static int16_t output_expand(int16_t sample)
{
    return int16_t((sample & 0x8000) | ((sample << 1) & 0x7ffe) | ((sample >> 14) & 1));
}

static int16_t output_expand_gen1(int16_t sample)
{
    return int16_t((sample & 0x8000) | ((sample << 1) & 0x7ffe));
}

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    auto *t = new Vmt32_mix;
    auto tick = [&] {
        t->clk = 1;
        t->eval();
        t->clk = 0;
        t->eval();
    };
    t->reset = 1;
    t->start = 0;
    tick();
    t->reset = 0;
    std::mt19937 rng(1);
    const int16_t edges[] = {-32768, -32767, -16385, -16384, -1, 0, 1, 16383, 16384, 32766, 32767};
    auto pick = [&] { return rng() % 4 == 0 ? edges[rng() % 11] : int16_t(rng()); };
    uint64_t checked = 0;
    for (int n = 0; n < 400000; ++n) {
        const bool gen1 = n >= 200000;
        int16_t accum[4], reverb[2];
        for (auto &v : accum) v = pick();
        for (auto &v : reverb) v = pick();
        uint8_t pwm = n % 200000 < 256 * 64 ? uint8_t(n % 256) : uint8_t(rng());
        int32_t s_l, s_r;
        if (gen1) {
            s_l = output_expand_gen1(accum[0]) + output_expand_gen1(accum[1]) + output_expand_gen1(reverb[1]) * 17 / 25;
            s_r = output_expand_gen1(accum[2]) + output_expand_gen1(accum[3]) + output_expand_gen1(reverb[0]) * 17 / 25;
        } else {
            s_l = output_expand(accum[0]) + output_expand(accum[1]) + reverb[1] * 17 / 25;
            s_r = output_expand(accum[2]) + output_expand(accum[3]) + reverb[0] * 17 / 25;
        }
        int32_t vol = gen1 ? 255 : 255 - pwm;
        s_l = s_l * vol / 255;
        s_r = s_r * vol / 255;
        s_l = s_l < -32768 ? -32768 : s_l > 32767 ? 32767 : s_l;
        s_r = s_r < -32768 ? -32768 : s_r > 32767 ? 32767 : s_r;
        for (int k = 0; k < 4; ++k) t->dry[k] = uint16_t(accum[k]);
        t->reverb0 = uint16_t(reverb[0]);
        t->reverb1 = uint16_t(reverb[1]);
        t->pwm = pwm;
        t->gen1 = gen1;
        t->start = 1;
        tick();
        t->start = 0;
        int cycles = 0;
        while (!t->valid) {
            tick();
            if (++cycles > 1000) {
                std::printf("FAIL no output\n");
                return 1;
            }
        }
        if (int16_t(t->left) != s_l || int16_t(t->right) != s_r) {
            std::printf("FAIL gen%d dry %d %d %d %d reverb %d %d pwm %d: %d %d, expected %d %d\n", gen1 ? 1 : 2,
                        accum[0], accum[1], accum[2], accum[3], reverb[0], reverb[1], pwm, int16_t(t->left),
                        int16_t(t->right), s_l, s_r);
            return 1;
        }
        ++checked;
    }
    std::printf("PASS %" PRIu64 " mixes, every PWM value, both generations\n", checked);
    delete t;
    return 0;
}
