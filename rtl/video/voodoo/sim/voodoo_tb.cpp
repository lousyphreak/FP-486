// Plays traces (reference/trace.h) on the Voodoo and compares its buffers
// with those of 86Box's.
//   voodoo_tb [-speed] [-ppm] [-keep directory] [-v] [-slow] [-share] trace...
// Without DEVICE, voodoo.sv is alone and its commands draw with the model of
// the G3D core at once; with DEVICE, all of g3d_device is there, with a memory
// that takes its time. -slow makes everything around the card slower, -keep
// writes the buffers: they have to be the same in both.
// -pauses lets the card stand idle before some of the writes, as a CPU does.
// -share (DEVICE) uses the core's own interface in between.
#ifdef DEVICE
#include "Vg3d_device.h"
using Top = Vg3d_device;
#else
#include "Vvoodoo.h"
#include "g3d_model.h"
using Top = Vvoodoo;
#endif
#include "reference/trace.h"
#include "verilated.h"
#include <algorithm>
#include <cstring>
#include <deque>
#include <random>
#include <string>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static constexpr uint32_t COLOR = 0xe400000, BUFFER = 0x180000, DEPTH = 0xe880000;
static bool ppm, verbose, slow, share, pauses;
static std::string keep;
static uint8_t *mem;
static std::mt19937 rnd(1);
static bool chance(int percent) { return int(rnd() % 100) < percent; }

struct Card {
    Top *top = new Top;
    uint64_t clocks = 0, commands = 0, triangles = 0, triangle_dwords = 0, registers = 0, pixel_commands = 0, fences = 0;
    int frame = 0;
    static constexpr int FRAME = 40000, BLANK = 3000;

#ifndef DEVICE
    g3d::Model model{mem};
    std::vector<uint32_t> command;
    struct Texel { uint64_t when; uint32_t address, sel, data; };
    std::deque<Texel> texels;
    std::deque<std::pair<uint64_t, uint32_t>> marks;                        // fences
    std::deque<std::pair<uint64_t, uint32_t>> reads, fills;                 // lines
    std::deque<uint64_t> spills;
    uint64_t busy_until = 0;
    size_t length(uint32_t h) {
        switch (h >> 28) {
            case 1: case 11: return 1 + (h >> 16 & 0xfff);
            case 7: return 2;
            case 12: return 4 + 6 + (h >> 2 & 1) * 12 + (h >> 3 & 1) * 12 + (h & 1) * 9 + (h >> 1 & 1) * 9;
            case 13: return 2 + (h >> 1 & 1) * (1 + (h & 1)) + (h >> 2 & 1);
        }
        printf("unknown command %08x\n", h);
        exit(1);
    }
    void run() {
        const uint32_t h = command[0];
        commands++;
        switch (h >> 28) {
            case 1: registers++; break;
            case 7: marks.push_back({clocks + 100, command[1]}); fences++; break;
            case 12: triangles++; triangle_dwords += command.size(); break;
            case 13: pixel_commands++; break;
        }
        if (verbose) {
            printf("%8lu:", clocks);
            for (uint32_t d : command) printf(" %08x", d);
            printf("\n");
        }
        model.run(command.data(), command.size());
        busy_until = clocks + 50;
        command.clear();
    }
    static void line(uint32_t n, VlWide<4> &to) { memcpy(&to, mem + n * 16ull, 16); }
#else
    struct Request { uint64_t when; bool we; uint32_t line; uint16_t sel; uint32_t data[4]; };
    std::deque<Request> requests;
    uint64_t spilled = 0, shares = 0;
#endif

