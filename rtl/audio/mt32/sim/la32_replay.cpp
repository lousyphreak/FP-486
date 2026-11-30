// Replays a reference trace on la32_sound (through sim/la32_tb.sv) and
// requires exact equality of every recorded output.
//
//   Vla32_tb TRACE PCM.rom REVERB.rom [--seed N] [--latency random|CLOCKS]
//            [--samples N] [--idle CLOCKS] [--gen1 1]
//
// --gen1 1 replays a first-generation MT-32 trace (la32_sound's gen1).
//
// Between two steps the bench waits a random time (often none, sometimes
// long enough for the chips to compute the next partial ahead), or with
// --idle a fixed number of clocks from the end of one step to the start of
// the next, like the CPU's share of a partial on the board. It reports the
// clocks from an accepted step to its completion for synthesized and PCM
// partials.
// Each partial is stepped, then the CPU accesses the reference made after
// that partial are applied, with random gaps. Half of the time the accesses
// are presented while the partial still runs, so the bus handshake must hold
// them until it completes. The state after the partial is captured on the
// first idle clock, before any access takes effect. PCM reads are answered from
// the ROM after a random latency: mostly 0-2 clocks, sometimes 3-20 and one
// in ten after 200 clocks (a cache miss). Per partial it checks the
// interrupt line and status, per sample the clamped LA32 accumulators, the
// reverb input and outputs and the mixed output, and every CPU read.
#include "Vla32_tb.h"
#include "Vla32_tb___024root.h"
#include "la32_trace_reader.h"
#include "verilated.h"
#include <cinttypes>
#include <cstdarg>
#include <cstdio>
#include <deque>
#include <random>
#include <string>
#include <utility>

using la32_trace::Sample;

namespace {

// State after a partial, before the CPU accesses that follow it.
struct Snapshot {
    bool irq;
    uint8_t irq_status;
    int16_t dry[4], rv_input, rv_out[2];
    uint32_t env0, env1, phase;
    int32_t oo, prev;
    uint8_t w46;
    uint16_t w186, w187, w188;
};

struct Failure {
    std::string what;
};

class Bench {
public:
    Bench(const std::vector<uint8_t> &pcm, const std::vector<uint8_t> &reverb, uint32_t seed, int latency, bool gen1)
        : pcm_(pcm), rng_(seed), latency_(latency)
    {
        t_ = new Vla32_tb;
        t_->clk = 0;
        t_->reset = 1;
        t_->pcm_1mib = pcm.size() > 0x80000;
        t_->gen1 = gen1;
        t_->step_valid = 0;
        t_->bus_valid = 0;
        t_->pcm_ready = 0;
        t_->rom_load = 0;
        t_->pwm = 0;
        t_->eval();
        for (int k = 0; k < 4; ++k) tick();
        for (size_t a = 0; a < reverb.size(); ++a) {
            t_->rom_load = 1;
            t_->rom_load_address = uint16_t(a);
            t_->rom_load_data = reverb[a];
            tick();
        }
        t_->rom_load = 0;
        t_->reset = 0;
        t_->eval();
        while (!t_->step_ready) tick();
    }
    ~Bench() { delete t_; }

    uint64_t cycles = 0, pcm_reads = 0, pcm_misses = 0;
    // Step clocks of synthesized (0) and PCM (1) partials.
    uint64_t kind_count[2] = {}, kind_clocks[2] = {}, kind_max[2] = {};
    int idle = -1;

    void tick()
    {
        // PCM port: answer the request after its latency.
        t_->pcm_ready = 0;
        if (t_->pcm_valid && !await_ && !(t_->step_valid && t_->step_ready)) fail("PCM read outside a step");
        if (t_->pcm_valid) {
            if (!pending_) {
                pending_ = true;
                address_ = t_->pcm_address;
                wait_ = draw_latency();
                if (address_ & 1) fail("odd PCM address");
                if (address_ >= pcm_.size()) fail("PCM address beyond the ROM");
            } else if (t_->pcm_address != address_) {
                fail("PCM address changed while waiting");
            }
            if (wait_ == 0) {
                t_->pcm_ready = 1;
                t_->pcm_data = uint16_t(pcm_[address_] | pcm_[address_ | 1] << 8);
            }
        } else if (pending_) {
            fail("PCM request withdrawn");
        }
        t_->eval();
        if (await_ && t_->bus_ready) capture();
        bool accepted = t_->pcm_valid && t_->pcm_ready;
        t_->clk = 1;
        t_->eval();
        t_->clk = 0;
        t_->eval();
        ++cycles;
        if (accepted) {
            pending_ = false;
            ++pcm_reads;
        } else if (pending_ && wait_ > 0) {
            --wait_;
        }
        if (t_->sample_valid) outputs_.push_back({int16_t(t_->sample_left), int16_t(t_->sample_right)});
    }

