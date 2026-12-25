// g3d_device in place of the core (see g3d_tb.cpp): what the scene has in
// memory goes through BAR1, the commands through BAR0, both from a bus master
// that behaves like the board's, and memory is compared through BAR1 in
// places. Beside it, a stand-in for the ViRGE reads and writes its memory.
#include "Vg3d_device.h"
struct Device {
    static constexpr u32 BAR0 = 0xfeb00000, BAR1 = 0xfc000000, END = 0xf7c0000, VIDEO = 0xffe0000, VIDEO_SIZE = 0x20000;
    VerilatedContext ctx;
    std::unique_ptr<Vg3d_device> top;
    std::unique_ptr<VerilatedVcdC> vcd;
    u8 *mem;
    std::vector<u8> want, video;           // memory as uploaded; the stand-in's own copy
    struct Reply { u64 due; u32 data[4]; };
    std::deque<Reply> replies;
    struct Expected { bool read; u32 data[4]; };
    std::deque<Expected> expected;
    u64 clocks = 0, reads = 0, writes = 0;
    int errors = 0;
    std::mt19937 rng{1};
    int latency = env("LATENCY", 20), stall = env("STALL", 0), gaps = env("GAPS", 0), traffic = env("VIDEO", 10);
    explicit Device(u8 *m) : mem(m) {
        want.assign(m + LOW, m + HIGH);
        video.assign(VIDEO_SIZE, 0);
        ctx.traceEverOn(true);
        top.reset(new Vg3d_device(&ctx));
#if VM_TRACE
        if (getenv("TRACE")) { vcd.reset(new VerilatedVcdC); top->trace(vcd.get(), 99); vcd->open(getenv("TRACE")); }
#endif
        top->reset = 1; top->enable = 1; top->bar0 = BAR0 >> 16; top->bar1 = BAR1 >> 25;
        for (int i = 0; i < 100; i++) tick();
        top->reset = 0;
        for (int i = rng() % 300; i > 0; i--) tick();
    }
    ~Device() { if (vcd) vcd->close(); top->final(); }
    void check(bool ok, const char *what, u32 a, u32 b) {
        if (!ok && errors++ < 5) printf("  clock %lu: %s: %08x, should be %08x\n", clocks, what, a, b);
    }
    void tick() {
        top->ddr_stall = stall && (int)(rng() % 100) < stall;
        top->ddr_ack = 0;
        if (!replies.empty() && replies.front().due <= clocks) {
            top->ddr_ack = 1;
            memcpy(&top->ddr_rdata[0], replies.front().data, 16);
            replies.pop_front();
        }
        if (!top->video_stb && !top->reset && (int)(rng() % 100) < traffic) {
            top->video_stb = top->video_cyc = 1;
            top->video_we = rng() & 1;
            top->video_addr = (VIDEO + rng() % VIDEO_SIZE) >> 4;
            top->video_sel = rng();
            for (int i = 0; i < 4; i++) top->video_wdata[i] = rng();
        }
        top->clk = 0; top->eval();
        if (vcd) vcd->dump(2 * clocks);
        if (top->video_ack) {
            check(!expected.empty(), "a reply too many for the ViRGE", 0, 0);
            if (!expected.empty()) {
                Expected &e = expected.front();
                if (e.read) for (int i = 0; i < 4; i++) check(top->ddr_rdata[i] == e.data[i], "the ViRGE read", top->ddr_rdata[i], e.data[i]);
                expected.pop_front();
            }
        }
        bool video_done = top->video_stb && !top->video_stall;
        if (video_done) {
            u8 *v = &video[(top->video_addr << 4) - VIDEO];
            Expected e = {!top->video_we, {}};
            if (top->video_we) { for (int i = 0; i < 16; i++) if (top->video_sel >> i & 1) v[i] = ((u8 *)&top->video_wdata[0])[i]; }
            else memcpy(e.data, v, 16);
            expected.push_back(e);
        }
        if (top->ddr_stb && !top->ddr_stall && !top->reset) {
            u32 a = top->ddr_addr << 4;
            Reply r = {clocks + latency, {(u32)rng(), 1, 2, 3}};
            check(top->ddr_cyc, "a request without CYC", 0, 0);
            if (top->ddr_we) {
                writes++;
                for (int i = 0; i < 16; i++) if (top->ddr_sel >> i & 1) mem[a + i] = ((u8 *)&top->ddr_wdata[0])[i];
            } else {
                reads++;
                memcpy(r.data, mem + a, 16);
            }
            replies.push_back(r);
        }
        accepted = top->cyc && top->stb && !top->stall && top->claimed;
        acked = top->ack;
        data = top->rdata;
        top->clk = 1; top->eval();
        if (vcd) vcd->dump(2 * clocks + 1);
        if (video_done) top->video_stb = 0;
        clocks++;
    }
    bool accepted = false, acked = false;
    u32 data = 0;
    // One access, as cpu486_wishbone makes them: the next one after the answer
    u32 access(u32 address, bool we, u32 value, int sel = 15) {
        while (gaps && (int)(rng() % 100) < gaps) tick();
        top->cyc = top->stb = 1; top->we = we; top->addr = address >> 2; top->sel = sel; top->wdata = value;
        for (int i = 0;; i++) { tick(); if (accepted) break; if (i > 3000000) { printf("  the bus is stuck\n"); errors++; return 0; } }
        top->stb = 0;
        for (int i = 0;; i++) { tick(); if (acked) break; if (i > 100000) { printf("  no answer\n"); errors++; return 0; } }
        top->cyc = 0;
        return data;
    }
    bool run(const std::vector<u32> &cmd, u32 fence) {
        if (env("RESET", 0)) {
            // Stop it amidst the scene, which finds other things in memory
            for (u32 a = LOW; a < END; a += 4) if (*(u32 *)&want[a - LOW]) *(u32 *)(mem + a) = rng() & 0xbfffffff;
            for (size_t i = 0, n = cmd.size() / 4 + rng() % (cmd.size() / 2); i < n; i++) {
                access(BAR0 + 0x8000, true, cmd[i]);
                if ((access(BAR0 + 4, false, 0) & 0xfff) == 0) break;       // (what is in memory may have stopped it)
            }
            access(BAR0 + 4, true, 1);
            for (int i = rng() % 600; i > 0; i--) tick();
            memset(mem + LOW, 0, VIDEO - LOW);
        }
        // Memory starts out as rubbish that the upload has to replace
        for (u32 a = LOW; a < END; a += 4)
            if (*(u32 *)&want[a - LOW]) *(u32 *)(mem + a) = rng();
        check(access(BAR0, false, 0) == 0x47334431, "ID", data, 0x47334431);
        for (u32 a = LOW; a < END; a += 4) {
            u32 v = *(u32 *)&want[a - LOW], at = BAR1 + (a & 0x1ffffff);
            if (v == 0) continue;
            if (rng() % 16) access(at, true, v);
            else { access(at, true, v, 3); access(at, true, v, 12); }     // in halves
            if (rng() % 1000 == 0) check(access(at, false, 0) == v, "read back", data, v);
        }
        u32 below = *(u32 *)(mem + 0xe300000);
        access(BAR1 + 0x300000, true, ~below);           // not the core's
        if (env("RESET", 0)) {                          // these the reset leaves
            for (u32 at = 0; at < 256; at++) { access(BAR0 + 0x8000, true, 0x90010000 | at); for (int i = 0; i < 4; i++) access(BAR0 + 0x8000, true, 0); }
            access(BAR0 + 0x8000, true, 0xb1000000);
            for (int i = 0; i < 256; i++) access(BAR0 + 0x8000, true, 0);
        }
        for (size_t i = 0; i < cmd.size(); i++) access(BAR0 + 0x8000 + (rng() & 0x7ffc), true, cmd[i]);
        u64 start = clocks;
        while (access(BAR0 + 8, false, 0) != fence || !(access(BAR0 + 4, false, 0) >> 16 & 1)) {
            for (int i = 0; i < 100; i++) tick();
            if (clocks - start > 20000000 || errors) { printf("  stuck, units %04x\n", access(BAR0 + 0x14, false, 0)); return false; }
        }
        check((access(BAR0 + 4, false, 0) & 0xfff) == 2044, "free dwords", data & 0xfff, 2044);
        check(*(u32 *)(mem + 0xe300000) == below, "written outside the core's memory", *(u32 *)(mem + 0xe300000), below);
        for (int i = 0; i < 200; i++) {
            u32 a = LOW + (rng() % (END - LOW) & ~3u);
            check(access(BAR1 + (a & 0x1ffffff), false, 0) == *(u32 *)(mem + a), "BAR1", data, *(u32 *)(mem + a));
        }
        traffic = 0;
        for (int i = 0; i < 2000; i++) tick();
        check(expected.empty(), "replies missing for the ViRGE", expected.size(), 0);
        for (u32 i = 0; i < VIDEO_SIZE; i += 4)
            check(*(u32 *)(mem + VIDEO + i) == *(u32 *)&video[i], "the ViRGE's memory", *(u32 *)(mem + VIDEO + i), *(u32 *)&video[i]);
        memset(mem + VIDEO, 0, VIDEO_SIZE);
        return errors == 0;
    }
};
