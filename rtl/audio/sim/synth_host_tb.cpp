// SPDX-License-Identifier: GPL-2.0-or-later
//
// Drives the synth host only through its I/O registers and MIDI input, with
// the ROM window in a DDR3 model whose reads often take 200 clocks. For each
// argument group it starts a synth, plays a MIDI fixture and writes PCM and GP
// captures for synth_test.py. Every word the ROM caches return is compared
// with the image. The run fails on a skipped synthesis frame, a late partial,
// a refused MIDI byte or a CPU fault. The groups share one instance, which
// shows that nothing of the previous synth is left over.
//
// The images are placed in the DDR3 model directly. With --upload, the first
// one goes through the I/O registers instead, followed by checks of read-back,
// the information words, refused writes and a restart.
#include "Vsynth_host_tb.h"
#include "sim_inputs.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <iterator>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

static Vsynth_host_tb t;
static std::mt19937_64 rng(5);
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static constexpr uint32_t WINDOW = 4u << 20;
static constexpr uint32_t BASE_LINE = 0xe00000;   // E000000h >> 4
static std::vector<uint8_t> image, ddr(WINDOW, 0xa5);

struct Reply { uint64_t ready; uint32_t data[4]; };
static std::deque<Reply> replies;
static uint64_t last_ready = 0, ddr_reads = 0, ddr_writes = 0;
static uint64_t latency()
{
    const unsigned r = rng() % 100;
    return r < 10 ? 200 : r < 40 ? 25 + rng() % 61 : 25;
}

static uint64_t rom_checks = 0, stall_until = 0;
static uint32_t stalled = 0;    // a request that was not accepted: 1, WE, line
// One clock with the DDR3 model. Returns after the rising edge.
static void tick()
{
    const bool reply = !replies.empty() && replies.front().ready <= now;
    t.ddr_ack = reply;
    for (int i = 0; i < 4; ++i) t.ddr_rdata[i] = reply ? replies.front().data[i] : 0xdeadbeef;
    t.ddr_stall = rng() % 100 < 15 || now < stall_until;
    t.clk = 0;
    t.eval();
    const uint32_t request = t.ddr_stb ? 1u << 31 | uint32_t(t.ddr_we) << 30 | t.ddr_addr : 0;
    CHECK(!stalled || request == stalled, "stalled DDR3 request %08x became %08x", stalled, request);
    stalled = t.ddr_stall ? request : 0;
    if (t.ddr_stb && !t.ddr_stall) {
        CHECK((t.ddr_addr >> 18) == (BASE_LINE >> 18), "DDR3 line %06x outside the SC-55 window", t.ddr_addr);
        const uint32_t base = (t.ddr_addr & 0x3ffff) << 4;
        Reply r{};
        for (int b = 0; b < 16; ++b) {
            if (t.ddr_we && (t.ddr_sel >> b & 1)) ddr[base + b] = uint8_t(t.ddr_wdata[b / 4] >> (8 * (b % 4)));
            r.data[b / 4] |= uint32_t(ddr[base + b]) << (8 * (b % 4));
        }
        (t.ddr_we ? ddr_writes : ddr_reads)++;
        r.ready = std::max(now + latency(), last_ready + 1);
        last_ready = r.ready;
        replies.push_back(r);
    }
    // A read in progress when the synth stops completes with nobody waiting.
    if (t.rom_valid && t.rom_ready) {
        const uint32_t a = t.rom_addr & ~3u;
        const uint32_t want = image[a] | image[a + 1] << 8 | image[a + 2] << 16 | uint32_t(image[a + 3]) << 24;
        CHECK(t.rom_data == want, "ROM %06x returned %08x, expected %08x", t.rom_addr, t.rom_data, want);
        ++rom_checks;
    }
    if (reply) replies.pop_front();
    // The same latencies after every start, so that a synth can be compared
    // with its own first run.
    const bool was_running = t.running;
    t.clk = 1;
    t.eval();
    if (t.running && !was_running) rng.seed(5);
    ++now;
}

