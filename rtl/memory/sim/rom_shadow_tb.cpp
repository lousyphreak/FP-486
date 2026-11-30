// Checks the reset-time copy of the BIOS and VGA BIOS images into DDR3
// through the RAM arbiter and cache, against an in-order controller model.
// Run from a scratch directory: it writes bios.mem and vga.mem there.
#include "Vrom_shadow_tb.h"
#include <algorithm>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <random>
#include <unordered_map>
#include <vector>

static std::mt19937_64 rng(2);
static int errors = 0;
static uint64_t now = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::vector<uint32_t> bios(16384), vga(16384);
static void write_image(const char *name, std::vector<uint32_t> &words)
{
    std::ofstream out(name);
    for (auto &w : words) {
        w = uint32_t(rng());
        char line[16];
        std::snprintf(line, sizeof line, "%08x\n", w);
        out << line;
    }
}

static Vrom_shadow_tb *t;
static std::unordered_map<uint32_t, uint8_t> ddr;
static uint8_t peek(uint32_t a)
{
    auto it = ddr.find(a);
    return it == ddr.end() ? uint8_t(a * 0x9e3779b1u >> 24) : it->second;
}
struct Op { uint64_t ready; int id; uint32_t data[4]; };
static std::deque<Op> queue;
static uint64_t last_ready = 0;

struct Cpu { bool ack, stall; uint32_t rdata; bool dma_ack; uint32_t dma_rdata[4]; };
static Cpu clock_edge()
{
    t->ddr_stall = rng() % 100 < 20;
    const bool ack = !queue.empty() && queue.front().ready <= now;
    t->ddr_ack = ack;
    t->ddr_ack_id = ack ? queue.front().id : 0;
    for (int i = 0; i < 4; ++i) t->ddr_rdata[i] = ack ? queue.front().data[i] : 0xdeadbeef;
    t->clk = 0;
    t->eval();
    Cpu cpu{bool(t->cpu_ack), bool(t->cpu_stall), t->cpu_rdata, bool(t->dma_ack), {}};
    for (int i = 0; i < 4; ++i) cpu.dma_rdata[i] = t->dma_rdata[i];
    if (t->ddr_stb && !t->ddr_stall) {
        Op op{};
        op.id = t->ddr_id;
        const uint32_t base = uint32_t(t->ddr_addr) << 4;
        for (int b = 0; b < 16; ++b) {
            if (t->ddr_we && (t->ddr_sel >> b & 1)) ddr[base + b] = uint8_t(t->ddr_wdata[b / 4] >> (8 * (b % 4)));
            op.data[b / 4] |= uint32_t(peek(base + b)) << (8 * (b % 4));
        }
        op.ready = std::max(now + 8 + rng() % 17, last_ready + 1);
        last_ready = op.ready;
        queue.push_back(op);
    }
    if (ack) queue.pop_front();
    t->clk = 1;
    t->eval();
    ++now;
    return cpu;
}

static uint64_t wait_copy()
{
    const uint64_t begin = now;
    for (int n = 0; t->busy; ++n) {
        if (n > 2000000) { CHECK(false, "copy did not finish"); std::exit(1); }
        CHECK(clock_edge().stall, "CPU port open during the copy");
    }
    return now - begin;
}

static uint32_t access(bool write, uint32_t address, uint32_t wdata = 0)
{
    t->cpu_cyc = t->cpu_stb = 1;
    t->cpu_we = write;
    t->cpu_addr = address >> 2;
    t->cpu_sel = 0xf;
    t->cpu_wdata = wdata;
    for (int n = 0; clock_edge().stall; ++n)
        if (n > 100000) { CHECK(false, "CPU request never accepted"); std::exit(1); }
    t->cpu_stb = 0;
    for (int n = 0;; ++n) {
        const Cpu cpu = clock_edge();
        if (cpu.ack) { t->cpu_cyc = 0; return cpu.rdata; }
        if (n > 5000) { CHECK(false, "no CPU ACK at %08x", address); std::exit(1); }
    }
}

