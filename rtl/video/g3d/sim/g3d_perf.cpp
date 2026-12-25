// Measures the core with the board's DDR3 controller (g3d_perf.sv).
// Arguments: g3d_sfu.mem, then benchmarks (none: all). VERBOSE=1 shows where
// the units wait. Every benchmark is also drawn by the model and compared.
#include "Vg3d_perf.h"
#include "verilated.h"
#include "g3d_model.h"
#include "g3d_bench.h"
#include <sys/mman.h>
#include <cstdio>
#include <deque>
#include <map>
#include <memory>
using namespace g3d;
static const u32 LOW = 0xe400000, HIGH = 0x10000000;
static u8 *memory() { return (u8 *)mmap(nullptr, 1 << 28, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0); }

struct Core {
    VerilatedContext ctx;
    std::unique_ptr<Vg3d_perf> top;
    u8 *mem;
    struct Reply { u32 data[4]; };
    std::deque<Reply> replies;
    u64 clocks = 0, reads = 0, writes = 0;
    bool accepted = false;
    explicit Core(u8 *m) : top(nullptr), mem(m) {
        const char *args[1] = {"perf"};
        ctx.commandArgs(1, args);
        top.reset(new Vg3d_perf(&ctx));
        top->reset = 1;
        for (int i = 0; i < 300; i++) tick();
        top->reset = 0;
        while (!top->ready) tick();
        for (int i = 0; i < 300; i++) tick();
        reads = writes = 0;
    }
    void tick() {
        top->clk = 0; top->eval();
        if (top->ack) {
            memcpy(&top->mem_rdata[0], replies.front().data, 16);
            replies.pop_front();
            top->eval();
        }
        if (top->taken) {
            u32 a = top->mem_addr << 4;
            Reply r = {};
            if (top->mem_we) {
                writes++;
                for (int i = 0; i < 16; i++) if (top->mem_sel >> i & 1) mem[a + i] = ((u8 *)&top->mem_wdata[0])[i];
            } else { reads++; memcpy(r.data, mem + a, 16); }
            replies.push_back(r);
        }
        accepted = top->cmd_valid && top->cmd_ready;
        top->clk = 1; top->eval();
        clocks++;
    }
    bool run(const std::vector<u32> &cmd, u32 fence) {
        size_t i = 0;
        u64 last = clocks;
        while (true) {
            top->cmd_valid = i < cmd.size();
            if (i < cmd.size()) top->cmd_data = cmd[i];
            tick();
            if (accepted) { i++; last = clocks; top->cmd_valid = 0; }
            if (top->taken) last = clocks;
            if (i == cmd.size() && top->fence == fence) return true;
            if (clocks - last > 200000) { printf("stuck\n"); return false; }
        }
    }
};

int main(int argc, char **argv) {
    load_tables(argv[1]);
    bool all = true;
    for (auto &x : benchmarks()) {
        bool wanted = argc == 2;
        for (int i = 2; i < argc; i++) wanted |= !strcmp(argv[i], x.name);
        if (!wanted) continue;
        u8 *a = memory(), *c = memory();
        Scene s(a);
        s.bpp = x.bpp;
        if (x.bpp == 32) { s.w = 640; s.h = 400; s.color = 0xf800000; }
        x.setup(s);
        g3d_fence(s.o(), 1); s.out.flush(&s.out);
        std::vector<u32> first; first.swap(s.cmd);
        x.draw(s);
        g3d_fence(s.o(), 2); s.out.flush(&s.out);
        std::vector<u32> second; second.swap(s.cmd);
        memcpy(c + LOW, a + LOW, HIGH - LOW);
        Model model(c);
        model.run(first.data(), first.size());
        auto before = model.stats;
        model.run(second.data(), second.size());
        auto &st = model.stats;
        Core core(a);
        bool ok = core.run(first, 1);
        core.top->count = 1;
        u64 t = core.clocks; core.reads = core.writes = 0;
        ok = ok && core.run(second, 2);
        t = core.clocks - t;
        core.top->report = getenv("VERBOSE") != nullptr;
        double us = t / 100.0;
        u64 px = st.pixels - before.pixels, tr = st.triangles - before.triangles, vx = st.vertices - before.vertices;
        int bad = 0;
        for (u32 i = 0; i < (u32)(s.h * s.pitch()); i++) bad += a[s.color + i] != c[s.color + i];
        u64 area = (u64)s.w * s.h;
        printf("%-12s %8lu clocks  %6.1f Mpix/s  %6.2f Mtri/s  %6.2f Mvert/s  %5.1f screens/ms  mem %3.0f%% (%.1f B/pixel)%s\n", x.name, t, px / us, tr / us, vx / us,
               px / us * 1000 / area, (core.reads + core.writes) * 100.0 / t, px ? (core.reads + core.writes) * 16.0 / px : 0, ok && !bad ? "" : "  WRONG");
        fflush(stdout);
        core.tick();
        fflush(stdout);
        all &= ok && !bad;
        munmap(a, 1 << 28); munmap(c, 1 << 28);
    }
    return !all;
}