// One I/O access as the board's I/O stage issues it: STB for one clock,
// then CYC until ACK.
static uint32_t io(bool write, int reg, uint32_t data = 0, unsigned sel = 0xf)
{
    t.io_cyc = 1;
    t.io_stb = 1;
    t.io_we = write;
    t.io_addr = reg;
    t.io_sel = sel;
    t.io_wdata = data;
    for (int n = 0;; ++n) {
        t.clk = 0;
        t.eval();
        const bool ack = t.io_ack;
        const uint32_t rdata = t.io_rdata;
        tick();
        t.io_stb = 0;
        if (ack) {
            t.io_cyc = 0;
            return rdata;
        }
        if (n > 100000) throw std::runtime_error("no I/O ACK");
    }
}
static uint32_t word_at(const std::vector<uint8_t> &m, uint32_t a)
{
    return m[a] | m[a + 1] << 8 | m[a + 2] << 16 | uint32_t(m[a + 3]) << 24;
}
enum { ID = 0, CONTROL = 1, ADDRESS = 2, DATA = 3 };
enum { RUNNING = 0x10, LOADING = 0x20, REFUSED = 0x40, HEADER = 0x80, FAULTS = 0x300 };
static uint32_t info(int index)
{
    io(true, ADDRESS, 0x80000000u + 4 * index);
    return io(false, DATA);
}

static void load_image(const char *path)
{
    std::ifstream file(path, std::ios::binary);
    image.assign(std::istreambuf_iterator<char>{file}, {});
    image.resize(WINDOW, 0xff);
}

static void start_synth(unsigned model)
{
    const uint64_t start = now;
    io(true, CONTROL, 1 | model << 1);
    while (!(io(false, CONTROL) & RUNNING))
        if (now - start > 2'000'000) throw std::runtime_error("synth did not start");
}

static void stop_synth(unsigned model)
{
    io(true, CONTROL, model << 1);
    while (io(false, CONTROL) & (RUNNING | LOADING)) {}
}

// Plays a MIDI fixture on the running synth and prints a summary.
static void play(const char *events, const char *pcm_path, const char *gp_path, unsigned model)
{
    const auto input = read_inputs(events);
    std::ofstream audio(pcm_path, std::ios::binary), writes(gp_path, std::ios::binary);
    // Play the fixture. The SC-55 counts frames as rtl.cpp does, after the
    // firmware enables oversampling. The MT-32 family counts every sample
    // and receives each MIDI byte at the start of the sample in which the
    // reference renderer posts it.
    auto next = input.events.begin();
    const bool la32 = model >= 4;
    bool configured = la32;
    uint32_t frames = 0, warmup = input.warmup;
    int64_t sample_starts = 0;
    std::deque<uint8_t> la32_midi;
    const uint64_t limit = now + 300'000'000ull + (uint64_t(input.frames) + input.warmup) * 80'000ull;
    while (frames < input.frames && now < limit) {
        if (t.pcm_valid && configured) {
            if (warmup) --warmup;
            else {
                write_u32(audio, (uint32_t(uint16_t(t.pcm_right)) << 16) | uint16_t(t.pcm_left));
                ++frames;
            }
        }
        if (t.gp_write) {
            write_u32(writes, (uint32_t(t.gp_addr) << 8) | t.gp_data);
            if (t.gp_addr == 0x3c && (t.gp_data & 0x40)) configured = true;
        }
        // The board's MIDI port delivers each byte as a one-clock strobe.
        if (la32) {
            if (t.la32_sample_start) {
                while (next != input.events.end() && next->frame <= sample_starts - int64_t(input.warmup))
                    la32_midi.push_back((next++)->data);
                ++sample_starts;
            }
            t.midi_valid = !la32_midi.empty();
            if (t.midi_valid) {
                t.midi_data = la32_midi.front();
                la32_midi.pop_front();
            }
        } else {
            const int64_t event_frame = int64_t(frames) - warmup;
            t.midi_valid = configured && next != input.events.end() && next->frame <= event_frame;
            if (t.midi_valid) {
                t.midi_data = next->data;
                ++next;
            }
        }
        tick();
        t.midi_valid = 0;
    }
    if (frames != input.frames) throw std::runtime_error("synth run exceeded its clock limit");
    CHECK(next == input.events.end() && la32_midi.empty(), "MIDI bytes left over");
    const uint32_t status = io(false, CONTROL);
    CHECK(!(status & FAULTS), "CPU fault, status %03x, H8 PC %06x", status & 0x3ff, info(1));
    const uint32_t missed = info(3), refused = info(4), late = info(6);
    CHECK(missed == 0, "%u skipped synthesis frames", missed);
    CHECK(refused == 0, "%u refused MIDI bytes", refused);
    CHECK(late == 0, "%u late partials", late);

    std::printf("%u frames, %" PRIu64 " ROM words checked, %" PRIu64 " DDR3 reads, %" PRIu64
                " DDR3 writes\n", frames, rom_checks, ddr_reads, ddr_writes);
    rom_checks = ddr_reads = ddr_writes = 0;
}

