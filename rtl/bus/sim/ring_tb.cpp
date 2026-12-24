// Tests that the ViRGE's command ring reaches DDR3 before the core reads it.
//
// A model of the 486's pins runs a random program of loads and stores from a
// write-back L1 with a write buffer, and mixes in register writes that make
// the core's side ask for a sync, as virge_cmd_dma does. After each
// ring_synced, the ring is read through the video port: every dword must have
// the value it had at the register write in program order, or a later one.
// Loads are checked against the program's own memory at the same time.
//
// Usage: Vring_tb [seed [rings]]
#include "Vring_tb.h"
#include <algorithm>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <random>
#include <unordered_map>
#include <unordered_set>
#include <vector>

static Vring_tb t;
static uint64_t now = 0;
static std::mt19937_64 rng(1);
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)
static bool chance(int percent) { return int(rng() % 100) < percent; }
static uint32_t below(uint32_t n) { return uint32_t(rng() % n); }

// ---- Memory: the program's view with its history, and the controller's ----

static uint32_t initial(uint32_t a) { return (a >> 2) * 0x9e3779b1u ^ 0x5bd1e995u; }
struct Version { uint64_t order; uint32_t value; };
static std::unordered_map<uint32_t, std::vector<Version>> history;
static std::unordered_map<uint32_t, uint32_t> ddr;
static uint64_t program_order = 0;

static uint32_t golden(uint32_t a)
{
    auto it = history.find(a);
    return it == history.end() ? initial(a) : it->second.back().value;
}
static uint32_t in_ddr(uint32_t a)
{
    auto it = ddr.find(a);
    return it == ddr.end() ? initial(a) : it->second;
}
// Whether the dword had this value at the snapshot or at any time since.
static bool current_since(uint32_t a, uint32_t value, uint64_t snapshot)
{
    auto it = history.find(a);
    if (it == history.end()) return value == initial(a);
    for (auto v = it->second.rbegin(); v != it->second.rend(); ++v) {
        if (v->value == value) return true;
        if (v->order <= snapshot) return false;
    }
    return value == initial(a);
}
static uint32_t merge(uint32_t old, uint32_t value, unsigned be)
{
    uint32_t mask = 0;
    for (int b = 0; b < 4; ++b) if (be >> b & 1) mask |= 0xffu << (8 * b);
    return (old & ~mask) | (value & mask);
}

// The low 224 MiB without the VGA window, and the BIOS alias at the top,
// which the ring may not use.
static bool ring_in_memory(uint32_t base) { return base < 0x0e000000 && (base >> 17) != 5; }

struct Ring { uint32_t base = 0; bool big = false; uint32_t size() const { return big ? 0x10000 : 0x1000; }
    bool has(uint32_t a) const { return a - base < size(); } };

// ---- The core's side: its registers and its reads ----

struct Request { Ring ring; uint64_t snapshot; };
static std::deque<Request> register_writes;     // on their way through the bus
static struct {
    Ring ring;
    uint64_t snapshot = 0, started = 0;
    bool stale = false, again = false, valid = false;
    int syncs = 0, faults = 0;
    std::unordered_set<uint32_t> seen;          // lines written since the last check
    Ring checked;
    bool whole = true;
    uint64_t slowest_first[2] = {}, slowest_next = 0, total_next = 0;
    int nexts = 0;
} core;
struct Read { uint32_t addr; bool check; uint64_t snapshot; };
static std::deque<Read> to_read, reading;
static int ring_reads = 0;                      // not checked yet
static int device_wait = -1;

// ---- The 486 ----

enum LineState { SHARED, EXCLUSIVE, MODIFIED };
struct Line { LineState state; uint32_t data[4]; };
struct Access { bool device; uint32_t addr, value; unsigned be; Request request; };
enum Kind { NONE, FILL, READ, STORE, EVICT, SNOOPED };
static struct {
    std::map<uint32_t, Line> l1;                // by line address
    unsigned sets = 64;
    std::deque<Access> writes;                  // the four write buffers
    // The bus unit.
    Kind kind = NONE;
    bool data_phase = false, burst = false, shared = false;
    int beat = 0;
    uint32_t addr = 0;
    uint32_t line[4];
    unsigned be = 0xf;
    uint64_t began = 0;
    // A snoop that hit a modified line.
    bool hit_modified = false, snoop_invalidates = false;
    int hitm_delay = 0;
    uint32_t snoop_line = 0;
    Line snooped;
    int hold_delay = 0;
    // The load that the program waits for.
    bool loading = false, uncached = false;
    uint32_t load_addr = 0;
    // The program.
    int think = 0;
    bool store_only = false;
    bool halts = false;                         // after a register write
    uint32_t hot = 0;
    bool promote = false;
    uint64_t loads = 0, stores = 0, snoop_hits = 0, fills = 0;
} cpu;
static Ring area;                               // what the program works on
static uint32_t other_area;
static uint64_t guarded_since = UINT64_MAX;     // the ring is write-through, for sure
static Ring guarded;

