// virge_queue against a plain queue: random pushes and pops at changing
// rates, checked every clock, with resets at any moment.
#include <verilated.h>
#include "Vvirge_queue.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <random>

int main() {
    Vvirge_queue q;
    std::mt19937 rng(1);
    std::deque<uint32_t> model;
    uint64_t moved = 0, filled = 0, drained = 0;
    int late = 0;                                     // clocks `empty` has hidden waiting entries
    int push_rate = 50, pop_rate = 50;                // per cent
    q.reset = 1;
    for (uint64_t t = 0; t < 4'000'000; t++) {
        // The rates hold for a while: fill, drain, or hover near a level.
        if (rng() % (4 * DEPTH) == 0) {
            static const int rates[] = {0, 5, 25, 50, 50, 75, 100, 100};
            push_rate = rates[rng() % 8];
            pop_rate = rng() % 3 ? rates[rng() % 8] : push_rate;
        }
        if (t > 4) q.reset = rng() % (16 * DEPTH) == 0;
        q.push = (int) (rng() % 100) < push_rate;
        q.pop = (int) (rng() % 100) < pop_rate;
        q.push_data = rng();
        q.clk = 0;
        q.eval();
        if (t) {
            // Entries take up to three clocks through the block RAM.
            late = q.empty && !model.empty() ? late + 1 : 0;
            bool ok = q.count == model.size() && q.full == (model.size() == DEPTH) && late <= (DEPTH > 16 ? 3 : 0) &&
                      (q.empty || (!model.empty() && q.pop_data == model.front()));
            if (!ok) {
                std::printf("FAIL virge_queue %d, clock %llu: count %u (%zu), full %d, empty %d, head %08x (%08x)\n",
                            DEPTH, (unsigned long long) t, (unsigned) q.count, model.size(), q.full, q.empty,
                            q.pop_data, model.empty() ? 0 : model.front());
                return 1;
            }
        }
        bool push = q.push && !q.full, pop = q.pop && !q.empty;
        filled += q.push && q.full;
        drained += q.pop && model.empty();
        uint32_t data = q.push_data;
        q.clk = 1;
        q.eval();
        if (q.reset) model.clear();
        else {
            if (pop) { model.pop_front(); moved++; }
            if (push) model.push_back(data);
        }
    }
    if (!moved || !filled || !drained) { std::printf("FAIL virge_queue %d: levels not reached\n", DEPTH); return 1; }
    std::printf("PASS virge_queue %d: %llu entries, %llu pushes when full, %llu pops when empty\n", DEPTH,
                (unsigned long long) moved, (unsigned long long) filled, (unsigned long long) drained);
    return 0;
}