// Uploads the image, checks the registers and leaves the synth running.
static void upload_and_start(unsigned model)
{
    // Upload: dword writes, then rewrite one block with byte and word writes.
    io(true, ADDRESS, 0);
    for (uint32_t a = 0; a < WINDOW; a += 4) io(true, DATA, word_at(image, a));
    for (uint32_t a = 0x2000; a < 0x2400; ++a) {
        io(true, ADDRESS, a & ~3u);
        io(true, DATA, uint32_t(image[a]) << (8 * (a & 3)), 1u << (a & 3));
    }
    for (uint32_t a = 0x2400; a < 0x2800; a += 2) {
        io(true, ADDRESS, a & ~3u);
        io(true, DATA, uint32_t(image[a] | image[a + 1] << 8) << (8 * (a & 3)), 3u << (a & 3));
    }
    // Read-back, including a run across line boundaries.
    for (int i = 0; i < 2000; ++i) {
        const uint32_t a = uint32_t(rng() % WINDOW) & ~3u;
        io(true, ADDRESS, a);
        const uint32_t got = io(false, DATA);
        CHECK(got == word_at(image, a), "read-back %06x: %08x, expected %08x", a, got, word_at(image, a));
    }
    io(true, ADDRESS, 0x2000 - 8);
    for (uint32_t a = 0x2000 - 8; a < 0x2800; a += 4) {
        const uint32_t got = io(false, DATA);
        CHECK(got == word_at(image, a), "sequential read-back %06x: %08x", a, got);
    }
    CHECK(info(0) == 0x0e000000, "window base");
    CHECK(info(5) == 2, "version");
    CHECK(ddr == image, "DDR3 window differs from the image after upload");

    // An image for another model is refused at the header check.
    static const unsigned other[8] = {1, 2, 0, 0, 5, 6, 7, 4};
    const unsigned wrong = other[model];
    io(true, CONTROL, 1 | wrong << 1);
    for (uint64_t start = now; io(false, CONTROL) & 1;)
        if (now - start > 2'000'000) throw std::runtime_error("header check did not finish");
    CHECK((io(false, CONTROL) & (HEADER | RUNNING)) == HEADER, "wrong model not refused");
    io(true, CONTROL, 0x80 | model << 1);
    CHECK(!(io(false, CONTROL) & HEADER), "header bit not cleared");

    // A write while starting is refused and leaves memory alone.
    io(true, CONTROL, 1 | model << 1);
    io(true, ADDRESS, 0x100);
    io(true, DATA, ~word_at(image, 0x100));
    CHECK(io(false, CONTROL) & REFUSED, "refused write not reported");
    io(true, CONTROL, 0x81 | model << 1);
    CHECK(!(io(false, CONTROL) & REFUSED), "refused bit not cleared");
    uint64_t start = now;
    while (!(io(false, CONTROL) & RUNNING)) {
        if (now - start > 2'000'000) throw std::runtime_error("synth did not start");
    }
    std::printf("start sequence took %" PRIu64 " clocks\n", now - start);
    CHECK(ddr == image, "DDR3 window changed");
}

