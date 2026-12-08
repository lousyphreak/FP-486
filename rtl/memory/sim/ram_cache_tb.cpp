// Drives ram_cache like the 486 bus bridge, with one request at a time,
// against an in-order controller model with random stalls and latency.
// Every read is checked against a byte-level memory model. Directed tests
// count fabric clocks for the CPU's 2-1-1-1 hits, x-1-1-1 misses and posted
// writes. After the buffer drains, controller memory must match the model.
#include "Vram_cache_tb.h"
#include <algorithm>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <random>
#include <string>
#include <unordered_map>

static Vram_cache_tb t;
static uint64_t now = 0;
static std::mt19937_64 rng(1);
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

enum { DEMAND_READ = 0, PREFETCH_READ = 1, DEMAND_WRITE = 2, WRITE_DRAIN = 3 };
static std::unordered_map<uint32_t, uint8_t> ddr, golden;
static uint8_t initial(uint32_t a) { return uint8_t((a * 0x9e3779b1u) >> 24); }
static uint8_t peek(const std::unordered_map<uint32_t, uint8_t> &m, uint32_t a)
{
    auto it = m.find(a);
    return it == m.end() ? initial(a) : it->second;
}
static uint32_t word(const std::unordered_map<uint32_t, uint8_t> &m, uint32_t a)
{
    return peek(m, a) | peek(m, a + 1) << 8 | peek(m, a + 2) << 16 | uint32_t(peek(m, a + 3)) << 24;
}

struct Op { uint64_t ready; int id; uint32_t data[4]; };
static std::deque<Op> queue;
static uint64_t last_ready = 0;
static int stall_percent = 20, min_latency = 8, max_latency = 24;
// Clocks of demand traffic for the request in progress.
static uint64_t demand_offer, demand_ack, drain_ack;

struct Cpu { bool ack, stall; uint32_t rdata; };
static Cpu clock_edge()
{
    t.ddr_stall = int(rng() % 100) < stall_percent;
    // Like the bridge, mark the address stable with every request. Between
    // requests the address wanders and is stable at random, so the RAMs
    // also read addresses that no request uses.
    if (t.stb) {
        t.addr_stable = 1;
    } else {
        t.addr_stable = rng() & 1;
        t.addr = uint32_t(rng());
    }
    const bool ack = !queue.empty() && queue.front().ready <= now;
    t.ddr_ack = ack;
    t.ddr_ack_id = ack ? queue.front().id : 0;
    for (int i = 0; i < 4; ++i) t.ddr_rdata[i] = ack ? queue.front().data[i] : 0xdeadbeef;
    t.clk = 0;
    t.eval();
    const Cpu cpu{bool(t.ack), bool(t.stall), t.rdata};
    if (t.ddr_stb && (t.ddr_id == DEMAND_READ || t.ddr_id == DEMAND_WRITE) && demand_offer == UINT64_MAX)
        demand_offer = now;
    if (t.ddr_stb && !t.ddr_stall) {
        Op op{};
        op.id = t.ddr_id;
        const uint32_t base = uint32_t(t.ddr_addr) << 4;
        for (int b = 0; b < 16; ++b) {
            if (t.ddr_we && (t.ddr_sel >> b & 1)) ddr[base + b] = uint8_t(t.ddr_wdata[b / 4] >> (8 * (b % 4)));
            op.data[b / 4] |= uint32_t(peek(ddr, base + b)) << (8 * (b % 4));
        }
        CHECK(bool(t.ddr_we) == bool(op.id & 2), "request id %d with we %d", op.id, int(t.ddr_we));
        op.ready = std::max(now + min_latency + rng() % (max_latency - min_latency + 1), last_ready + 1);
        last_ready = op.ready;
        queue.push_back(op);
    }
    if (ack) {
        if (queue.front().id == DEMAND_READ || queue.front().id == DEMAND_WRITE) demand_ack = now;
        if (queue.front().id == WRITE_DRAIN) drain_ack = now;
        queue.pop_front();
    }
    t.clk = 1;
    t.eval();
    ++now;
    return cpu;
}

static void idle(int clocks)
{
    t.cyc = 0;
    t.stb = 0;
    t.lock = 0;
    while (clocks--) clock_edge();
}

struct Result { uint64_t accept, ack; uint32_t data; };
static Result access(bool write, bool lock, uint32_t address, unsigned sel, uint32_t wdata)
{
    t.cyc = 1;
    t.stb = 1;
    t.we = write;
    t.lock = lock;
    t.addr = address >> 2;
    t.sel = sel;
    t.wdata = wdata;
    demand_offer = demand_ack = drain_ack = UINT64_MAX;
    Result r{};
    for (int n = 0;; ++n) {
        const Cpu cpu = clock_edge();
        if (!cpu.stall) { r.accept = now - 1; break; }
        if (n > 100000) { CHECK(false, "request never accepted"); std::exit(1); }
    }
    t.stb = 0;
    uint32_t expected = word(golden, address);
    if (write)
        for (int b = 0; b < 4; ++b)
            if (sel >> b & 1) golden[address + b] = uint8_t(wdata >> (8 * b));
    for (int n = 0;; ++n) {
        const Cpu cpu = clock_edge();
        if (cpu.ack) { r.ack = now - 1; r.data = cpu.rdata; break; }
        if (n > 5000) { CHECK(false, "no ACK for %s %06x", write ? "write" : "read", address); std::exit(1); }
    }
    if (!write) CHECK(r.data == expected, "read %06x: %08x, expected %08x", address, r.data, expected);
    t.cyc = lock;   // A locked sequence keeps CYC between its transfers.
    return r;
}
static Result read(uint32_t a) { return access(false, false, a, 0xf, 0); }
static Result write(uint32_t a, uint32_t v, unsigned sel = 0xf) { return access(true, false, a, sel, v); }

