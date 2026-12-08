// Checks both ISA DMA controllers through the I/O decode, the RAM arbiter and
// a RAM cache, behind a DDR3 controller model with random stalls and latency.
//
// An 8237A model, written from the Intel datasheet, follows every byte
// access as the controller handles it and every DACK. Each register read must
// match the model, each DACK must be one the model allows, carry the right
// byte or word and flag terminal count when the model reaches it, and an
// allowed transfer must not wait forever. A memory model follows the CPU's
// and the DMA's writes: every DMA read and every byte the DMA writes back
// must match it, and so must memory read through the CPU at the end. A model
// of the 486 bridge holds the CPU for each snoop request after its current
// access, and the testbench checks that each line operation takes one snoop
// and one RAM access per 32-bit word (reads all four, writes only the words
// with bytes to store).
//
// Directed runs check that sequential transfers snoop exactly once per
// 16-byte line, that a polling program finds written data at once, and that
// an idle line is written back. Random runs program every transferring
// channel with random modes, addresses, counts and pages, with devices that
// request at random rates, while the CPU polls registers and accesses memory.
// A register fuzz phase then writes and reads random values at every DMA
// port with random byte enables.
//
// Usage: Vdma_tb [seed [runs [fuzz_accesses]]]
#include "Vdma_tb.h"
#include <algorithm>
#include <bit>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <random>
#include <set>
#include <unordered_map>
#include <vector>

static std::mt19937_64 rng(1);
static int errors = 0;
static uint64_t now = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 30) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)
#define FATAL(...) do { CHECK(false, __VA_ARGS__); std::printf("FAILED: %d errors\n", errors); std::exit(1); } while (0)

static Vdma_tb *t;
static unsigned random_below(unsigned n) { return unsigned(rng() % n); }
static bool chance(unsigned percent) { return random_below(100) < percent; }

// --- Memory ---------------------------------------------------------------

static uint8_t initial_byte(uint32_t a) { return uint8_t((a * 0x9e3779b1u) >> 24); }
static std::unordered_map<uint32_t, uint8_t> ddr, golden;
static uint8_t ddr_peek(uint32_t a) { auto it = ddr.find(a); return it == ddr.end() ? initial_byte(a) : it->second; }
static uint8_t gold(uint32_t a) { auto it = golden.find(a); return it == golden.end() ? initial_byte(a) : it->second; }
// VGA memory is not RAM: DMA reads it as FFh and its writes are dropped.
static bool hole(uint32_t a) { return a >= 0xa0000 && a < 0xc0000; }

struct DdrOp { uint64_t ready; int id; uint32_t data[4]; };
static std::deque<DdrOp> ddr_queue;
static uint64_t ddr_last_ready = 0;

// --- 8237A model ----------------------------------------------------------

struct Channel {
    uint16_t base_addr = 0, base_count = 0, addr = 0, count = 0;
    uint8_t mode = 0;  // mode register bits 7:2
    bool mask = true, request = false, tc = false, block = false;
};
struct Controller { Channel ch[4]; bool disabled = false, flip = false; };
struct Model {
    Controller c[2];
    uint8_t page[8] = {};

    static int page_channel(int port)
    {
        switch (port) {
        case 0x87: return 0; case 0x83: return 1; case 0x81: return 2; case 0x82: return 3;
        case 0x8f: return 4; case 0x8b: return 5; case 0x89: return 6; case 0x8a: return 7;
        default: return -1;
        }
    }
    static bool dma_port(int port)
    {
        return port < 0x10 || (port >= 0xc0 && port <= 0xdf && !(port & 1)) || page_channel(port) >= 0;
    }

    uint8_t reg(int ci, int index, bool write, uint8_t v, uint8_t dreq)
    {
        Controller &k = c[ci];
        if (index < 8) {
            Channel &ch = k.ch[index >> 1];
            uint16_t &current = index & 1 ? ch.count : ch.addr;
            uint16_t &base = index & 1 ? ch.base_count : ch.base_addr;
            const int shift = k.flip ? 8 : 0;
            k.flip = !k.flip;
            if (!write) return uint8_t(current >> shift);
            current = uint16_t((current & ~(0xff << shift)) | v << shift);
            base = uint16_t((base & ~(0xff << shift)) | v << shift);
            return 0xff;
        }
        if (!write) {
            switch (index) {
            case 8: {
                uint8_t status = 0;
                for (int i = 0; i < 4; ++i) {
                    status |= uint8_t(k.ch[i].tc) << i;
                    status |= uint8_t((dreq >> i & 1) || k.ch[i].request) << (4 + i);
                    k.ch[i].tc = false;
                }
                return status;
            }
            case 13: return 0;
            case 15: {
                uint8_t m = 0xf0;
                for (int i = 0; i < 4; ++i) m |= uint8_t(k.ch[i].mask) << i;
                return m;
            }
            default: return 0xff;
            }
        }
        Channel &sel = k.ch[v & 3];
        switch (index) {
        case 8: k.disabled = v & 4; break;
        case 9: sel.request = v & 4; break;
        case 10: sel.mask = v & 4; break;
        case 11: sel.mode = v >> 2; sel.block = false; break;
        case 12: k.flip = false; break;
        case 13:
            for (auto &ch : k.ch) { ch.mask = true; ch.request = ch.tc = ch.block = false; }
            k.disabled = k.flip = false;
            break;
        case 14: for (auto &ch : k.ch) ch.mask = false; break;
        case 15: for (int i = 0; i < 4; ++i) k.ch[i].mask = v >> i & 1; break;
        }
        return 0xff;
    }