    void gap()
    {
        uint32_t r = rng_() % 100;
        int n = r < 70 ? 0 : r < 95 ? int(rng_() % 5) + 1 : int(rng_() % 80) + 20;
        for (int k = 0; k < n; ++k) tick();
    }

    // Before a step: a random gap, or the fixed idle time since the last
    // step completed.
    void step_gap()
    {
        if (idle >= 0) {
            while (cycles - done_ < uint64_t(idle)) tick();
            return;
        }
        uint32_t r = rng_() % 100;
        int n = r < 40 ? 0 : r < 70 ? int(rng_() % 10) + 1 : int(rng_() % 50) + 10;
        for (int k = 0; k < n; ++k) tick();
    }

    // Starts the next partial and returns its index. Waits for it to
    // complete unless early.
    unsigned step(bool early)
    {
        step_gap();
        unsigned partial = t_->partial;
        t_->step_valid = 1;
        t_->eval();
        while (!t_->step_ready) tick();
        start_ = cycles;
        tick();
        t_->step_valid = 0;
        t_->eval();
        await_ = true;
        if (!early) settle();
        return partial;
    }

    bool coin() { return rng_() & 1; }

    // Waits until the running partial has completed.
    void settle()
    {
        while (await_) tick();
    }

    Snapshot snap;

    uint8_t access(bool write, uint16_t address, uint8_t data)
    {
        gap();
        t_->bus_valid = 1;
        t_->bus_write = write;
        t_->bus_address = address;
        t_->bus_wdata = data;
        t_->eval();
        while (!t_->bus_ready) tick();
        uint8_t read = t_->bus_rdata;
        tick();
        t_->bus_valid = 0;
        t_->eval();
        return read;
    }

    Vla32_tb *top() { return t_; }
    std::deque<std::pair<int16_t, int16_t>> outputs_;

    [[noreturn]] void fail(const std::string &what) { throw Failure{what}; }

private:
    void capture()
    {
        await_ = false;
        done_ = cycles;
        uint64_t used = cycles - start_;
        int kind = t_->dbg_wave;
        ++kind_count[kind];
        kind_clocks[kind] += used;
        if (used > kind_max[kind]) kind_max[kind] = used;
        snap.irq = t_->irq;
        snap.irq_status = t_->dbg_irq_status;
        snap.dry[0] = int16_t(t_->dbg_dry0);
        snap.dry[1] = int16_t(t_->dbg_dry1);
        snap.dry[2] = int16_t(t_->dbg_dry2);
        snap.dry[3] = int16_t(t_->dbg_dry3);
        snap.rv_input = int16_t(t_->dbg_rv_input);
        snap.rv_out[0] = int16_t(t_->dbg_rv_out0);
        snap.rv_out[1] = int16_t(t_->dbg_rv_out1);
        snap.env0 = t_->dbg_env0;
        snap.env1 = t_->dbg_env1;
        snap.phase = t_->dbg_phase;
        snap.oo = int32_t(t_->dbg_oo << 14) >> 14;
        snap.prev = int32_t(t_->dbg_prev << 14) >> 14;
        snap.w46 = t_->dbg_w46;
        snap.w186 = t_->dbg_w186;
        snap.w187 = t_->dbg_w187;
        snap.w188 = t_->dbg_w188;
    }

    int draw_latency()
    {
        if (latency_ >= 0) return latency_;
        uint32_t r = rng_() % 100;
        if (r < 10) {
            ++pcm_misses;
            return 200;
        }
        if (r < 30) return int(rng_() % 18) + 3;
        return int(rng_() % 3);
    }