static void check_restart(unsigned model)
{
    // Stop, update one word, start again and wait for output.
    io(true, CONTROL, model << 1);
    while (io(false, CONTROL) & (RUNNING | LOADING)) {}
    io(true, ADDRESS, 0x3ffffc);
    io(true, DATA, 0x12345678);
    io(true, ADDRESS, 0x3ffffc);
    CHECK(io(false, DATA) == 0x12345678, "upload after stop");
    image[0x3ffffc] = 0x78; image[0x3ffffd] = 0x56; image[0x3ffffe] = 0x34; image[0x3fffff] = 0x12;
    io(true, CONTROL, 1 | model << 1);
    while (!(io(false, CONTROL) & RUNNING)) {}
    uint64_t restart = now;
    int samples = 0;
    while (samples < 64 && now - restart < 50'000'000) {
        tick();
        samples += t.pcm_valid;
    }
    CHECK(samples == 64, "no output after restart");

    // Stops at any moment of the start sequence or soon after it, some with a
    // restart before the synth has stopped, some while the DDR3 stalls a read
    // of the running synth. Each start first writes out a
    // partly filled upload line, and nothing else may change the window.
    std::mt19937 when(1);
    for (int i = 0; i < 60; ++i) {
        io(true, CONTROL, model << 1);
        while (io(false, CONTROL) & (RUNNING | LOADING)) {}
        const uint32_t a = 0x3ffff8 + 4 * (i & 1), value = when();
        io(true, ADDRESS, a);
        io(true, DATA, value);
        for (int b = 0; b < 4; ++b) image[a + b] = uint8_t(value >> (8 * b));
        if (a == 0x3ffff8) {    // the model number
            io(true, ADDRESS, a);
            io(true, DATA, model, 1);
            image[a] = uint8_t(model);
        }
        io(true, CONTROL, 1 | model << 1);
        for (uint32_t n = when() % (i % 3 ? 400'000 : 5'000); n; --n) tick();
        if (i % 4 == 0) {
            if (i % 8 == 0) {
                while (!t.running) tick();
                for (uint64_t start = now; !t.ddr_stb && now - start < 1'000'000;) tick();
                stall_until = now + 40;
            }
            io(true, CONTROL, model << 1);
            io(true, CONTROL, 1 | model << 1);
        }
        CHECK(!(io(false, CONTROL) & (HEADER | FAULTS)), "stop %d: refused or faulted", i);
    }
    for (uint64_t start = now; !(io(false, CONTROL) & RUNNING);)
        if (now - start > 2'000'000) throw std::runtime_error("synth did not start after random stops");
    for (samples = 0, restart = now; samples < 64 && now - restart < 50'000'000; samples += t.pcm_valid) tick();
    CHECK(samples == 64, "no output after random stops");
    CHECK(ddr == image, "DDR3 window differs after random stops");
}

int main(int argc, char **argv)
{
    const bool upload = argc > 1 && std::string(argv[1]) == "--upload";
    const int first = upload ? 2 : 1;
    if (argc <= first || (argc - first) % 5) {
        std::fprintf(stderr, "usage: [--upload] [ROM.pack events.txt PCM.bin GP.bin MODEL]...\n");
        return 2;
    }
    t.reset = 1;
    for (int i = 0; i < 8; ++i) tick();
    t.reset = 0;
    for (int i = 0; i < 600; ++i) tick();   // cache clear
    CHECK(io(false, ID) == 0x544e5953, "ID");
    CHECK((io(false, CONTROL) & 0x3ff) == 0, "status after reset");

    for (int arg = first; arg < argc; arg += 5) {
        const unsigned model = std::stoul(argv[arg + 4]);
        load_image(argv[arg]);
        if (upload && arg == first) {
            io(true, CONTROL, model << 1);
            upload_and_start(model);
        } else {
            ddr = image;
            start_synth(model);
        }
        play(argv[arg + 1], argv[arg + 2], argv[arg + 3], model);
        if (upload && arg == first) check_restart(model);
        stop_synth(model);
    }
    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