    // One byte access at an I/O port. dreq is the DREQ lines in that clock.
    uint8_t access(int port, bool write, uint8_t v, uint8_t dreq)
    {
        if (port < 0x10) return reg(0, port, write, v, dreq & 0xf);
        if (port >= 0xc0 && port <= 0xdf) return port & 1 ? 0xff : reg(1, (port - 0xc0) >> 1, write, v, dreq >> 4);
        const int g = page_channel(port);
        if (g < 0) return 0xff;
        if (write) page[g] = v;
        return page[g];
    }

    Channel &chan(int g) { return c[g / 4].ch[g % 4]; }
    // Whether a transfer may start on channel g with these DREQ lines.
    bool allowed(int g, uint8_t dreq) const
    {
        const Controller &k = c[g / 4];
        const Channel &ch = k.ch[g % 4];
        const int mode = ch.mode >> 4, kind = ch.mode & 3;
        if (k.disabled || g == 4 || mode == 3 || kind == 3) return false;
        return (!ch.mask && ((dreq >> g & 1) || (mode == 2 && ch.block))) || (mode == 2 && ch.request);
    }
    uint32_t address(int g)
    {
        Channel &ch = chan(g);
        return g < 4 ? uint32_t(page[g]) << 16 | ch.addr : uint32_t(page[g] & 0xfe) << 16 | uint32_t(ch.addr) << 1;
    }
    // Applies a transfer; returns whether it reached terminal count.
    bool transfer(int g)
    {
        Channel &ch = chan(g);
        const bool terminal = ch.count == 0, autoinit = ch.mode & 4;
        if (terminal) {
            ch.tc = true;
            ch.request = ch.block = false;
            if (!autoinit) ch.mask = true;
        } else if (ch.mode >> 4 == 2) {
            ch.block = true;
        }
        if (terminal && autoinit) {
            ch.addr = ch.base_addr;
            ch.count = ch.base_count;
        } else {
            ch.addr = uint16_t(ch.mode & 8 ? ch.addr - 1 : ch.addr + 1);
            ch.count = uint16_t(ch.count - 1);
        }
        return terminal;
    }
};
static Model model;

// --- Devices, bridge and CPU state ----------------------------------------

// A device drops its request in the clock after DACK, or a clock later when
// late, as through a register on the board; hold keeps requesting through
// DACKs, as in demand mode.
struct Device {
    bool active = false, dreq = false, hold = false, late = false;
    unsigned rate = 10;
    int ack_age = 0;
    uint16_t data = 0;
};
static Device dev[8];
static uint8_t dreq_now = 0, dreq_before = 0;

enum class Hold { idle, wait, grant, release };
static Hold hold = Hold::idle;
// A CPU cycle may still start in the first clocks of a hold request, before
// the bridge raises HOLD.
static int hold_delay = 0, hold_age = 0, hold_window = 0;
static bool grant_next = false, cpu_busy = false;
static uint32_t snoop_line = 0;
static bool snoop_write = false, snoop_seen = false;
static uint64_t snoops = 0, line_ops = 0, line_reads = 0, line_writes = 0, words = 0, transfers = 0, bytes_moved = 0;
static int line_words = 0;
// Coverage: transfers per channel, and transfers by kind.
static uint64_t per_channel[8] = {}, terminals = 0, reloads = 0, decrements = 0, blocks = 0, verifies = 0,
                holes = 0;
static uint64_t stuck[2] = {0, 0};

// The I/O cycle in progress: its byte ports in order, and the read bytes the
// model expects.
static std::deque<int> io_lanes;
static bool io_write = false;
static uint32_t io_wdata = 0, io_expect = 0;
static bool io_ack_seen = false;
static uint32_t io_rdata_seen = 0;
// The CPU memory port in the last clock.
static bool cpu_stall_seen = false, cpu_ack_seen = false;
static uint32_t cpu_rdata_seen = 0;

// Runs, for the random phase.
struct Run {
    bool active = false, to_memory = false, autoinit = false, software = false;
    uint64_t stop_at = 0;
    std::vector<uint32_t> lines, fringe;
};
static Run runs[8];
static std::vector<std::pair<std::vector<uint32_t>, uint64_t>> cooling;
static std::set<uint32_t> busy_lines;
static std::vector<uint32_t> checkable;

static void finish_run(int g)
{
    Run &r = runs[g];
    if (!r.active) return;
    r.active = false;
    dev[g].active = false;
    cooling.push_back({r.lines, now + 4000});
}