static Line *cached(uint32_t a)
{
    auto it = cpu.l1.find(a & ~15u);
    return it == cpu.l1.end() ? nullptr : &it->second;
}
static uint32_t victim(uint32_t a)
{
    std::vector<uint32_t> ways;
    for (auto &[line, unused] : cpu.l1)
        if ((line >> 4) % cpu.sets == (a >> 4) % cpu.sets) ways.push_back(line);
    return ways.size() < 4 ? 1 : ways[(a >> 8) % 4];
}

static void do_store(uint32_t a, uint32_t value, unsigned be)
{
    ++program_order;
    ++cpu.stores;
    const uint32_t merged = merge(golden(a), value, be);
    history[a].push_back({program_order, merged});
    core.seen.insert(a & ~15u);
    Line *line = cached(a);
    if (line) line->data[(a >> 2) & 3] = merged;
    if (line && line->state != SHARED) line->state = MODIFIED;
    else cpu.writes.push_back({false, a, value, be, {}});
}

static uint32_t pick_address()
{
    const int r = below(100);
    uint32_t a;
    if (r < 25) a = area.base + (cpu.hot + below(64)) % area.size();
    else if (r < 60) a = area.base + (cpu.hot + below(2048)) % area.size();
    else if (r < 70) a = area.base + below(area.size());
    else if (r < 75) a = area.base - 1 - below(64);         // just outside
    else if (r < 80) a = area.base + area.size() + below(64);
    else a = other_area + below(4096);
    if (!ring_in_memory(a)) a = other_area;
    return a & ~3u;
}

static std::deque<Ring> register_program;       // the next instructions, if any
static void request_sync(const Ring &ring) { register_program.push_back(ring); }

// One CPU clock of the program. Hits go on while the bus is held.
static void run_program()
{
    if (cpu.think) { --cpu.think; return; }
    if (cpu.halts && register_program.empty()) return;
    if (cpu.loading || cpu.writes.size() >= 4) return;
    if (!register_program.empty()) {
        ++program_order;
        cpu.writes.push_back({true, 0xe0008594, 0, 0xf, {register_program.front(), program_order}});
        register_program.pop_front();
        return;
    }
    if (!cpu.store_only && chance(20)) { cpu.think = below(chance(5) ? 200 : 6); return; }
    const uint32_t a = cpu.store_only ? area.base + (cpu.hot & 0xff0) + 4 * below(4) : pick_address();
    if (cpu.hit_modified && cpu.snoop_line == (a & ~15u)) return;   // until it is written back
    if (cpu.store_only || chance(60)) {
        static const unsigned enables[] = {15, 15, 15, 15, 3, 12, 1, 2, 4, 8, 6};
        do_store(a, uint32_t(rng()), enables[below(11)]);
        return;
    }
    if (Line *line = cached(a)) {
        ++cpu.loads;
        CHECK(line->data[(a >> 2) & 3] == golden(a), "L1 has %08x at %08x, expected %08x",
              line->data[(a >> 2) & 3], a, golden(a));
        return;
    }
    cpu.loading = true;
    cpu.uncached = chance(5);
    cpu.load_addr = a;
}

static void drive_beat()
{
    const bool write = cpu.kind == STORE || cpu.kind == EVICT || cpu.kind == SNOOPED;
    if (cpu.burst) t.cpu_addr = (cpu.addr ^ uint32_t(cpu.beat << 2)) >> 2;
    t.cpu_blast_n = cpu.burst && cpu.beat != 3;
    t.cpu_data_in = write ? (cpu.burst ? cpu.line[((cpu.addr >> 2) ^ cpu.beat) & 3] : cpu.line[0]) : uint32_t(rng());
}

static void begin(Kind kind, uint32_t a, bool mem, bool write, bool burst, unsigned be)
{
    cpu.kind = kind;
    cpu.addr = a;
    cpu.burst = burst;
    cpu.beat = 0;
    cpu.data_phase = false;
    cpu.began = now;
    t.cpu_ads_n = 0;
    t.cpu_addr = a >> 2;
    t.cpu_be_n = ~be & 0xf;
    t.cpu_mem = mem;
    t.cpu_dc = 1;
    t.cpu_write = write;
    t.cpu_cache_n = !burst;
    t.cpu_blast_n = 1;
    t.cpu_data_in = uint32_t(rng());
}