// One ISA DMA line access through the arbiter's snoop handshake: a read of
// the line holding the address, or a write of one byte into it. Returns the
// word holding the address.
static uint32_t dma(bool write, uint32_t address, uint8_t value = 0)
{
    t->dma_req = 1;
    t->dma_we = write;
    t->dma_addr = address >> 4;
    for (int i = 0; i < 4; ++i) t->dma_wdata[i] = 0x5a5a5a5au;
    t->dma_wdata[address / 4 % 4] = uint32_t(value) << (8 * (address % 4));
    t->dma_sel = 1u << (address % 16);
    for (int n = 0; !t->dma_snoop_req; ++n) {
        if (n > 1000) { CHECK(false, "no DMA snoop request"); std::exit(1); }
        clock_edge();
    }
    t->dma_snoop_grant = 1;
    uint32_t data = 0;
    for (int n = 0;; ++n) {
        const Cpu bus = clock_edge();
        data = bus.dma_rdata[address / 4 % 4];
        if (bus.dma_ack) break;
        if (n > 5000) { CHECK(false, "no DMA ACK at %06x", address); std::exit(1); }
    }
    t->dma_req = 0;
    t->dma_snoop_grant = 0;
    clock_edge();
    return data;
}

static void check_images(const char *when)
{
    // Read through the cache, including the reset alias of the BIOS.
    for (int i = 0; i < 4000; ++i) {
        const uint32_t word = uint32_t(rng() % 16384);
        const int which = int(rng() % 3);
        const uint32_t base = which == 0 ? 0xf0000 : which == 1 ? 0xffff0000 : 0xc0000;
        const uint32_t want = which == 2 ? vga[word] : bios[word];
        const uint32_t got = access(false, base + 4 * word);
        CHECK(got == want, "%s: read %08x = %08x, expected %08x", when, base + 4 * word, got, want);
    }
}

static void check_ddr(const char *when)
{
    for (int n = 0; n < 4000; ++n) clock_edge();
    CHECK(queue.empty(), "%s: controller requests pending", when);
    int bad = 0;
    for (uint32_t i = 0; i < 16384; ++i)
        for (int b = 0; b < 4; ++b) {
            bad += peek(0xf0000 + 4 * i + b) != uint8_t(bios[i] >> (8 * b));
            bad += peek(0xc0000 + 4 * i + b) != uint8_t(vga[i] >> (8 * b));
        }
    CHECK(bad == 0, "%s: %d DDR3 bytes differ from the images", when, bad);
}

int main()
{
    write_image("bios.mem", bios);
    write_image("vga.mem", vga);
    t = new Vrom_shadow_tb;
    t->reset = 1;
    t->start = 0;
    for (int n = 0; n < 4; ++n) clock_edge();
    t->reset = 0;
    CHECK(t->busy, "no copy after power-on reset");
    const uint64_t first = wait_copy();
    check_ddr("power-on copy");
    check_images("after power-on copy");

    // ISA DMA reads and writes the copies like other memory.
    for (int i = 0; i < 200; ++i) {
        const uint32_t word = uint32_t(rng() % 16384);
        const bool in_bios = i % 2;
        const uint32_t base = in_bios ? 0xf0000 : 0xc0000;
        const uint32_t want = in_bios ? bios[word] : vga[word];
        CHECK(dma(false, base + 4 * word + i % 4) == want, "DMA read %06x", base + 4 * word);
    }
    dma(true, 0xc0000 + 0x123 * 4 + 2, 0xa5);
    CHECK(access(false, 0xc0000 + 0x123 * 4) == ((vga[0x123] & 0xff00ffff) | 0xa50000),
          "CPU read after a DMA write");

    // BIOS-style writes to both images, partly still in the cache and its
    // write buffer, then a full reset restores the images everywhere.
    for (int i = 0; i < 2000; ++i) {
        const uint32_t word = uint32_t(rng() % 16384);
        access(true, (i % 2 ? 0xc0000 : 0xf0000) + 4 * word, uint32_t(rng()));
    }
    access(true, 0xffff0000 + 4 * 7, 0x12345678);
    CHECK(access(false, 0xf0000 + 4 * 7) == 0x12345678, "alias write not visible at F0000");
    t->start = 1;
    clock_edge();
    t->start = 0;
    CHECK(t->busy, "no copy after a full reset");
    const uint64_t second = wait_copy();
    check_images("after reset copy");
    check_ddr("reset copy");

    // A reset during a copy starts it over.
    t->start = 1;
    clock_edge();
    t->start = 0;
    for (int n = 0; n < 20000; ++n) clock_edge();
    t->start = 1;
    clock_edge();
    t->start = 0;
    wait_copy();
    check_ddr("restarted copy");

    std::printf("copy took %" PRIu64 " clocks after power-on and %" PRIu64 " after a reset\n", first, second);
    t->final();
    delete t;
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
