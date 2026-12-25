// Runs scenes on the core and on the model and compares the memory they
// leave. Arguments: g3d_sfu.mem, then a scene's name or {random, grad, vdepth}:first:count
// [:batches:vertices], vtex:... for the Voodoo's textures, where the texels
// and factors that reach the combiners are compared as well, or vcomb:first:count
// [:batches] for its combine modes. Environment: LATENCY, STALL (percent of clocks in
// which the memory takes nothing), GAPS (percent without a command dword),
// PPM (a directory for pictures of what differs), TRACE (a VCD file; the
// program has to be built with TRACEFLAG=--trace), FROM and TO (its clocks),
// LOG (a name for the files of g3d_log.sv and the model).
// Built with DEVICE, it drives g3d_device through its bus instead.
#ifndef DEVICE
#include "Vg3d.h"
#endif
#include "verilated.h"
#if VM_TRACE
#include "verilated_vcd_c.h"
#else
struct VerilatedVcdC { void close() {} void dump(unsigned long) {} };
#endif
#include "g3d_model.h"
#include "g3d_scenes.h"
#include <cstdio>
#include <deque>
#include <memory>
#include <sys/mman.h>
#include <unistd.h>
using namespace g3d;

static int env(const char *n, int d) { const char *v = getenv(n); return v ? atoi(v) : d; }
static const u32 LOW = 0xe400000, HIGH = 0x10000000;    // what scenes use

#ifdef DEVICE
#include "g3d_device_tb.h"
using Core = Device;
#else
struct Core {
    VerilatedContext ctx;
    std::unique_ptr<Vg3d> top;
    std::unique_ptr<VerilatedVcdC> vcd;
    u8 *mem;
    struct Reply { u64 due; u32 data[4]; };
    std::deque<Reply> replies;
    u64 clocks = 0, reads = 0, writes = 0, stalls = 0;
    std::mt19937 rng{1};
    u64 from = env("FROM", 0), to = env("TO", 1 << 30);
    int latency = env("LATENCY", 20), stall = env("STALL", 0), gaps = env("GAPS", 0);
    explicit Core(u8 *m) : top(nullptr), mem(m) {
        std::string plus = std::string("+log=") + (getenv("LOG") ? getenv("LOG") : "") + ".core";
        const char *args[2] = {"tb", plus.c_str()};
        ctx.commandArgs(getenv("LOG") ? 2 : 1, args);
        top.reset(new Vg3d(&ctx));
#if VM_TRACE
        if (getenv("TRACE")) { ctx.traceEverOn(true); vcd.reset(new VerilatedVcdC); top->trace(vcd.get(), 99); vcd->open(getenv("TRACE")); }
#endif
        top->reset = 1; top->cmd_valid = 0; top->mem_stall = 0; top->mem_ack = 0;
        for (int i = 0; i < 300; i++) tick();
        top->reset = 0;
        for (int i = rng() % 300; i > 0; i--) tick();
        clocks = 0;
        started = true;
    }
    ~Core() { if (vcd) vcd->close(); top->final(); }
    void tick() {
        // Inputs for this clock
        top->mem_stall = stall && (int)(rng() % 100) < stall;
        top->mem_ack = 0;
        if (!replies.empty() && replies.front().due <= clocks) {
            top->mem_ack = 1;
            memcpy(&top->mem_rdata[0], replies.front().data, 16);
            replies.pop_front();
        }
        top->clk = 0; top->eval();
        if (vcd && started && clocks >= from && clocks < to) vcd->dump(2 * clocks);
        if (top->mem_stb && top->mem_stall) stalls++;
        if (top->mem_stb && !top->mem_stall && !top->reset) {
            u32 a = top->mem_addr << 4;
            Reply r = {clocks + latency, {(u32)rng(), 1, 2, 3}};
            if (top->mem_we) {
                writes++;
                for (int i = 0; i < 16; i++) if (top->mem_sel >> i & 1) mem[a + i] = ((u8 *)&top->mem_wdata[0])[i];
            } else {
                reads++;
                memcpy(r.data, mem + a, 16);
            }
            replies.push_back(r);
        }
        accepted = top->cmd_valid && top->cmd_ready;
        top->clk = 1; top->eval();
        if (vcd && started && clocks >= from && clocks < to) vcd->dump(2 * clocks + 1);
        clocks++;
    }
    bool accepted = false, started = false;
    bool run(const std::vector<u32> &cmd, u32 fence) {
        size_t i = 0;
        u64 last = clocks;
        while (true) {
            top->cmd_valid = i < cmd.size() && (!gaps || top->cmd_valid || (int)(rng() % 100) >= gaps);
            if (i < cmd.size()) top->cmd_data = cmd[i];
            tick();
            if (accepted) { i++; last = clocks; top->cmd_valid = 0; }
            if (top->mem_stb) last = clocks;
            if (i == cmd.size() && top->fence == fence && top->idle && replies.empty()) return true;
            if (clocks - last > 1000000) { printf("  stuck in clock %lu at dword %zu of %zu, units %04x\n", clocks, i, cmd.size(), top->busy_units); return false; }
        }
    }
};
#endif