// What the pins said at the CPU's clock edge.
struct Pins { bool rdy, brdy, hold, eads, inv, writeback; uint32_t snoop, data; };

static void finish_cycle(const Pins &pins)
{
    switch (cpu.kind) {
    case FILL: {
        ++cpu.fills;
        Line line;
        // A program that writes back only what it may.
        line.state = cpu.shared ? SHARED : EXCLUSIVE;
        for (int i = 0; i < 4; ++i) {
            line.data[i] = cpu.line[i];
            const uint32_t a = (cpu.addr & ~15u) + 4 * i;
            CHECK(line.data[i] == golden(a), "fill has %08x at %08x, expected %08x", line.data[i], a, golden(a));
        }
        if (cpu.began > guarded_since)
            CHECK(cpu.shared == guarded.has(cpu.addr), "%08x filled as %s", cpu.addr, cpu.shared ? "shared" : "exclusive");
        cpu.l1[cpu.addr & ~15u] = line;
        cpu.loading = false;
        ++cpu.loads;
        break;
    }
    case READ:
        CHECK(cpu.line[0] == golden(cpu.addr), "read %08x at %08x, expected %08x", cpu.line[0], cpu.addr, golden(cpu.addr));
        cpu.loading = false;
        ++cpu.loads;
        break;
    case STORE: {
        const Access done = cpu.writes.front();
        cpu.writes.pop_front();
        // Some parts make a shared line exclusive when WB/WT# allows it.
        Line *line = done.device ? nullptr : cached(done.addr);
        const bool more = std::any_of(cpu.writes.begin(), cpu.writes.end(), [&](const Access &w) {
            return !w.device && (w.addr & ~15u) == (done.addr & ~15u); });
        if (cpu.promote && line && line->state == SHARED && pins.writeback && !more) line->state = EXCLUSIVE;
        break;
    }
    case EVICT:
        cpu.l1.erase(cpu.addr & ~15u);
        break;
    case SNOOPED:
        cpu.hit_modified = false;
        t.cpu_hitm_n = 1;
        if (!cpu.snoop_invalidates) {
            cpu.l1[cpu.snoop_line] = cpu.snooped;
            cpu.l1[cpu.snoop_line].state = SHARED;
        }
        break;
    case NONE: break;
    }
    cpu.kind = NONE;
}

// The next bus cycle, if one waits.
static void next_cycle()
{
    if (cpu.hit_modified) {
        std::copy(cpu.snooped.data, cpu.snooped.data + 4, cpu.line);
        begin(SNOOPED, cpu.snoop_line, true, true, true, 0xf);
    } else if (!cpu.writes.empty()) {
        const Access &w = cpu.writes.front();
        cpu.line[0] = w.value;
        if (w.device) register_writes.push_back(w.request);
        begin(STORE, w.addr, true, true, false, w.be);
    } else if (cpu.loading && cpu.uncached) {
        begin(READ, cpu.load_addr, true, false, false, 0xf);
    } else if (cpu.loading) {
        const uint32_t old = victim(cpu.load_addr);
        if (Line *line = old == 1 ? nullptr : cached(old)) {
            if (line->state == MODIFIED) {
                std::copy(line->data, line->data + 4, cpu.line);
                begin(EVICT, old, true, true, true, 0xf);
                return;
            }
            cpu.l1.erase(old);
        }
        begin(FILL, cpu.load_addr, true, false, true, 0xf);
    }
}