    Vla32_tb *t_;
    const std::vector<uint8_t> &pcm_;
    std::mt19937 rng_;
    int latency_;
    bool pending_ = false, await_ = false;
    uint64_t start_ = 0, done_ = 0;
    uint32_t address_ = 0;
    int wait_ = 0;
};

std::string fmt(const char *f, ...) __attribute__((format(printf, 1, 2)));
std::string fmt(const char *f, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, f);
    std::vsnprintf(buf, sizeof buf, f, ap);
    va_end(ap);
    return buf;
}

}  // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    if (argc < 4) {
        std::fprintf(stderr, "usage: %s TRACE PCM.rom REVERB.rom [--seed N] [--latency random|N] [--samples N] "
                             "[--idle N] [--gen1 1]\n", argv[0]);
        return 2;
    }
    uint32_t seed = 1;
    int latency = -1;
    uint64_t limit = UINT64_MAX;
    int idle = -1;
    bool gen1 = false;
    for (int k = 4; k + 1 < argc; k += 2) {
        std::string opt = argv[k];
        if (opt == "--seed") seed = uint32_t(std::stoul(argv[k + 1]));
        else if (opt == "--latency") latency = std::string(argv[k + 1]) == "random" ? -1 : std::stoi(argv[k + 1]);
        else if (opt == "--samples") limit = std::stoull(argv[k + 1]);
        else if (opt == "--idle") idle = std::stoi(argv[k + 1]);
        else if (opt == "--gen1") gen1 = std::stoi(argv[k + 1]) != 0;
    }
    la32_trace::Reader reader(argv[1]);
    auto pcm = la32_trace::load_file(argv[2]);
    auto reverb = la32_trace::load_file(argv[3]);
    Bench bench(pcm, reverb, seed, latency, gen1);
    bench.idle = idle;
    Vla32_tb *t = bench.top();
    // The reference starts from uninitialized envelope and phase memories.
    for (int k = 0; k < 32; ++k) {
        t->rootp->la32_tb__DOT__dut__DOT__core__DOT__env0[k] = reader.initial[k] & 0x3ffffff;
        t->rootp->la32_tb__DOT__dut__DOT__core__DOT__env1[k] = reader.initial[32 + k] & 0x3ffffff;
        t->rootp->la32_tb__DOT__dut__DOT__core__DOT__phase_ram[k] = reader.initial[64 + k] & 0x3ffffff;
    }

    Sample s;
    uint64_t samples = 0, accesses = 0, reads = 0, debug = 0, outputs = 0;
    std::deque<std::pair<int16_t, int16_t>> expected;
    uint8_t last_pwm = 0;
    try {
        while (samples < limit && reader.next(s)) {
            uint32_t irq_line = 0;
            uint8_t irq_status[32];
            int16_t rv_input[2] = {};
            size_t next_access = 0, next_debug = 0;
            for (unsigned i = 0; i < 32; ++i) {
                t->pwm = last_pwm;
                unsigned p = bench.step(bench.coin());
                if (p != i) bench.fail(fmt("partial counter %u, expected %u", p, i));
                while (next_access < s.accesses.size() && s.accesses[next_access].partial == i) {
                    const auto &a = s.accesses[next_access++];
                    uint8_t v = bench.access(a.write, a.address, a.data);
                    ++accesses;
                    if (!a.write) {
                        ++reads;
                        if (v != a.data)
                            bench.fail(fmt("read %04x after partial %u: %02x, expected %02x", a.address, i, v, a.data));
                    }
                }
                bench.settle();
                const Snapshot &n = bench.snap;
                if (n.irq) irq_line |= 1u << i;
                irq_status[i] = n.irq_status;
                if (i == 4) rv_input[0] = n.rv_input;
                if (i == 20) rv_input[1] = n.rv_input;
                if (n.irq != bool(s.irq_line >> i & 1) || n.irq_status != s.irq_status[i])
                    bench.fail(fmt("interrupt after partial %u: line %d status %02x, expected %d %02x", i,
                                   int(n.irq), n.irq_status, int(s.irq_line >> i & 1), s.irq_status[i]));
                while (next_debug < s.debug.size() && s.debug[next_debug].partial == i) {
                    const auto &d = s.debug[next_debug++];
                    ++debug;
                    std::string diff;
                    if (n.env0 != d.ram2[0]) diff += fmt(" env0 %07x/%07x", n.env0, d.ram2[0]);
                    if (n.env1 != d.ram2[1]) diff += fmt(" env1 %07x/%07x", n.env1, d.ram2[1]);
                    if (n.phase != d.ram2[2]) diff += fmt(" phase %07x/%07x", n.phase, d.ram2[2]);
                    if (n.oo != d.oo) diff += fmt(" oo %d/%d", n.oo, d.oo);
                    if (n.prev != d.prev) diff += fmt(" prev %d/%d", n.prev, d.prev);
                    if (n.w46 != d.w46) diff += fmt(" w46 %02x/%02x", n.w46, d.w46);
                    if (n.w186 != d.w186 || n.w187 != d.w187 || n.w188 != d.w188)
                        diff += fmt(" w186-188 %04x %04x %04x/%04x %04x %04x", n.w186, n.w187, n.w188, d.w186,
                                    d.w187, d.w188);
                    if (!diff.empty()) bench.fail(fmt("partial %u state (rtl/reference):", i) + diff);
                }
            }
            if (next_access != s.accesses.size() || next_debug != s.debug.size())
                bench.fail("trace records out of partial order");
            const Snapshot &n = bench.snap;
            for (int k = 0; k < 4; ++k)
                if (n.dry[k] != s.accum[k])
                    bench.fail(fmt("LA32 channel %d: %d, expected %d", "2367"[k] - '0', n.dry[k], s.accum[k]));
            for (int k = 0; k < 2; ++k)
                if (rv_input[k] != s.rv_input[k])
                    bench.fail(fmt("reverb input %d: %d, expected %d", k, rv_input[k], s.rv_input[k]));
            if (n.rv_out[0] != s.rv_output[0] || n.rv_out[1] != s.rv_output[1])
                bench.fail(fmt("reverb output %d %d, expected %d %d", n.rv_out[0], n.rv_out[1], s.rv_output[0],
                               s.rv_output[1]));
            expected.push_back({s.left, s.right});
            last_pwm = s.pwm;
            while (!bench.outputs_.empty()) {
                auto got = bench.outputs_.front();
                bench.outputs_.pop_front();
                if (expected.empty()) bench.fail("output without a sample");
                auto want = expected.front();
                expected.pop_front();
                if (got != want)
                    bench.fail(fmt("output of sample %" PRIu64 ": %d %d, expected %d %d", outputs, got.first,
                                   got.second, want.first, want.second));
                ++outputs;
            }
            ++samples;
        }
        // The last sample mixes when the next partial 0 starts.
        t->pwm = last_pwm;
        bench.step(false);
        for (int k = 0; k < 400 && !expected.empty(); ++k) {
            bench.tick();
            while (!bench.outputs_.empty() && !expected.empty()) {
                if (bench.outputs_.front() != expected.front())
                    bench.fail(fmt("output of sample %" PRIu64 " differs", outputs));
                bench.outputs_.pop_front();
                expected.pop_front();
                ++outputs;
            }
        }
        if (!expected.empty()) bench.fail(fmt("missing outputs: %zu left after %" PRIu64, expected.size(), outputs));
    } catch (const Failure &f) {
        std::printf("FAIL sample %" PRIu64 ": %s\n", samples, f.what.c_str());
        return 1;
    }
    auto mean = [&](int k) { return bench.kind_count[k] ? double(bench.kind_clocks[k]) / double(bench.kind_count[k]) : 0.0; };
    std::printf("PASS %" PRIu64 " samples, %" PRIu64 " outputs, %" PRIu64 " CPU accesses (%" PRIu64
                " reads), %" PRIu64 " PCM reads (%" PRIu64 " misses), step clocks synth %.1f (max %" PRIu64
                ") PCM %.1f (max %" PRIu64 ")%s\n",
                samples, outputs, accesses, reads, bench.pcm_reads, bench.pcm_misses, mean(0), bench.kind_max[0],
                mean(1), bench.kind_max[1], debug ? fmt(", %" PRIu64 " partial states", debug).c_str() : "");
    return 0;
}