    void clock() {
        const bool blank = frame < BLANK;
        // What happens at this edge, by the values before it
#ifndef DEVICE
        top->vblank = blank;
        top->eval();
        if (top->cmd_valid && top->cmd_ready) {
            command.push_back(top->cmd_data);
            if (command.size() == length(command[0])) run();
        }
        if (top->wr_valid && top->wr_ready) texels.push_back({clocks + 60 + rnd() % 30, top->wr_addr * 4u, top->wr_sel, top->wr_data});
        if (top->rd_valid && top->rd_ready) reads.push_back({clocks + 25, top->rd_line});
        if (top->fill_valid && top->fill_ready) fills.push_back({clocks + 25, top->fill_line});
        if (top->spill_valid && top->spill_ready) { memcpy(mem + top->spill_line * 16ull, &top->spill_data, 16); spills.push_back(clocks + 20); }
        top->clk = 1;
        top->eval();
        clocks++;
        while (!texels.empty() && texels.front().when <= clocks) {
            for (int i = 0; i < 4; i++) if (texels.front().sel >> i & 1) mem[texels.front().address + i] = texels.front().data >> (8 * i);
            texels.pop_front();
        }
        top->cmd_ready = chance(slow ? 15 : 90);
        top->wr_ready = chance(slow ? 20 : 80);
        top->rd_ready = chance(50);
        top->fill_ready = chance(60);
        top->spill_ready = chance(60);
        top->wr_idle = texels.empty();
        top->core_idle = clocks >= busy_until && command.empty() && marks.empty();
        if (!marks.empty() && marks.front().first <= clocks) { top->fence = marks.front().second; marks.pop_front(); }
        top->rd_reply = !reads.empty() && reads.front().first <= clocks;
        if (top->rd_reply) { line(reads.front().second, top->rd_data); reads.pop_front(); }
        top->fill_reply = !fills.empty() && fills.front().first <= clocks;
        if (top->fill_reply) { line(fills.front().second, top->fill_data); fills.pop_front(); }
        top->spill_ack = !spills.empty() && spills.front() <= clocks;
        if (top->spill_ack) spills.pop_front();
#else
        top->voodoo_vblank = blank;
        top->eval();
        if (top->ddr_stb && !top->ddr_stall) {
            Request r = {clocks + (slow ? 60 : 24), bool(top->ddr_we), top->ddr_addr, top->ddr_sel, {}};
            memcpy(r.data, &top->ddr_wdata, 16);
            if (!requests.empty()) r.when = std::max(r.when, requests.back().when + 1);
            requests.push_back(r);
        }
        top->clk = 1;
        top->eval();
        clocks++;
        top->ddr_stall = chance(slow ? 50 : 10);
        top->ddr_ack = !requests.empty() && requests.front().when <= clocks;
        if (top->ddr_ack) {
            Request &r = requests.front();
            uint8_t *at = mem + r.line * 16ull;
            if (r.we && r.line >> 15 == 0xf400000 >> 19) spilled++;
            if (r.we) { for (int i = 0; i < 16; i++) if (r.sel >> i & 1) at[i] = ((uint8_t *)r.data)[i]; }
            else memcpy(&top->ddr_rdata, at, 16);
            requests.pop_front();
        }
#endif
        top->clk = 0;
        frame = frame + 1 == FRAME ? 0 : frame + 1;
    }
    void stuck(const char *what) {
        printf("stuck: %s\n", what);
        exit(1);
    }
#ifndef DEVICE
    uint32_t access(bool we, uint32_t address, uint32_t sel, uint32_t data) {
        top->host_valid = 1;
        top->host_we = we;
        top->host_addr = address >> 2;
        top->host_sel = sel;
        top->host_wdata = data;
        for (int n = 0;; n++) {
            top->eval();
            const bool taken = top->host_ready;
            clock();
            if (taken) break;
            if (n > 20000000) stuck("host access");
        }
        top->host_valid = 0;
        if (we) return 0;
        for (int n = 0; !top->host_rvalid; n++) { clock(); if (n > 2000000) stuck("read"); }
        return top->host_rdata;
    }
    void config(uint32_t v) { top->init_enable = v; }
    uint32_t base() { return top->display_base * 16u; }
    void start() {
        top->reset = 1;
        for (int i = 0; i < 20; i++) clock();
        top->reset = 0;
        clock();
        top->fresh = 1;
        clock();
        top->fresh = 0;
        top->granted = 1;
    }
#else
    static constexpr uint32_t BAR = 0xe5, BAR0 = 0xe4000000;
    uint32_t bus(bool we, uint32_t address, uint32_t sel, uint32_t data) {
        top->cyc = top->stb = 1;
        top->we = we;
        top->addr = address >> 2;
        top->sel = sel;
        top->wdata = data;
        for (int n = 0;; n++) {
            top->eval();
            const bool taken = !top->stall;
            clock();
            if (taken) break;
            if (n > 20000000) stuck("host access");
        }
        top->stb = 0;
        for (int n = 0; !top->ack; n++) { clock(); if (n > 2000000) stuck("acknowledge"); }
        top->cyc = 0;
        return top->rdata;
    }
    uint32_t access(bool we, uint32_t address, uint32_t sel, uint32_t data) {
        (we ? host_writes : host_reads)++;
        const uint32_t n = address & 0x3fc;
        if (we && !(address & 0xc00000)) {
            host_triangles += n == 0x080 || n == 0x100;
            host_swaps += n == 0x128;
        }
        host_texels += we && address >> 23 & 1;
        return bus(we, BAR << 24 | address, sel, data);
    }
    // The counters (g3d_counters, g3d_pkg) against what has been written
    uint64_t host_writes = 0, host_reads = 0, host_triangles = 0, host_swaps = 0, host_texels = 0;
    enum { CORE = 66, VOODOO = 87 };       // g3d_pkg::EVENTS, EV_VOODOO
    int counters(bool print) {
        std::vector<uint64_t> c;
        const uint64_t now = clocks;
#ifdef VOODOO_ONLY                         // as g3d_counters_jtag reads them
        const uint32_t n = CORE + 43;
        top->counters_ask = 1;
        clock();
        top->counters_ask = 0;
        do clock(); while (top->counters_busy);
        for (uint32_t i = 0; i < n; i++) {
            top->counters_index = i;
            for (int k = 0; k < 9; k++) clock();
            c.push_back(top->counters_value);
        }
#else
        bus(true, BAR0 + 0x1c, 15, 0);
        const uint32_t n = bus(false, BAR0 + 0x1c, 15, 0) >> 8 & 0xff;
        while (bus(false, BAR0 + 0x1c, 15, 0) & 1);
        for (uint32_t i = 0; i < n; i++) c.push_back(bus(false, BAR0 + 0x400 + 8 * i, 15, 0) | uint64_t(bus(false, BAR0 + 0x404 + 8 * i, 15, 0)) << 32);
#endif
        if (print) for (uint32_t i = 0; i < n; i++) printf("counter %u %lu\n", i, c[i]);
        int wrong = 0;
        auto same = [&](const char *what, uint32_t i, uint64_t want, uint64_t slack = 0) {
            if (i >= n || c[i] > want || c[i] + slack < want) { printf("  counted %lu %s, not %lu\n", i < n ? c[i] : 0, what, want); wrong++; }
        };
        auto pixels = [&](uint32_t i) { return c[i] + 2 * c[i + 1] + 4 * c[i + 2]; };
        same("clocks", CORE, now + 500, 600);
        same("writes", CORE + 7, host_writes);
        same("reads", CORE + 10, host_reads);
        same("triangles", VOODOO + 1, host_triangles);
        same("swaps", VOODOO + 3, host_swaps);
        same("texel writes", VOODOO + 5, host_texels);
        same("lines at the port", CORE + 12, c[CORE + 14] + c[CORE + 15] + c[CORE + 16] + c[CORE + 17] + c[CORE + 18], 0);
        if (pixels(48) > pixels(45)) { printf("  more pixels drawn than have passed\n"); wrong++; }
        for (uint32_t i : {34, 36, 37, 40}) if (c[i + (i == 36 || i == 37 ? 2 : 1)] > c[i]) { printf("  counter %u: more misses than lookups\n", i); wrong++; }
        return wrong;
    }
    void config(uint32_t v) { top->voodoo_init = v; }
    uint32_t base() { return top->voodoo_display_base * 16u; }
    void start() {
        top->enable = top->voodoo_enable = 1;
        top->bar0 = BAR0 >> 16;
        top->bar1 = 0xe8000000u >> 25;
        top->voodoo_bar = BAR;
        top->reset = 1;
        for (int i = 0; i < 20; i++) clock();
        top->reset = 0;
        for (int i = 0; i < 60; i++) clock();
    }
    // The core's own interface: rectangles and dwords in memory that the Voodoo
    // does not have. Often the next one comes before this has finished.
    static constexpr uint32_t OWN = 0xf500000;
    std::vector<uint32_t> own = std::vector<uint32_t>(64 * 64), dwords = std::vector<uint32_t>(256);
    uint32_t number = 0;
    void native() {
        shares++;
        auto put = [&](uint32_t d) { bus(true, BAR0 + 0x8000, 15, d); };
        for (int i = rnd() % 20; i >= 0; i--) {
            const uint32_t color = rnd(), x = rnd() % 16 * 4, y = rnd() % 64, w = 4 + rnd() % 8 * 4, h = 1 + rnd() % 30;
            const uint32_t x1 = std::min(64u, x + w), y1 = std::min(64u, y + h);
            for (uint32_t d : {0x10010000u, OWN, 0x10010001u, 0x10100u, 0x10010030u, color, 0x61000000u, x | y << 16, x1 | y1 << 16}) put(d);
            for (uint32_t b = y; b < y1; b++) for (uint32_t a = x; a < x1; a++) own[b * 64 + a] = color;
        }
        for (int i = rnd() % 6; i > 0; i--) {
            const uint32_t n = rnd() % 256;
            bus(true, 0xe8000000 + OWN + 0x10000 - 0xe000000 + 4 * n, 15, dwords[n] = rnd());
        }
        put(0x70000000); put(++number);
        if (rnd() % 2) return;
        for (int n = 0; bus(false, BAR0 + 8, 15, 0) != number; n++) if (n > 1000000) stuck("native fence");
        if (rnd() % 2) compare();
    }
    void compare() {
        const uint32_t n = rnd() % 256, got = bus(false, 0xe8000000 + OWN + 0x10000 - 0xe000000 + 4 * n, 15, 0);
        if (dwords[n] && got != dwords[n]) stuck("a dword of the native interface is wrong");
        for (int i = 0; i < 64 * 64; i++) {
            uint32_t v;
            memcpy(&v, mem + OWN + i / 64 * 256 + i % 64 * 4, 4);
            if (v != own[i]) {
                printf("%d, %d: %08x, not %08x, after %lu times\n", i % 64, i / 64, v, own[i], shares);
                for (int k = 0; k < 2000; k++) clock();
                memcpy(&v, mem + OWN + i / 64 * 256 + i % 64 * 4, 4);
                printf("later: %08x\n", v);
                stuck("a native rectangle is wrong");
            }
        }
    }
#endif
    void write(uint32_t address, uint32_t data) { access(true, address, 15, data); }
    uint32_t read(uint32_t address) { return access(false, address, 15, 0); }
    // Until nothing is under way and the caches are written back
    void finish() {
        for (int n = 0; read(0) & 0x70000380; n++) if (n > 1000000) stuck("busy");
        read(0x400000);
        for (int i = 0; i < 5; i++) clock();
    }
};