static void observe()
{
    // A byte access of the I/O cycle.
    if (t->io_step) {
        const int port = t->io_port;
        if (io_lanes.empty()) {
            CHECK(false, "unexpected I/O byte access at %02x", port);
        } else {
            CHECK(port == io_lanes.front(), "I/O byte access at %02x, expected %02x", port, io_lanes.front());
            const int lane = port & 3;
            const uint8_t value = model.access(port, io_write, uint8_t(io_wdata >> (8 * lane)), dreq_now);
            if (!io_write) io_expect = (io_expect & ~(0xffu << (8 * lane))) | uint32_t(value) << (8 * lane);
            io_lanes.pop_front();
        }
    }
    if (t->io_ack) {
        io_ack_seen = true;
        io_rdata_seen = t->io_rdata;
    }
    cpu_stall_seen = t->cpu_stall;
    cpu_ack_seen = t->cpu_ack;
    cpu_rdata_seen = t->cpu_rdata;

    // Transfers.
    const uint8_t dack = t->dack, terminal = t->terminal;
    CHECK(std::popcount(dack) <= 1, "DACK %02x on more than one channel", dack);
    CHECK((terminal & ~dack) == 0, "terminal %02x without DACK %02x", terminal, dack);
    int done = -1;
    if (dack) {
        const int g = std::countr_zero(dack);
        done = g;
        Channel &ch = model.chan(g);
        CHECK(model.allowed(g, dreq_before), "DACK on channel %d, which may not transfer (dreq %02x mode %02x)",
              g, dreq_before, ch.mode << 2);
        const uint32_t a = model.address(g);
        const int kind = ch.mode & 3;
        const bool wide = g >= 4;
        if (kind == 2) {
            const uint16_t want = hole(a) ? (wide ? 0xffff : 0xff) :
                                  wide ? uint16_t(gold(a) | gold(a + 1) << 8) : gold(a);
            const uint16_t got = wide ? t->read_data : t->read_data & 0xff;
            CHECK(got == want, "channel %d read %06x: %04x, expected %04x", g, a, got, want);
        } else if (kind == 1 && !hole(a)) {
            golden[a] = uint8_t(dev[g].data);
            if (wide) golden[a + 1] = uint8_t(dev[g].data >> 8);
        }
        ++per_channel[g];
        terminals += ch.count == 0;
        reloads += ch.count == 0 && (ch.mode & 4);
        decrements += bool(ch.mode & 8);
        blocks += ch.mode >> 4 == 2;
        verifies += kind == 0;
        holes += kind != 0 && hole(a);
        const bool tc = model.transfer(g);
        CHECK(bool(terminal >> g & 1) == tc, "channel %d terminal %d, expected %d", g, terminal >> g & 1, tc);
        ++transfers;
        bytes_moved += kind ? (wide ? 2 : 1) : 0;
        stuck[g / 4] = 0;
        if (tc && !(ch.mode & 4)) finish_run(g);
    }

    // Transfers a real 8237A would make must happen.
    for (int k = 0; k < 2; ++k) {
        bool any = false;
        for (int i = 0; i < 4; ++i) any |= model.allowed(4 * k + i, dreq_now);
        stuck[k] = any ? stuck[k] + 1 : 0;
        if (stuck[k] > 200000) FATAL("controller %d does not transfer", k + 1);
    }

    // The bridge: hold the CPU after its current access, then snoop.
    const bool req = t->dma_snoop_req;
    if (req && snoop_seen) {
        CHECK(t->dma_snoop_addr == snoop_line && bool(t->dma_snoop_write) == snoop_write,
              "line request changed while pending");
    }
    if (req && !snoop_seen) {
        snoop_line = t->dma_snoop_addr;
        snoop_write = t->dma_snoop_write;
    }
    snoop_seen = req;
    switch (hold) {
    case Hold::idle:
        if (req) {
            hold = Hold::wait;
            hold_delay = 2 + int(random_below(chance(5) ? 200 : 30));
            hold_age = 0;
            hold_window = int(random_below(4));
        }
        break;
    case Hold::wait:
        CHECK(req, "snoop request withdrawn before the grant");
        ++hold_age;
        if (!cpu_busy && --hold_delay <= 0) {
            hold = Hold::grant;
            grant_next = true;
            ++snoops;
            line_words = 0;
        }
        break;
    case Hold::grant:
        if (!req) { hold = Hold::release; grant_next = false; hold_delay = 1 + int(random_below(8)); }
        break;
    case Hold::release:
        if (--hold_delay <= 0) hold = Hold::idle;
        break;
    }

    // DMA words on the RAM side.
    CHECK(!t->dma_busy || hold == Hold::grant, "DMA owns the RAM without a snoop grant");
    if (t->dma_busy && t->ram_stb && !t->ram_stall) {
        const uint32_t word = t->ram_addr;
        CHECK(word >> 2 == snoop_line, "DMA word %07x outside the snooped line %05x", word << 2, snoop_line);
        CHECK(bool(t->ram_we) == snoop_write, "DMA word direction differs from the snoop");
        if (t->ram_we) {
            CHECK(t->ram_sel == (t->dma_line_sel >> (4 * (word & 3)) & 0xf), "DMA word byte enables");
            for (int b = 0; b < 4; ++b)
                if (t->ram_sel >> b & 1) {
                    const uint32_t a = (word << 2) + b;
                    const uint8_t v = uint8_t(t->ram_wdata >> (8 * b));
                    CHECK(v == gold(a), "DMA wrote %02x at %06x, expected %02x", v, a, gold(a));
                }
        }
        ++line_words;
        ++words;
    }
    if (t->dma_line_ack) {
        CHECK(hold == Hold::grant, "line ACK without a grant");
        ++line_ops;
        int want = 4;
        if (hole(snoop_line << 4)) {
            want = 0;
        } else if (snoop_write) {
            want = 0;
            for (int w = 0; w < 4; ++w) want += (t->dma_line_sel >> (4 * w) & 0xf) != 0;
            CHECK(t->dma_line_sel != 0, "write back without bytes");
        }
        CHECK(line_words == want, "line %05x took %d RAM words, expected %d", snoop_line, line_words, want);
        CHECK(line_ops == snoops, "%" PRIu64 " line operations for %" PRIu64 " snoops", line_ops, snoops);
        (snoop_write ? line_writes : line_reads)++;
    }

    // Devices: a DACK ends the request; new requests come at random.
    dreq_before = dreq_now;
    for (int g = 0; g < 8; ++g) {
        Device &d = dev[g];
        if (d.ack_age == 2) {
            // A block continues without requests.
            CHECK(g != done || model.chan(g).mode >> 4 == 2, "second DACK on channel %d for one request", g);
            d.ack_age = 0;
        } else if (d.ack_age == 1) {
            d.dreq = false;
            d.ack_age = 2;
            continue;
        }
        if (g == done) {
            if (d.late && !d.hold) d.ack_age = 1;
            else if (!d.hold || chance(25)) d.dreq = false;
            d.data = uint16_t(rng());
        } else if (!d.dreq) {
            d.dreq = d.active && random_below(d.rate) == 0;
        } else if (d.hold && chance(2)) {
            d.dreq = false;
        } else if (!d.active) {
            d.dreq = false;
        }
    }
}

