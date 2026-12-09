// Checks the reset-time load of the BIOS, the VGA BIOS and other pieces from
// the configuration flash into DDR3 through the RAM arbiter and cache,
// against a SPI flash model and an in-order controller model.
#include "Vflash_loader_tb.h"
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

static std::vector<uint32_t> bios(16384), vga(16384), extra(3);
static constexpr uint32_t BASE = 0xc00000, MAGIC = 0x4d525046, EXTRA_AT = 0x200000;

static Vflash_loader_tb *t;

// The flash: 16 MiB, erased, with the pieces from BASE on.
static std::vector<uint8_t> flash(1u << 24, 0xff);
static void put32(uint32_t &at, uint32_t value)
{
    for (int b = 0; b < 4; ++b) flash[at++] = uint8_t(value >> (8 * b));
}
static void piece(uint32_t &at, uint32_t ram, std::vector<uint32_t> &words)
{
    put32(at, MAGIC);
    put32(at, ram);
    put32(at, uint32_t(words.size() * 4));
    for (auto &w : words) {
        w = uint32_t(rng());
        put32(at, w);
    }
}

// A Fast Read (0Bh) flash in SPI mode 0, checking the bus rules it relies on.
static struct {
    bool cs_n = true, sck = false, mosi = false, miso = true;
    int bits = 0;               // bits taken since CS# fell
    uint32_t command = 0, address = 0;
    uint8_t out = 0;
    int out_bits = 0;
    uint64_t sck_changed = 0;
    uint64_t reads = 0;
} spi;

static void flash_edge()
{
    const bool cs_n = t->flash_cs_n, sck = t->flash_sck, mosi = t->flash_mosi;
    if (sck != spi.sck) {
        CHECK(now - spi.sck_changed >= 2, "SCK half period of %" PRIu64 " clocks", now - spi.sck_changed);
        spi.sck_changed = now;
    }
    if (spi.cs_n && !cs_n) {
        CHECK(!sck, "CS# fell with SCK high");
        spi.bits = 0;
        spi.command = 0;
        spi.address = 0;
        spi.out_bits = 0;
        ++spi.reads;
    }
    if (!cs_n && sck && !spi.sck) {
        CHECK(mosi == spi.mosi, "MOSI changed with the rising edge");
        if (spi.bits < 40) {
            if (spi.bits < 8) spi.command = spi.command << 1 | mosi;
            else if (spi.bits < 32) spi.address = spi.address << 1 | mosi;
            ++spi.bits;
            if (spi.bits == 8) CHECK(spi.command == 0x0b, "flash command %02x", spi.command);
            if (spi.bits == 32) CHECK(spi.address == BASE, "flash read at %06x", spi.address);
        }
    }
    if (!cs_n && !sck && spi.sck && spi.bits == 40) {
        // Data goes out on the falling edges from the last dummy bit's on.
        if (spi.out_bits == 0) {
            spi.out = flash[spi.address++ & 0xffffff];
            spi.out_bits = 8;
        }
        spi.miso = spi.out >> 7 & 1;
        spi.out <<= 1;
        --spi.out_bits;
    }
    if (cs_n) spi.miso = true;
    spi.cs_n = cs_n;
    spi.sck = sck;
    spi.mosi = mosi;
    t->flash_miso = spi.miso;
}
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
    flash_edge();
    return cpu;
}

static uint64_t wait_copy()
{
    const uint64_t begin = now;
    for (int n = 0; t->busy; ++n) {
        if (n > 10000000) { CHECK(false, "load did not finish"); std::exit(1); }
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
    for (uint32_t i = 0; i < extra.size(); ++i)
        for (int b = 0; b < 4; ++b)
            bad += peek(EXTRA_AT + 4 * i + b) != uint8_t(extra[i] >> (8 * b));
    CHECK(bad == 0, "%s: %d DDR3 bytes differ from the images", when, bad);
}

int main()
{
    // The pieces, an empty one among them; the erased flash ends the list.
    uint32_t at = BASE;
    std::vector<uint32_t> none;
    piece(at, 0xf0000, bios);
    piece(at, 0x100000, none);
    piece(at, 0xc0000, vga);
    piece(at, EXTRA_AT, extra);
    t = new Vflash_loader_tb;
    t->reset = 1;
    t->start = 0;
    t->flash_ready = 0;
    t->flash_miso = 1;
    for (int n = 0; n < 4; ++n) clock_edge();
    t->reset = 0;
    CHECK(t->busy, "no load after power-on reset");
    // Nothing moves until configuration has let go of the flash.
    for (int n = 0; n < 1000; ++n) clock_edge();
    CHECK(spi.sck_changed == 0 && spi.reads == 0, "flash used before it was ready");
    t->flash_ready = 1;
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

    // Erased flash: the load ends at the first header and leaves RAM alone.
    std::fill(flash.begin() + BASE, flash.begin() + at, 0xff);
    t->start = 1;
    clock_edge();
    t->start = 0;
    const uint64_t empty = wait_copy();
    CHECK(empty < 1000, "an empty flash took %" PRIu64 " clocks", empty);
    CHECK(t->flash_cs_n, "CS# low after the load");
    check_images("after an empty load");

    std::printf("load took %" PRIu64 " clocks after power-on, %" PRIu64 " after a reset, %" PRIu64 " when empty\n",
                first, second, empty);
    t->final();
    delete t;
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