static uint16_t pixel(int buffer, uint32_t base, bool triple, int x, int y) {
    if (buffer == 2) {
        const uint32_t n = (y >> 1 & 1) << 4 | (x >> 1 & 3) << 2 | (y & 1) << 1 | (x & 1);
        uint32_t v;
        memcpy(&v, mem + DEPTH + ((y >> 2) * 128 + (x >> 3)) * 128 + n * 4, 4);
        return v >> 8;
    }
    uint32_t n = (base - COLOR) / BUFFER;
    if (buffer == 1) n = (n + 1) % (triple ? 3 : 2);
    uint16_t v;
    memcpy(&v, mem + COLOR + n * BUFFER + y * 2048 + x * 2, 2);
    return v;
}
static void picture(const std::string &name, int w, int h, const std::vector<uint16_t> &p, bool depth) {
    FILE *file = fopen(name.c_str(), "wb");
    fprintf(file, "P6 %d %d 255\n", w, h);
    for (uint16_t v : p) {
        uint8_t rgb[3] = {uint8_t((v >> 11) * 255 / 31), uint8_t((v >> 5 & 63) * 255 / 63), uint8_t((v & 31) * 255 / 31)};
        if (depth) { rgb[0] = v >> 8; rgb[1] = v; rgb[2] = 0; }
        fwrite(rgb, 1, 3, file);
    }
    fclose(file);
}