struct Memory {                             // 256 MiB, of which scenes touch LOW to HIGH
    u8 *p = (u8 *)mmap(nullptr, 1 << 28, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    ~Memory() { munmap(p, 1 << 28); }
    u8 *data() { return p; }
    u8 &operator[](size_t i) { return p[i]; }
};

static void picture(const Scene &s, const u8 *a, const u8 *b, const std::string &name) {
    FILE *f = fopen(name.c_str(), "wb");
    fprintf(f, "P6 %d %d 255\n", s.w * 3, s.h);
    for (int y = 0; y < s.h; y++) for (int k = 0; k < 3; k++) for (int x = 0; x < s.w; x++) {
        u32 p[2];
        for (int j = 0; j < 2; j++) {
            const u8 *m = (j ? b : a) + s.color + y * s.pitch();
            if (s.bpp == 32) p[j] = ((u32 *)m)[x] & 0xffffff;
            else { u32 v = ((uint16_t *)m)[x]; p[j] = (v >> 11) * 255 / 31 << 16 | (v >> 5 & 63) * 255 / 63 << 8 | (v & 31) * 255 / 31; }
        }
        u32 v = k < 2 ? p[k] : p[0] != p[1] ? 0xffffff : 0;
        fputc(v >> 16, f); fputc(v >> 8, f); fputc(v, f);
    }
    fclose(f);
}

// The texels in two logs; the first line that differs is shown. The colours
// behind them (16 digits) do not count: nobody works out unused ones.
static bool same_log(const std::string &a, const std::string &b) {
    FILE *f = fopen(a.c_str(), "r"), *g = fopen(b.c_str(), "r");
    char p[512] = "", q[512] = "";
    int n = 0;
    bool same = f && g;
    while (same) {
        const char *x = fgets(p, sizeof p, f), *y = fgets(q, sizeof q, g);
        if (!x && !y) break;
        n++;
        for (char *l : {p, q}) for (char *c = strchr(l, ' '); c; c = strchr(c + 1, ' ')) if (strspn(c + 1, "0123456789abcdef") == 16) { strcpy(c, "\n"); break; }
        if (!x || !y || strcmp(p, q)) { printf("  texels, line %d: %s  should be %s", n, x ? p : "missing\n", y ? q : "missing\n"); same = false; }
    }
    if (f) fclose(f);
    if (g) fclose(g);
    return same && n;
}

static bool test(const std::string &name, const std::function<void(Scene &)> &draw, bool texels = false) {
#ifdef DEVICE
    texels = false;
#endif
    const std::string own_log = "log-" + name + "-" + std::to_string(getpid());
    if (texels) setenv("LOG", own_log.c_str(), 1);
    Memory a, b;
    auto s = std::make_unique<Scene>(a.data());
    draw(*s);
    const auto cmd = s->end();
    memcpy(b.data() + LOW, a.data() + LOW, HIGH - LOW);
    Model model(b.data());
    const char *log = getenv("LOG");
    if (log) model.open_log(std::string(log) + ".model");
    model.run(cmd.data(), cmd.size());
    if (log) for (FILE *f : model.log) fclose(f);
    auto running = std::make_unique<Core>(a.data());
    Core &core = *running;
    bool ok = core.run(cmd, 1);
    const u64 clocks = core.clocks, reads = core.reads, writes = core.writes;
    running.reset();                        // closes its logs
    if (texels) {
        ok &= same_log(own_log + ".core.texels", own_log + ".model.texels");
        for (const char *w : {".core", ".model"}) for (const char *k : {".planes", ".quads", ".texels", ".pixels"}) remove((own_log + w + k).c_str());
        unsetenv("LOG");
    }
    u32 zb = s->depth, zn = (s->h + 3) / 4 * ((s->w + 7) / 8) * 128, cb = s->color, cn = s->h * s->pitch();
    int bad_c = 0, bad_z = 0, other = 0, fx = 0, fy = 0, lx = 0, ly = 0;
    for (u32 i = LOW; i < HIGH; i += 4) {
        if (*(u32 *)&a[i] == *(u32 *)&b[i]) continue;
        if (i >= cb && i < cb + cn) {
            u32 o = i - cb; int y = o / s->pitch(), x = o % s->pitch() / (s->bpp == 32 ? 4 : 2);
            if (!bad_c++) { fx = x; fy = y; }
            if (bad_c <= env("SHOW", 1)) printf("  colour at %d,%d: %08x, should be %08x\n", x, y, *(u32 *)&a[i], *(u32 *)&b[i]);
            lx = x; ly = y;
        } else if (i >= zb && i < zb + zn) {
            if (bad_z++ < env("SHOW", 1)) { u32 o = (i - zb) / 4, t = o / 32, n = o % 32; printf("  depth at %u,%u: %08x, should be %08x\n", t % ((s->w + 7) / 8) * 8 + (n >> 2 & 3) * 2 + (n & 1),
                                    t / ((s->w + 7) / 8) * 4 + (n >> 4) * 2 + (n >> 1 & 1), *(u32 *)&a[i], *(u32 *)&b[i]); }
        } else if (!other++) printf("  %08x written\n", i);
    }
    ok = ok && !bad_c && !bad_z && !other;
    if (bad_c) printf("  colour: first at %d,%d, last at %d,%d\n", fx, fy, lx, ly);
    printf("%-10s %s: %lu clocks, %lu vertices, %lu triangles, %lu drawn, %lu quads, %.2f pixels a clock, memory %lu reads %lu writes; %d colour, %d depth, %d other errors\n", name.c_str(),
           ok ? "ok" : "FAILED", clocks, model.stats.vertices, model.stats.triangles, model.stats.drawn, model.stats.quads,
           (double)model.stats.pixels / clocks, reads, writes, bad_c, bad_z, other);
    if (!ok && getenv("PPM")) picture(*s, a.data(), b.data(), std::string(getenv("PPM")) + "/" + name + ".ppm");
    fflush(stdout);
    return ok;
}

int main(int argc, char **argv) {
    load_tables(argv[1]);
    int bad = 0;
    for (int i = 2; i < argc; i++) {
        std::string n = argv[i];
        if (n == "lit") bad += !test(n, scene_lit);
        else if (n == "textured") bad += !test(n, scene_textured);
        else if (n == "effects") bad += !test(n, scene_effects);
        else if (n == "voodootex") bad += !test(n, scene_voodootex, true);
        else if (n == "vcomb") bad += !test(n, scene_vcomb);
        else if (n == "gradients") bad += !test(n, scene_gradients);
        else {
            // random, grad (gradients among the others), vdepth (and the Voodoo's depth), vtex or vcomb
            const size_t colon = n.find(':');
            const std::string kind = n.substr(0, colon);
            const int more = kind == "grad" ? 1 : kind == "vdepth" ? 3 : 0;
            int first = 0, count = 1, batches = kind == "vcomb" ? 40 : 20, per = 40;
            if (colon != std::string::npos) sscanf(n.c_str() + colon, ":%d:%d:%d:%d", &first, &count, &batches, &per);
            for (int k = first; k < first + count; k++) bad += !test(kind + std::to_string(k), [&](Scene &s) {
                if (kind == "vtex" || kind == "vtexgrad") scene_vtex(s, k, batches, per, kind == "vtexgrad");
                else if (kind == "vcomb") scene_vcomb_random(s, k, batches);
                else scene_random(s, k, batches, per, more);
            }, kind == "vtex" || kind == "vtexgrad");
        }
    }
    return bad != 0;
}