static void clock_edge()
{
    t->ddr_stall = chance(20);
    const bool ack = !ddr_queue.empty() && ddr_queue.front().ready <= now;
    t->ddr_ack = ack;
    t->ddr_ack_id = ack ? ddr_queue.front().id : 0;
    for (int i = 0; i < 4; ++i) t->ddr_rdata[i] = ack ? ddr_queue.front().data[i] : 0xdeadbeef;
    t->clk = 0;
    t->eval();
    observe();
    if (t->ddr_stb && !t->ddr_stall) {
        DdrOp op{};
        op.id = t->ddr_id;
        const uint32_t base = uint32_t(t->ddr_addr) << 4;
        for (int b = 0; b < 16; ++b) {
            if (t->ddr_we && (t->ddr_sel >> b & 1)) ddr[base + b] = uint8_t(t->ddr_wdata[b / 4] >> (8 * (b % 4)));
            op.data[b / 4] |= uint32_t(ddr_peek(base + b)) << (8 * (b % 4));
        }
        op.ready = std::max(now + 8 + random_below(chance(2) ? 150 : 17), ddr_last_ready + 1);
        ddr_last_ready = op.ready;
        ddr_queue.push_back(op);
    }
    if (ack) ddr_queue.pop_front();
    t->clk = 1;
    t->eval();
    ++now;
    // Device and bridge outputs change after the edge.
    dreq_now = 0;
    for (int g = 0; g < 8; ++g) {
        dreq_now |= uint8_t(dev[g].dreq) << g;
        t->device_data[g / 2] = (t->device_data[g / 2] & ~(0xffffu << (16 * (g % 2)))) |
                                uint32_t(dev[g].data) << (16 * (g % 2));
    }
    t->dreq = dreq_now;
    t->dma_snoop_grant = grant_next;
}

static void idle(int n) { for (int i = 0; i < n; ++i) clock_edge(); }

// The CPU starts no bus cycle while the bridge holds it.
static void wait_bus()
{
    for (int n = 0; hold != Hold::idle && !(hold == Hold::wait && hold_age < hold_window); ++n) {
        if (n > 200000) FATAL("bus hold never ends");
        clock_edge();
    }
}

// --- CPU accesses -----------------------------------------------------------