static int play(const std::string &name) {
    const Trace trace = load(name);
    mem = (uint8_t *)mmap(nullptr, 1 << 28, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    Card card;
    card.start();
    bool triple = false;
    int reads = 0, wrong = 0, bad = 0, checks = 0;
    std::string report;
    uint64_t begun = card.clocks;
    int until = 1;
    std::vector<uint32_t> values;
    bool uploading = false;
    for (const Record &r : trace) {
        if (pauses && r.op == WRITE32) {
            const bool texel = r.address >> 23 & 1;
            if ((rnd() >> 7) % (texel && !uploading ? 2 : 300) == 0) {      // as if the CPU were the slower one: until all is taken, and longer
                while ((card.read(0) & 0x0ffff03f) != 0x0ffff03f) {}
                for (int n = 100 + (rnd() >> 7) % 600; n > 0; n--) card.clock();
            }
            uploading = texel;
        }
#ifdef DEVICE
        if (share && --until == 0) { card.native(); until = rnd() % 4 ? 200 + rnd() % 3000 : 1 + rnd() % 20; }
#endif
        switch (r.op) {
            case WRITE32:
                if (r.address == 0x218) triple = r.data & 0x10;
                card.write(r.address, r.data);
                break;
            case WRITE16: card.access(true, r.address & ~3u, r.address & 2 ? 12 : 3, r.data << 16 | (r.data & 0xffff)); break;
            case WRITE8: card.access(true, r.address & ~3u, 1u << (r.address & 3), (r.data & 255) * 0x01010101u); break;
            case CONFIG: card.config(r.data); break;
            case RETRACE:
                while (card.frame < Card::BLANK) card.clock();
                while (card.frame != 2) card.clock();
                break;
            case READ32: case READ16: {
                uint32_t got = card.read(r.address & ~3u), want = r.data;
                const uint32_t reg = r.address & 0xffffff;
                reads++;
                if (reg == 0) {
                    for (int n = 0; (got ^ want) & 0x380; n++) { got = card.read(0); if (n > 300000) { wrong++; report += "  status stays " + std::to_string(got) + "\n"; break; } }
                    break;
                }
                if (reg == 0x204 || reg == 0x240) break;
                if (r.op == READ16) { got = r.address & 2 ? got >> 16 : got & 0xffff; want &= 0xffff; }
                values.push_back(got);
                if (got != want && wrong++ < 8) {
                    char s[100];
                    snprintf(s, sizeof s, "  read %06x at record %zu: %08x, not %08x\n", reg, &r - trace.data(), got, want);
                    report += s;
                }
                break;
            }
            case CHECK: {
                card.finish();
                checks++;
                const std::string ref = name + "." + std::to_string(r.data) + ".ref";
                FILE *file = fopen(ref.c_str(), "rb");
                if (!file && keep.empty()) { report += "  no " + ref + "\n"; bad++; break; }
                uint32_t size[2] = {640, 480};
                if (file && fread(size, 4, 2, file) != 2) exit(1);
                std::vector<uint16_t> want(size[0] * size[1]), got(size[0] * size[1]);
                if (file && fread(want.data(), 2, want.size(), file) != want.size()) exit(1);
                if (file) fclose(file);
                uint32_t same = 0, close = 0, far = 0, worst = 0;
                std::vector<uint16_t> where(want.size());
                for (uint32_t i = 0; i < want.size(); i++) {
                    got[i] = pixel(r.address, card.base(), triple, i % size[0], i / size[0]);
                    const uint16_t a = got[i], b = file ? want[i] : a;
                    uint32_t d;
                    if (r.address == 2) d = std::abs(a - b);
                    else d = std::max({std::abs((a >> 11) - (b >> 11)), std::abs((a >> 5 & 63) - (b >> 5 & 63)), std::abs((a & 31) - (b & 31))});
                    worst = std::max(worst, d);
                    if (!d) same++; else if (d <= (r.address == 2 ? 16u : 2u)) close++; else { far++; where[i] = 0xffff; }
                }
                const double share = 100.0 * far / want.size();
                if (share > 0.5) bad++;
                char s[200];
                snprintf(s, sizeof s, "  %u %s: %.2f%% equal, %.2f%% a step off, %.3f%% different, by up to %u%s\n", r.data,
                         r.address == 0 ? "front" : r.address == 1 ? "back" : "depth", 100.0 * same / want.size(), 100.0 * close / want.size(), share, worst,
                         share > 0.5 ? "  <--" : "");
                report += s;
                if (!keep.empty()) {
                    FILE *to = fopen((keep + "/" + name.substr(name.rfind('/') + 1) + "." + std::to_string(r.data)).c_str(), "wb");
                    fwrite(got.data(), 2, got.size(), to);
                    fclose(to);
                }
                if (ppm) {
                    const std::string to = name.substr(name.rfind('/') + 1) + "." + std::to_string(r.data);
                    picture(to + ".got.ppm", size[0], size[1], got, r.address == 2);
                    picture(to + ".want.ppm", size[0], size[1], want, r.address == 2);
                    picture(to + ".where.ppm", size[0], size[1], where, false);
                }
                break;
            }
        }
    }
    if (!keep.empty() && !values.empty()) {
        FILE *to = fopen((keep + "/" + name.substr(name.rfind('/') + 1) + ".reads").c_str(), "wb");
        fwrite(values.data(), 4, values.size(), to);
        fclose(to);
    }
    printf("%s: %s, %d checks (%d bad), %d reads (%d wrong), %zu records, %lu clocks\n", name.substr(name.rfind('/') + 1).c_str(), bad || wrong ? "DIFFERENT" : "ok",
           checks, bad, reads, wrong, trace.size(), card.clocks - begun);
    if (bad || wrong || verbose) printf("%s", report.c_str());
#ifdef DEVICE
    bad += card.counters(getenv("COUNTS"));
    if (getenv("COUNTS")) printf("  %lu lines of the queue went through memory, %lu times native\n", card.spilled, card.shares);
#else
    if (verbose || getenv("COUNTS")) printf("  %lu triangles of %.1f dwords, %lu pixel commands, %lu registers, %lu fences\n", card.triangles,
           card.triangles ? double(card.triangle_dwords) / card.triangles : 0, card.pixel_commands, card.registers, card.fences);
#endif
    return bad || wrong;
}
// Clocks for small triangles, texels and pixels when the host writes all it can
static void speed() {
    mem = (uint8_t *)mmap(nullptr, 1 << 28, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    Card card;
    card.start();
    auto f = [](float v) { uint32_t d; memcpy(&d, &v, 4); return d; };
    card.config(3);
    card.write(0x20c, 639 << 16 | 479); card.write(0x210, 0x1); card.write(0x214, 10 << 4);
    card.write(0x118, 640); card.write(0x11c, 480); card.write(0x110, 0x779 & ~0x100);
    for (uint32_t at = 0x300; at < 0x320; at += 4) card.write(at, 0);
    for (int textured = 0; textured < 2; textured++) {
        card.write(0x104, 1u << 26 | (textured ? 1u << 27 | 1 : 0));
        if (textured) { card.write(0x300, 0xa << 8 | 0x3f); card.write(0x304, 8 << 6); card.write(0x30c, 0); }
        // All parameters for each triangle, or only one
        for (int all = 1; all >= 0; all--) {
            card.finish();
            const uint64_t begun = card.clocks;
            const int n = 4000;
            uint32_t writes = 0;
            auto put = [&](uint32_t at, float v) { card.write(at, f(v)); writes++; };
            for (int i = 0; i < n; i++) {
                const float x = i % 600, y = i / 10;
                if (all || i == 0) {
                    const float at[6] = {x, y, x + 6, y + 1, x + 2, y + 7};
                    for (int k = 0; k < 6; k++) put(0x88 + 4 * k, at[k]);
                    for (int p = 0; p < (textured ? 8 : 5); p++) for (int d = 0; d < 3; d++) put(0xa0 + 4 * p + 32 * d, p < 5 ? 100 : 4.f / (1 + d * 100));
                } else put(0xa0, i & 255);
                put(0x100, 1);
            }
            while (card.read(0) & 0x380) ;
            printf("%s, %s: %.1f writes and %.1f clocks a triangle\n", textured ? "textured" : "colour and depth", all ? "all parameters" : "one parameter", double(writes) / n,
                   double(card.clocks - begun) / n);
        }
    }
    for (int texels = 0; texels < 2; texels++) {
        card.finish();
        const uint64_t begun = card.clocks;
        const int n = 16384;
        for (int i = 0; i < n; i++) card.write(texels ? 0x800000 + (i / 64 << 9) + (i % 64 << 2) : 0x400000 + (i / 320 << 11) + (i % 320 << 2), i * 0x10203u);
        while (card.read(0) & 0x380) ;
        printf("%s: %.2f clocks a dword\n", texels ? "texture download" : "frame buffer writes", double(card.clocks - begun) / n);
    }
}
int main(int argc, char **argv) {
    int bad = 0;
#ifndef DEVICE
    g3d::load_tables(getenv("SFU") ? getenv("SFU") : "g3d_sfu.mem");
#endif
    for (int i = 1; i < argc; i++) {
        const std::string a = argv[i];
        if (a == "-ppm") ppm = true;
        else if (a == "-v") verbose = true;
        else if (a == "-slow") slow = true;
        else if (a == "-speed") speed();
        else if (a == "-share") share = true;
        else if (a == "-pauses") pauses = true;
        else if (a == "-keep") keep = argv[++i];
        else {
            fflush(stdout);
            const pid_t child = fork();
            if (!child) { const int r = play(a); fflush(stdout); _exit(r); }
            int status;
            waitpid(child, &status, 0);
            if (status) bad = 1;
        }
    }
    return bad;
}