static void cpu_edge(const Pins &pins)
{
    if (cpu.hitm_delay && !--cpu.hitm_delay) t.cpu_hitm_n = 0;
    if (cpu.kind != NONE) {
        CHECK(!pins.eads, "EADS# during a bus cycle");
        if (!cpu.data_phase) {
            CHECK(!pins.rdy && !pins.brdy, "ready with ADS#");
            cpu.data_phase = true;
            t.cpu_ads_n = 1;
            drive_beat();
        } else if (pins.rdy || pins.brdy) {
            CHECK(pins.brdy == cpu.burst, "the wrong ready");
            const int word = cpu.burst ? ((cpu.addr >> 2) ^ cpu.beat) & 3 : 0;
            if (cpu.kind == FILL || cpu.kind == READ) cpu.line[word] = pins.data;
            if (cpu.beat == 0) cpu.shared = !pins.writeback;
            if (cpu.burst && cpu.beat != 3) {
                ++cpu.beat;
                drive_beat();
            } else {
                finish_cycle(pins);
                t.cpu_blast_n = 1;
            }
        }
    } else {
        CHECK(!pins.rdy && !pins.brdy, "ready without a cycle");
    }

    if (pins.eads) {
        CHECK(t.cpu_hlda, "EADS# without HLDA");
        const uint32_t a = pins.snoop;
        if (Line *line = cached(a)) {
            if (line->state == MODIFIED) {
                ++cpu.snoop_hits;
                cpu.hit_modified = true;
                cpu.snoop_line = a;
                cpu.snoop_invalidates = pins.inv;
                cpu.snooped = *line;
                cpu.hitm_delay = 1;
                cpu.l1.erase(a);
            } else if (pins.inv) {
                cpu.l1.erase(a);
            } else {
                line->state = SHARED;
            }
        }
    }

    run_program();

    if (cpu.kind == NONE) {
        if (t.cpu_hlda) {
            if (!pins.hold) {
                t.cpu_hlda = 0;
                if (chance(50)) next_cycle();
            }
        } else if (pins.hold) {
            if (cpu.hold_delay) --cpu.hold_delay;
            else { t.cpu_hlda = 1; cpu.hold_delay = below(3); }
        } else if (cpu.hit_modified || chance(90)) {
            next_cycle();
        }
        // Nothing drives the address between cycles.
        if (cpu.kind == NONE) {
            t.cpu_addr = uint32_t(rng());
            t.cpu_mem = rng() & 1;
            t.cpu_write = rng() & 1;
            t.cpu_be_n = rng() & 15;
            t.cpu_cache_n = rng() & 1;
        }
    }
}

// ---- One fabric clock ----

struct Op { uint64_t ready; unsigned aux; uint32_t data[4]; };
static std::deque<Op> queue;
static uint64_t last_ready = 0;
static int stall_percent = 20, min_latency = 12, max_latency = 24, video_percent = 10, dma_percent = 3;

static void check_lines()
{
    for (auto &[a, line] : cpu.l1)
        if (guarded.has(a)) CHECK(line.state == SHARED, "the L1 holds %08x of the ring as %s", a,
                                  line.state == MODIFIED ? "modified" : "exclusive");
}

static void queue_ring_reads()
{
    const bool all = core.whole || core.checked.base != core.ring.base || core.checked.big != core.ring.big;
    std::vector<uint32_t> lines;
    if (all) {
        for (uint32_t a = 0; a < core.ring.size(); a += 16) lines.push_back(core.ring.base + a);
    } else {
        for (uint32_t a : core.seen) if (core.ring.has(a)) lines.push_back(a);
        std::sort(lines.begin(), lines.end());
        for (int i = 0; i < 32; ++i) lines.push_back(core.ring.base + (below(core.ring.size()) & ~15u));
    }
    std::shuffle(lines.begin(), lines.end(), rng);
    for (uint32_t a : lines) to_read.push_back({a, true, core.snapshot});
    ring_reads += int(lines.size());
    core.seen.clear();
    core.checked = core.ring;
    core.whole = false;
}

