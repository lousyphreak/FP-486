// g3d_counters against plain counting: exact when the events have stopped,
// and within the time that a snapshot takes while they go on.
#include <cstdio>
#include <cstdlib>
#include <random>
#include "Vg3d_counters.h"

int main() {
    constexpr int N = 109;
    Vg3d_counters top;
    std::mt19937 random(1);
    uint64_t counted[N] = {};
    int errors = 0;
    bool quiet = false;
    auto clock = [&](bool ask = false) {
        for (int w = 0; w < (N + 31) / 32; w++) top.events[w] = 0;
        for (int i = 0; i < N && !quiet && !top.reset; i++)
            if (random() % 16 < unsigned(i % 17)) {        // from never to always
                top.events[i / 32] |= 1u << i % 32;
                counted[i]++;
            }
        top.ask = ask;
        top.clk = 0; top.eval();
        top.clk = 1; top.eval();
    };
    auto snapshot = [&] {
        clock(true);
        int clocks = 0;
        do clock(); while (top.busy && ++clocks < 10000);
        if (clocks > 4 * N + 20) { printf("a snapshot takes %d clocks\n", clocks); errors++; }
    };
    auto read = [&](int reader, int i) {
        top.index = reader ? (top.index & 0x7f) | i << 7 : (top.index & 0x3f80) | i;
        for (int c = 0; c < 8; c++) clock();
        return uint64_t(top.value[reader * 48 / 32] >> reader * 16 | (reader ? 0 : uint64_t(top.value[1] & 0xffff) << 32)) |
               (reader ? uint64_t(top.value[2]) << 16 : 0);
    };
    top.reset = 1;
    for (int i = 0; i < 4; i++) clock();
    top.reset = 0;
    for (int round = 0; round < 20; round++) {
        int run = random() % 30000;
        for (int c = 0; c < run; c++) clock();
        quiet = round % 2;
        if (quiet) for (int c = 0; c < 3 * N; c++) clock();
        uint64_t before[N];
        std::copy(counted, counted + N, before);
        snapshot();
        for (int i = 0; i < N; i++)
            for (int reader = 0; reader < 2; reader++) {
                uint64_t got = read(reader, i), after = before[i] + (quiet ? 0 : 4 * N);
                if (got + (quiet ? 0 : 2 * N) < before[i] || got > after) {
                    if (errors++ < 10) printf("round %d event %d reader %d: %lu, not %lu\n", round, i, reader, got, before[i]);
                }
            }
        quiet = false;
    }
    printf("counters: %d errors\n", errors);
    return errors != 0;
}