static void directed()
{
    stall_percent = 0;
    idle(400);
    // Miss: the demand read is offered in the lookup clock and the CPU is
    // acknowledged on the controller's reply. The rest of the line hits.
    const uint32_t line = 0x123450;
    Result r = read(line + 4);
    CHECK(demand_offer == r.accept + 1, "miss offered %+" PRId64 " clocks after acceptance",
          int64_t(demand_offer - r.accept));
    CHECK(r.ack == demand_ack, "miss acknowledged %+" PRId64 " clocks after the controller reply",
          int64_t(r.ack - demand_ack));
    for (uint32_t offset : {8u, 12u, 0u, 4u}) {
        r = read(line + offset);
        CHECK(r.ack == r.accept + 1, "hit took %" PRIu64 " clocks", r.ack - r.accept);
    }
    // Posted writes: the first two lines enter the buffer in the lookup clock,
    // and further stores to the newest line merge.
    idle(400);
    for (uint32_t a : {0x200000u, 0x200004u, 0x200010u, 0x200014u, 0x20001cu}) {
        r = write(a, uint32_t(rng()));
        CHECK(r.ack == r.accept + 1, "posted write %06x took %" PRIu64 " clocks", a, r.ack - r.accept);
        CHECK(demand_offer == UINT64_MAX, "posted write %06x reached the controller", a);
    }
    // A write to a cached line updates it, and the next read still hits.
    idle(400);
    r = write(line + 8, 0x5a5aa5a5, 0x6);
    CHECK(r.ack == r.accept + 1, "write to a cached line took %" PRIu64 " clocks", r.ack - r.accept);
    r = read(line + 8);
    CHECK(r.ack == r.accept + 1, "hit after a store took %" PRIu64 " clocks", r.ack - r.accept);
    // A read miss of a buffered line forces that line's drain, which the
    // buffer offers from registers a clock later. The demand read follows it.
    idle(400);
    write(0x300000, 0x11223344);
    r = read(0x300000);
    // The controller orders commands, so the read need only follow the drain.
    CHECK(drain_ack != UINT64_MAX && drain_ack < r.ack, "dependent read overtook the drain");
    CHECK(demand_offer <= r.accept + 3, "dependent read offered %+" PRId64 " clocks after acceptance",
          int64_t(demand_offer - r.accept));
    std::printf("dependent read: drain reply %+" PRId64 ", demand offer %+" PRId64 ", ACK %+" PRId64 " clocks\n",
                int64_t(drain_ack - r.accept), int64_t(demand_offer - r.accept), int64_t(r.ack - r.accept));
    stall_percent = 20;
}

int main(int argc, char **argv)
{
    const uint64_t operations = argc > 1 ? std::strtoull(argv[1], nullptr, 0) : 200000;
    t.reset = 1;
    idle(4);
    t.reset = 0;
    idle(20000);   // tag clear
    directed();

    // Random traffic in a window with hits, evictions, merges and dependencies.
    uint64_t reads = 0, read_hits = 0, read_clocks = 0, writes = 0, posted = 0, locked = 0;
    for (uint64_t i = 0; i < operations; ++i) {
        const int pick = int(rng() % 100);
        const uint32_t window = rng() % 8 ? 0x2000 : 0x80000;
        const uint32_t a = 0x100000 + (uint32_t(rng() % window) & ~3u);
        if (pick < 4) {
            // Locked read-modify-write.
            access(false, true, a, 0xf, 0);
            access(true, true, a, 0xf, uint32_t(rng()));
            t.cyc = 0;
            locked++;
        } else if (pick < 55) {
            Result r = read(a);
            reads++;
            read_clocks += r.ack - r.accept;
            read_hits += r.ack == r.accept + 1;
        } else {
            unsigned sel = 1 + rng() % 15;
            Result r = write(a, uint32_t(rng()), sel);
            writes++;
            posted += r.ack == r.accept + 1;
        }
        if (rng() % 64 == 0) idle(int(rng() % 120));
        else if (rng() % 4 == 0) idle(int(rng() % 3));
    }

    // Drain and compare the controller's memory with the model.
    idle(2000);
    CHECK(queue.empty(), "controller requests still pending");
    uint64_t compared = 0;
    for (const auto &[address, value] : golden) {
        CHECK(peek(ddr, address) == value, "memory %06x: %02x, expected %02x", address, peek(ddr, address), value);
        compared++;
    }
    std::printf("%" PRIu64 " reads (%" PRIu64 " in one clock, %.2f clocks average), %" PRIu64
                " writes (%" PRIu64 " posted in one clock), %" PRIu64 " locked pairs, %" PRIu64 " bytes compared\n",
                reads, read_hits, double(read_clocks) / double(reads), writes, posted, locked, compared);
    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