static void clock_edge()
{
    static int phase = 0;
    t.sample_bus = phase == 0;
    t.complete_reply = phase == 1;
    t.launch_reply = phase == 2;
    t.ctl_stall = chance(stall_percent);
    const bool ack = !queue.empty() && queue.front().ready <= now;
    t.ctl_ack = ack;
    t.ctl_ack_aux = ack ? queue.front().aux : below(16);
    for (int i = 0; i < 4; ++i) t.ctl_rdata[i] = ack ? queue.front().data[i] : 0xdeadbeef;
    t.device_stall = chance(20);
    t.device_ack = device_wait == 0;
    t.clk = 0;
    t.eval();

    const Pins pins{!t.cpu_rdy_n, !t.cpu_brdy_n, bool(t.cpu_hold), !t.cpu_eads_n, bool(t.cpu_inv), bool(t.cpu_wb_wt),
                    uint32_t(t.cpu_snoop_addr) << 4, t.cpu_data_out};
    const bool register_write = t.device_cyc && t.device_stb && !t.device_stall;
    if (register_write) CHECK(t.device_we, "a read of the device");
    const bool synced = t.ring_synced, fault = t.ring_fault;
    const bool read_taken = t.video_stb && !t.video_stall, read_done = t.video_ack, dma_done = t.dma_ack;

    if (t.ctl_stb && !t.ctl_stall) {
        Op op{};
        op.aux = t.ctl_aux;
        for (int i = 0; i < 4; ++i) {
            const uint32_t a = (uint32_t(t.ctl_addr) << 4) + 4 * i;
            const unsigned be = t.ctl_sel >> (4 * i) & 15;
            if (t.ctl_we && be) ddr[a] = merge(in_ddr(a), t.ctl_wdata[i], be);
            op.data[i] = in_ddr(a);
        }
        op.ready = std::max(now + min_latency + below(max_latency - min_latency + 1), last_ready + 1);
        last_ready = op.ready;
        queue.push_back(op);
    }

    if (read_done) {
        CHECK(!reading.empty(), "video_ack without a read");
        if (!reading.empty()) {
            const Read r = reading.front();
            reading.pop_front();
            ring_reads -= r.check;
            if (r.check) for (int i = 0; i < 4; ++i)
                CHECK(current_since(r.addr + 4 * i, t.ctl_rdata[i], r.snapshot), "the core read %08x at %08x, now %08x",
                      uint32_t(t.ctl_rdata[i]), r.addr + 4 * i, golden(r.addr + 4 * i));
        }
    }
    if (ack) queue.pop_front();

    t.clk = 1;
    t.eval();
    ++now;

    // The core.
    if (device_wait >= 0) --device_wait;
    if (synced) {
        CHECK(t.ring_sync, "ring_synced without a request");
        t.ring_sync = 0;
        if (core.stale) {
            core.again = true;
        } else {
            const uint64_t took = now - core.started;
            ++core.syncs;
            const bool same = guarded_since != UINT64_MAX && guarded.base == core.ring.base && guarded.big == core.ring.big;
            CHECK(fault == !ring_in_memory(core.ring.base), "ring_fault %d for %08x", int(fault), core.ring.base);
            if (fault) {
                ++core.faults;
            } else {
                if (same) {
                    core.slowest_next = std::max(core.slowest_next, took);
                    core.total_next += took;
                    ++core.nexts;
                    // With nothing in the way, two stores and their replies.
                    const bool quiet = stall_percent == 0 && video_percent == 0 && dma_percent == 0;
                    const uint64_t limit = quiet ? 2 * max_latency + 20 : 2000;
                    CHECK(took < limit, "a repeated sync took %" PRIu64 " clocks, not %" PRIu64, took, limit);
                } else {
                    uint64_t &slowest = core.slowest_first[core.ring.big];
                    slowest = std::max(slowest, took);
                }
                guarded = core.ring;
                guarded_since = now;
                check_lines();
                queue_ring_reads();
            }
        }
    } else if (!t.ring_sync && core.again) {
        core.again = core.stale = false;
        t.ring_sync = 1;
        core.started = now;
    }
    if (register_write) {
        CHECK(!register_writes.empty(), "a device write from nowhere");
        if (!register_writes.empty()) {
            const Request r = register_writes.front();
            register_writes.pop_front();
            if (t.ring_sync) core.stale = true;
            else core.again = true;
            core.ring = r.ring;
            core.snapshot = r.snapshot;
            t.ring_base = r.ring.base >> 12;
            t.ring_64k = r.ring.big;
            if (r.ring.base != guarded.base || r.ring.big != guarded.big) guarded_since = UINT64_MAX;
        }
        device_wait = below(4);
    }

    // Reads by the core, and other traffic on the same port.
    if (read_taken) { reading.push_back(to_read.front()); to_read.pop_front(); }
    if (!t.video_stb || read_taken) {
        if (to_read.empty() && chance(video_percent)) to_read.push_front({below(0x0e000000) & ~15u, false, 0});
        t.video_stb = !to_read.empty() && chance(80);
        if (t.video_stb) t.video_addr = to_read.front().addr >> 4;
    }
    if (t.dma_req) {
        if (dma_done) t.dma_req = 0;
    } else if (chance(dma_percent)) {
        t.dma_req = 1;
        t.dma_addr = pick_address() >> 4;
    }

    if (phase == 0) cpu_edge(pins);
    // Neither the bus nor a request to hold it may hang.
    static uint64_t quiet = 0;
    if (cpu.kind == NONE && !pins.hold) quiet = now;
    if (cpu.kind != NONE && cpu.began > quiet) quiet = cpu.began;
    if (now - quiet > 20000) {
        CHECK(false, "the bus hangs: cycle %d at %08x, beat %d, HOLD %d, HLDA %d, HITM# %d", int(cpu.kind), cpu.addr,
              cpu.beat, int(pins.hold), int(t.cpu_hlda), int(t.cpu_hitm_n));
        std::exit(1);
    }
    phase = (phase + 1) % 3;
    if (errors >= 20) { std::printf("Giving up\n"); std::exit(1); }
}