static uint32_t io(bool write, int dword, uint8_t sel, uint32_t wdata = 0)
{
    wait_bus();
    cpu_busy = true;
    io_lanes.clear();
    bool routed = false;
    for (int b = 0; b < 4; ++b)
        if (sel >> b & 1) {
            io_lanes.push_back(dword + b);
            routed |= Model::dma_port(dword + b);
        }
    if (!routed) io_lanes.clear();
    io_write = write;
    io_wdata = wdata;
    io_expect = 0xffffffff;
    io_ack_seen = false;
    // The decoder registers the port a clock before the strobe.
    t->io_addr = dword >> 2;
    t->io_sel = sel;
    clock_edge();
    t->io_cyc = t->io_stb = 1;
    t->io_we = write;
    t->io_wdata = wdata;
    clock_edge();
    t->io_stb = 0;
    for (int n = 0; !io_ack_seen; ++n) {
        if (n > 1000) FATAL("no I/O ACK at %03x sel %x", dword, sel);
        clock_edge();
    }
    t->io_cyc = 0;
    CHECK(io_lanes.empty(), "I/O cycle at %03x sel %x ended with %zu byte accesses missing", dword, sel,
          io_lanes.size());
    if (!write) {
        uint32_t mask = 0;
        for (int b = 0; b < 4; ++b) mask |= sel >> b & 1 ? 0xffu << (8 * b) : 0;
        CHECK((io_rdata_seen & mask) == (io_expect & mask), "I/O read %03x sel %x: %08x, expected %08x", dword, sel,
              io_rdata_seen & mask, io_expect & mask);
    }
    cpu_busy = false;
    return io_rdata_seen;
}
static void out(int port, uint8_t value) { io(true, port & ~3, uint8_t(1 << (port & 3)), uint32_t(value) << (8 * (port & 3))); }
static uint8_t in(int port) { return uint8_t(io(false, port & ~3, uint8_t(1 << (port & 3))) >> (8 * (port & 3))); }

static uint32_t memory(bool write, uint32_t address, uint32_t wdata = 0, uint8_t sel = 0xf)
{
    wait_bus();
    cpu_busy = true;
    t->cpu_cyc = t->cpu_stb = 1;
    t->cpu_we = write;
    t->cpu_addr = address >> 2;
    t->cpu_sel = sel;
    t->cpu_wdata = wdata;
    for (int n = 0;; ++n) {
        clock_edge();
        if (!cpu_stall_seen) break;
        if (n > 100000) FATAL("CPU request never accepted");
    }
    t->cpu_stb = 0;
    for (int n = 0; !cpu_ack_seen; ++n) {
        clock_edge();
        if (n > 100000) FATAL("no CPU ACK at %08x", address);
    }
    const uint32_t data = cpu_rdata_seen;
    t->cpu_cyc = 0;
    if (write) {
        for (int b = 0; b < 4; ++b)
            if (sel >> b & 1) golden[(address & ~3u) + b] = uint8_t(wdata >> (8 * b));
    } else {
        uint32_t want = 0;
        for (int b = 0; b < 4; ++b) want |= uint32_t(gold((address & ~3u) + b)) << (8 * b);
        CHECK(data == want, "CPU read %08x: %08x, expected %08x", address, data, want);
    }
    cpu_busy = false;
    return data;
}

// --- Channel programming ------------------------------------------------------

static int reg_port(int g, int index) { return g < 4 ? index : 0xc0 + 2 * index; }
static int page_port(int g)
{
    static const int ports[8] = {0x87, 0x83, 0x81, 0x82, 0x8f, 0x8b, 0x89, 0x8a};
    return ports[g];
}

struct Program {
    int g;
    int kind;  // 0 verify, 1 to memory, 2 from memory
    int mode;  // 0 demand, 1 single, 2 block
    bool autoinit = false, decrement = false, software = false;
    uint8_t page;
    uint16_t addr, count;
};

static uint8_t mode_byte(const Program &p)
{
    return uint8_t(p.mode << 6 | p.decrement << 5 | p.autoinit << 4 | p.kind << 2 | (p.g & 3));
}

// Programs the channel masked, then unmasks it or requests a block.
static void program(const Program &p)
{
    const int i = p.g & 3;
    out(reg_port(p.g, 10), uint8_t(4 | i));
    out(reg_port(p.g, 12), 0);
    out(reg_port(p.g, 11), mode_byte(p));
    out(reg_port(p.g, 2 * i), uint8_t(p.addr));
    out(reg_port(p.g, 2 * i), uint8_t(p.addr >> 8));
    out(reg_port(p.g, 2 * i + 1), uint8_t(p.count));
    out(reg_port(p.g, 2 * i + 1), uint8_t(p.count >> 8));
    out(page_port(p.g), p.page);
    if (p.software)
        out(reg_port(p.g, 9), uint8_t(4 | i));
    else
        out(reg_port(p.g, 10), uint8_t(i));
}

// The bytes a program touches, in order.
static std::vector<uint32_t> program_bytes(const Program &p)
{
    std::vector<uint32_t> bytes;
    uint16_t a = p.addr;
    for (uint32_t n = 0; n <= p.count; ++n) {
        if (p.g < 4) {
            bytes.push_back(uint32_t(p.page) << 16 | a);
        } else {
            const uint32_t b = uint32_t(p.page & 0xfe) << 16 | uint32_t(a) << 1;
            bytes.push_back(b);
            bytes.push_back(b + 1);
        }
        a = uint16_t(p.decrement ? a - 1 : a + 1);
    }
    return bytes;
}

static uint64_t snoops_now() { return snoops; }

// Waits for a channel to reach terminal count.
static void wait_terminal(int g, uint64_t limit)
{
    const uint64_t start = now;
    while (runs[g].active) {
        if (now - start > limit) FATAL("channel %d did not finish", g);
        clock_edge();
    }
}

// --- Directed tests -----------------------------------------------------------

static void start_device(int g, unsigned rate, bool hold_request = false)
{
    dev[g].active = true;
    dev[g].rate = rate;
    dev[g].hold = hold_request;
    dev[g].late = chance(30);
    dev[g].data = uint16_t(rng());
}

static void begin_run(const Program &p, unsigned rate)
{
    Run &r = runs[p.g];
    r = Run{};
    r.active = true;
    r.to_memory = p.kind == 1;
    r.autoinit = p.autoinit;
    r.software = p.software;
    program(p);
    if (!p.software) start_device(p.g, rate);
}

static void directed()
{
    // A sequential read and a sequential write each take one snoop per line.
    uint64_t before = snoops_now(), reads_before = line_reads;
    begin_run({.g = 1, .kind = 2, .mode = 1, .page = 0x12, .addr = 0x3400, .count = 4095}, 4);
    wait_terminal(1, 2000000);
    idle(1000);
    CHECK(snoops_now() - before == 256 && line_reads - reads_before == 256,
          "4096-byte read on channel 1 took %" PRIu64 " snoops, expected 256", snoops_now() - before);

    before = snoops_now();
    uint64_t writes_before = line_writes, words_before = words;
    begin_run({.g = 5, .kind = 1, .mode = 1, .page = 0x22, .addr = 0x8000, .count = 2047}, 4);
    wait_terminal(5, 2000000);
    idle(1000);
    CHECK(snoops_now() - before == 256 && line_writes - writes_before == 256 && words - words_before == 1024,
          "4096-byte write on channel 5 took %" PRIu64 " snoops and %" PRIu64 " words, expected 256 and 1024",
          snoops_now() - before, words - words_before);

    // Terminal count writes the last line back at once.
    begin_run({.g = 6, .kind = 1, .mode = 1, .page = 0x24, .addr = 0x0000, .count = 5}, 2);
    wait_terminal(6, 100000);
    idle(30);
    memory(false, 0x240008);

    // Reprogramming a channel drops its fetched line, and another channel of
    // the same controller does not use it.
    for (int g : {1, 2}) {
        begin_run({.g = 1, .kind = 2, .mode = 1, .page = 0x0d, .addr = 0x5000, .count = 3}, 2);
        wait_terminal(1, 100000);
        for (int w = 0; w < 4; ++w) memory(true, 0x0d5000 + 4 * w, uint32_t(rng()));
        begin_run({.g = g, .kind = 2, .mode = 1, .page = 0x0d, .addr = 0x5000, .count = 15}, 2);
        wait_terminal(g, 100000);
    }

    // A byte and a word channel at once, one reading and one writing, with
    // an unaligned start.
    before = snoops_now();
    begin_run({.g = 3, .kind = 1, .mode = 0, .page = 0x31, .addr = 0x0007, .count = 999}, 3);
    begin_run({.g = 6, .kind = 2, .mode = 1, .page = 0x45, .addr = 0x1003, .count = 499}, 3);
    wait_terminal(3, 2000000);
    wait_terminal(6, 2000000);
    idle(1000);
    // Bytes 0x07..0x3ee span 63 lines; words 0x1003..0x11f6 span bytes
    // 0x2006..0x23ed, 63 lines.
    CHECK(snoops_now() - before == 126, "concurrent transfers took %" PRIu64 " snoops, expected 126",
          snoops_now() - before);

    // A program polling the count of a slow transfer finds each byte in
    // memory as soon as it reads the count.
    begin_run({.g = 0, .kind = 1, .mode = 1, .page = 0x05, .addr = 0x0100, .count = 39}, 1);
    dev[0].active = false;
    for (int n = 0; n < 40; ++n) {
        dev[0].active = true;
        while (model.chan(0).count == uint16_t(39 - n)) clock_edge();
        dev[0].active = false;
        idle(int(random_below(50)));
        out(0x0c, 0);
        in(0x01);
        in(0x01);
        memory(false, 0x050100 + n);
    }
    // An idle line is written back after a few microseconds.
    begin_run({.g = 2, .kind = 1, .mode = 1, .page = 0x06, .addr = 0x0200, .count = 9}, 1);
    dev[2].active = false;
    for (int n = 0; n < 10; ++n) {
        dev[2].active = true;
        while (model.chan(2).count == uint16_t(9 - n)) clock_edge();
        dev[2].active = false;
        idle(700);
        memory(false, 0x060200 + n);
    }
    // A demand-mode device that holds its request, and a software-requested
    // block.
    begin_run({.g = 7, .kind = 2, .mode = 0, .page = 0x71, .addr = 0xff00, .count = 700}, 2);
    dev[7].hold = true;
    begin_run({.g = 0, .kind = 1, .mode = 2, .software = true, .page = 0x09, .addr = 0xfff0, .count = 300}, 1);
    wait_terminal(7, 2000000);
    wait_terminal(0, 2000000);
    idle(1000);
}