static bool core_idle() { return register_writes.empty() && !t.ring_sync && !core.again && ring_reads == 0; }
static void run(int clocks) { while (clocks--) clock_edge(); }
static void sync_and_check(const Ring &ring)
{
    request_sync(ring);
    for (int n = 0;; ++n) {
        clock_edge();
        const bool waits = std::any_of(cpu.writes.begin(), cpu.writes.end(), [](const Access &w) { return w.device; });
        if (register_program.empty() && !waits && core_idle()) break;
        if (n > 2000000) { CHECK(false, "the ring never came into step"); std::exit(1); }
    }
}

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    const int seed = argc > 1 ? std::atoi(argv[1]) : 1, rings = argc > 2 ? std::atoi(argv[2]) : 40;
    rng.seed(seed);
    t.reset = 1;
    t.cpu_ads_n = t.cpu_blast_n = t.cpu_cache_n = t.cpu_hitm_n = 1;
    t.cpu_dc = 1;
    // The program waits until the RAM cache has cleared its tags.
    cpu.think = 400;
    area = {0x00180000, false};
    other_area = 0x00240000;
    run(9);
    t.reset = 0;
    run(600);

    static const uint32_t places[] = {0x00100000, 0x00180000, 0x00190000, 0x00080000, 0x000c0000, 0x0dff0000, 0x01230000};
    static const uint32_t outside[] = {0x000a0000, 0x000b0000, 0x0e000000, 0x0fff0000, 0x10000000, 0xe0000000, 0xffff0000};
    for (int n = 0; n < rings; ++n) {
        stall_percent = below(4) * 20;
        max_latency = min_latency + below(40);
        video_percent = below(3) * 30;
        dma_percent = below(3) * 3;
        if (n % 8 == 0) stall_percent = video_percent = dma_percent = 0;
        cpu.sets = 4u << (2 * below(4));        // up to 256, as in 16 KiB
        cpu.promote = rng() & 1;
        // The L1 changes its shape only when it is empty.
        for (auto it = cpu.l1.begin(); it != cpu.l1.end();) {
            if (it->second.state == MODIFIED) ++it;
            else it = cpu.l1.erase(it);
        }
        const Ring before = area;
        area.big = chance(25);
        // Some rings change only their size, or move to the next 4 KiB.
        const int kind = below(4);
        area.base = kind == 0 ? before.base : kind == 1 ? before.base ^ 0x1000 : places[below(7)] + (below(16) << 12);
        if (area.big) area.base &= ~0xffffu;
        other_area = chance(50) ? before.base : 0x00240000 + (below(16) << 12);
        cpu.hot = below(area.size()) & ~15u;
        // Work in the ring before the core knows of it, to modify its lines.
        run(500 + below(8000));
        if (chance(15)) sync_and_check({outside[below(7)], chance(50)});
        if (chance(15)) { request_sync(before); request_sync(area); }   // changes its mind
        sync_and_check(area);
        for (int i = below(12); i > 0; --i) {
            run(below(chance(20) ? 4000 : 300));
            if (chance(20)) cpu.hot = below(area.size()) & ~15u;
            cpu.store_only = chance(25);
            cpu.halts = !cpu.store_only && chance(50);
            check_lines();
            sync_and_check(area);
            cpu.store_only = cpu.halts = false;
        }
        check_lines();
    }
    CHECK(cpu.snoop_hits > 0 && core.faults > 0, "nothing was tested");
    std::printf("seed %d %s: %d errors, %" PRIu64 " clocks, %d syncs (%d faults), %" PRIu64 " loads, %" PRIu64 " stores, %"
                PRIu64 " snoop hits; first sync up to %" PRIu64 " clocks (64 KiB %" PRIu64 "), repeated %.0f on average, up to %" PRIu64 "\n",
                seed, errors ? "FAILED" : "PASSED", errors, now, core.syncs, core.faults, cpu.loads, cpu.stores, cpu.snoop_hits,
                core.slowest_first[0], core.slowest_first[1], core.nexts ? double(core.total_next) / core.nexts : 0.0, core.slowest_next);
    return errors ? 1 : 0;
}