// --- Random runs ----------------------------------------------------------------

static bool lines_free(const std::vector<uint32_t> &lines)
{
    for (uint32_t l : lines)
        if (busy_lines.count(l)) return false;
    return true;
}

static void update_busy()
{
    busy_lines.clear();
    for (auto &r : runs)
        if (r.active) busy_lines.insert(r.lines.begin(), r.lines.end());
    std::vector<std::pair<std::vector<uint32_t>, uint64_t>> still;
    for (auto &c : cooling) {
        if (c.second > now) {
            busy_lines.insert(c.first.begin(), c.first.end());
            still.push_back(c);
        } else {
            for (uint32_t l : c.first)
                if (!hole(l << 4)) checkable.push_back(l);
        }
    }
    cooling.swap(still);
}

static bool start_random_run(int g)
{
    Program p{.g = g, .kind = 0, .mode = 0, .page = 0, .addr = 0, .count = 0};
    p.kind = chance(5) ? 0 : chance(50) ? 1 : 2;
    p.mode = int(random_below(3));
    p.autoinit = chance(30);
    p.decrement = chance(25);
    p.software = p.mode == 2 && chance(30);
    p.count = uint16_t(chance(10) ? random_below(6000) : chance(30) ? random_below(16) : random_below(400));
    // Mostly near page ends, so that addresses wrap and lines are shared at
    // the edges.
    for (int attempt = 0; attempt < 20; ++attempt) {
        p.page = uint8_t(chance(4) ? 0x0a + random_below(2) : random_below(256));
        if (g >= 4 && chance(50)) p.page |= 1;
        p.addr = uint16_t(chance(30) ? 0x10000 - random_below(64) : chance(10) ? random_below(64) : rng());
        const auto bytes = program_bytes(p);
        std::set<uint32_t> lines, touched(bytes.begin(), bytes.end());
        for (uint32_t b : bytes) lines.insert(b >> 4);
        std::vector<uint32_t> line_list(lines.begin(), lines.end());
        if (!lines_free(line_list)) continue;
        Run &r = runs[g];
        r = Run{};
        r.lines = line_list;
        for (uint32_t l : line_list)
            for (uint32_t b = l << 4; b < (l << 4) + 16; ++b)
                if (!touched.count(b) && !hole(b)) r.fringe.push_back(b);
        busy_lines.insert(line_list.begin(), line_list.end());
        // Fresh data in memory to read, some of it through the CPU and its
        // cache.
        if (p.kind == 2 && !hole(bytes[0]))
            for (int n = int(random_below(8)); n > 0; --n) {
                const uint32_t b = bytes[random_below(unsigned(bytes.size()))];
                memory(true, b & ~3u, uint32_t(rng()), uint8_t(1 + random_below(15)));
            }
        r.active = true;
        r.to_memory = p.kind == 1;
        r.autoinit = p.autoinit;
        r.software = p.software;
        r.stop_at = now + 2000 + random_below(p.autoinit ? 300000 : 3000000);
        program(p);
        if (!p.software) {
            start_device(g, chance(20) ? 1 + random_below(4) : 2 + random_below(200), p.mode == 0 && chance(40));
        }
        return true;
    }
    return false;
}

static const int channels[7] = {0, 1, 2, 3, 5, 6, 7};

static void random_runs(int count)
{
    int started = 0;
    while (started < count || std::any_of(std::begin(runs), std::end(runs), [](const Run &r) { return r.active; })) {
        update_busy();
        int active = 0;
        for (auto &r : runs) active += r.active;
        if (started < count && active < 4 && chance(30)) {
            const int g = channels[random_below(7)];
            if (!runs[g].active && start_random_run(g)) ++started;
        }
        // Stop runs that would not end alone.
        for (int g = 0; g < 8; ++g) {
            Run &r = runs[g];
            if (r.active && now > r.stop_at) {
                out(reg_port(g, 10), uint8_t(4 | (g & 3)));
                if (r.software) out(reg_port(g, 9), uint8_t(g & 3));
                finish_run(g);
            }
        }
        // What the CPU does meanwhile.
        const unsigned action = random_below(100);
        if (action < 25) {
            idle(int(random_below(400)));
        } else if (action < 40) {
            // Poll an active channel's address or count, or the status.
            const int g = channels[random_below(7)];
            const int i = g & 3;
            if (chance(70)) {
                out(reg_port(g, 12), 0);
                const int index = 2 * i + int(random_below(2));
                in(reg_port(g, index));
                in(reg_port(g, index));
            } else {
                in(reg_port(g, 8));
            }
        } else if (action < 60) {
            // Memory the DMA cannot reach.
            const uint32_t a = 0x1000000 + uint32_t(random_below(0x2000)) * 4;
            if (chance(50))
                memory(true, a, uint32_t(rng()), uint8_t(1 + random_below(15)));
            else
                memory(false, a);
        } else if (action < 75) {
            // Bytes next to an active transfer, in its first or last line.
            const int g = channels[random_below(7)];
            if (runs[g].active && !runs[g].fringe.empty()) {
                const uint32_t b = runs[g].fringe[random_below(unsigned(runs[g].fringe.size()))];
                memory(true, b & ~3u, uint32_t(rng()) << (8 * (b & 3)), uint8_t(1 << (b & 3)));
            }
        } else if (action < 90) {
            // Lines of finished transfers.
            if (!checkable.empty()) {
                const uint32_t l = checkable[random_below(unsigned(checkable.size()))];
                if (!busy_lines.count(l)) memory(false, (l << 4) + 4 * random_below(4));
            }
        } else {
            // Page and mask reads, which change nothing.
            if (chance(50))
                in(page_port(channels[random_below(7)]));
            else
                in(chance(50) ? 0x0f : 0xde);
        }
    }
    idle(2000);
}

// --- Register fuzz ----------------------------------------------------------

static void fuzz(int accesses)
{
    // The byte controller's transfers stay below 8 MiB and the word
    // controller's above, so that the line buffers never share a line.
    for (int g = 0; g < 8; ++g) start_device(g, 1 + random_below(100), chance(30));
    for (int n = 0; n < accesses; ++n) {
        int dword;
        const unsigned r = random_below(100);
        if (r < 45) dword = int(random_below(4)) * 4;
        else if (r < 60) dword = 0x80 + int(random_below(4)) * 4;
        else dword = 0xc0 + int(random_below(8)) * 4;
        uint8_t sel = uint8_t(chance(80) ? 1 << random_below(4) : 1 + random_below(15));
        uint32_t value = uint32_t(rng());
        const bool write = chance(55);
        for (int b = 0; b < 4; ++b) {
            const int port = dword + b;
            uint8_t v = uint8_t(value >> (8 * b));
            const int g = Model::page_channel(port);
            if (g >= 0) v = g < 4 ? v & 0x7f : v | 0x80;
            // Mostly writes that keep transfers going.
            if ((port == 0x0d || port == 0xda) && chance(80)) sel &= uint8_t(~(1 << b));
            if ((port == 0x08 || port == 0xd0) && chance(70)) v &= 0xfb;
            value = (value & ~(0xffu << (8 * b))) | uint32_t(v) << (8 * b);
        }
        if (sel == 0) continue;
        io(write, dword, sel, value);
        if (chance(30)) idle(int(random_below(300)));
        if (chance(5)) {
            const uint32_t a = 0x1000000 + uint32_t(random_below(0x2000)) * 4;
            memory(chance(50), a, uint32_t(rng()));
        }
    }
    for (int g = 0; g < 8; ++g) dev[g].active = false;
    // Stop every channel and let the buffers drain.
    out(0x0d, 0);
    out(0xda, 0);
    idle(3000);
}

// Every byte the CPU or the DMA wrote, read back through the CPU.
static void check_memory()
{
    std::set<uint32_t> words_written;
    for (auto &[a, v] : golden)
        if (!hole(a)) words_written.insert(a & ~3u);
    for (uint32_t w : words_written) memory(false, w);
    std::printf("checked %zu memory words\n", words_written.size());
}

int main(int argc, char **argv)
{
    const uint64_t seed = argc > 1 ? std::strtoull(argv[1], nullptr, 0) : 1;
    const int run_count = argc > 2 ? std::atoi(argv[2]) : 300;
    const int fuzz_count = argc > 3 ? std::atoi(argv[3]) : 20000;
    rng.seed(seed);
    t = new Vdma_tb;
    t->reset = 1;
    idle(4);
    t->reset = 0;
    idle(4);

    directed();
    const uint64_t directed_end = now;
    random_runs(run_count);
    const uint64_t runs_end = now;
    const uint64_t snoops_runs = snoops, bytes_runs = bytes_moved;
    fuzz(fuzz_count);
    check_memory();

    std::printf("seed %" PRIu64 ": %" PRIu64 " clocks (directed %" PRIu64 ", runs %" PRIu64 "), %" PRIu64
                " transfers, %" PRIu64 " bytes, %" PRIu64 " snoops (%" PRIu64 " reads, %" PRIu64 " writes), "
                "%.1f bytes per snoop before the fuzz\n",
                seed, now, directed_end, runs_end - directed_end, transfers, bytes_moved, snoops, line_reads,
                line_writes, double(bytes_runs) / double(snoops_runs));
    std::printf("transfers per channel %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " - %" PRIu64 " %" PRIu64
                " %" PRIu64 "; %" PRIu64 " terminal counts, %" PRIu64 " auto-init, %" PRIu64 " decrementing, %" PRIu64
                " in block mode, %" PRIu64 " verify, %" PRIu64 " outside RAM\n",
                per_channel[0], per_channel[1], per_channel[2], per_channel[3], per_channel[5], per_channel[6],
                per_channel[7], terminals, reloads, decrements, blocks, verifies, holes);
    t->final();
    delete t;
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
