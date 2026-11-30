// Runs the MT-32 board module with the ROM window behind a model with random
// latency, delivers each MIDI byte at the start of the sample in which the
// reference renderer posts it, and writes the 32 kHz output in the
// renderer's format for a byte-for-byte comparison.
//
//   board_tb MODEL CONTROL.rom PCM.rom REVERB.rom EVENTS.txt OUT.pcm [LATENCY]
//
// LATENCY is "zero", "cache" (two clocks, 1% misses of 25-200 clocks), "fast"
// (mostly two clocks) or "slow" (10% 200-clock misses).
#include "Vmt32.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <fstream>
#include <iterator>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

static std::vector<uint8_t> load(const char *path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error(std::string("cannot open ") + path);
    return {std::istreambuf_iterator<char>{file}, {}};
}

int main(int argc, char **argv)
{
    if (argc < 7) {
        std::fprintf(stderr, "usage: board_tb mt32|cm32l|mt32old CONTROL PCM REVERB EVENTS OUT [fast|slow]\n");
        return 2;
    }
    const std::string model = argv[1];
    const auto control = load(argv[2]), pcm = load(argv[3]), reverb = load(argv[4]);
    const std::string latency = argc > 7 ? argv[7] : "fast";
    const bool slow = latency == "slow", zero = latency == "zero", cache = latency == "cache";
    std::vector<uint8_t> window(4u << 20, 0);
    std::copy(pcm.begin(), pcm.end(), window.begin());
    std::copy(control.begin(), control.end(), window.begin() + 0x300000);

    std::ifstream events(argv[5]);
    long frames, warmup;
    if (!(events >> frames >> warmup)) throw std::runtime_error("missing frame and warm-up counts");
    std::vector<std::pair<long, int>> bytes;
    long frame;
    unsigned value;
    while (events >> std::dec >> frame >> std::hex >> value) bytes.push_back({frame, int(value)});

    Vmt32 t;
    std::mt19937_64 rng(11);
    t.rom_128k = model == "mt32";
    t.gen1 = model == "mt32old";
    t.pcm_1mib = pcm.size() == 0x100000;
    t.reset = 1;
    t.midi_valid = 0;
    t.rom_ready = 0;
    // Load the reverb ROM while reset is held.
    for (unsigned a = 0; a < 0x8000; ++a) {
        t.rom_load = 1;
        t.rom_load_address = a;
        t.rom_load_data = reverb.at(a);
        t.clk = 0; t.eval(); t.clk = 1; t.eval();
    }
    t.rom_load = 0;
    for (int i = 0; i < 4; ++i) { t.clk = 0; t.eval(); t.clk = 1; t.eval(); }
    t.reset = 0;

    std::FILE *out = std::fopen(argv[6], "wb");
    std::deque<int> midi;
    size_t next = 0;
    long started = 0, produced = 0;
    int wait = -1;
    uint64_t clocks = 0;
    const long total = frames + warmup;
    while (produced < total) {
        t.clk = 0;
        t.eval();
        // Serve the ROM port after a random delay.
        if (t.rom_valid) {
            if (wait < 0) {
                const int r = int(rng() % 100);
                wait = zero ? 0 : cache ? (r == 0 ? 25 + int(rng() % 176) : 2) : !slow ? (r < 90 ? 2 : 3 + int(rng() % 18))
                                                              : (r < 10 ? 200 : r < 30 ? 3 + int(rng() % 18) : 2);
            }
            if (wait == 0) {
                const uint32_t a = t.rom_addr & ~3u;
                t.rom_data = window[a] | window[a + 1] << 8 | window[a + 2] << 16 | uint32_t(window[a + 3]) << 24;
                t.rom_ready = 1;
                wait = -1;
            } else {
                t.rom_ready = 0;
                --wait;
            }
        } else {
            t.rom_ready = 0;
            wait = -1;
        }
        // Bytes the reference posts before sample s enter at its first partial.
        if (t.sample_start) {
            while (next < bytes.size() && bytes[next].first <= started - warmup) midi.push_back(bytes[next++].second);
            ++started;
        }
        t.midi_valid = !midi.empty();
        t.midi_data = midi.empty() ? 0 : midi.front();
        if (t.midi_valid && t.midi_ready) midi.pop_front();
        t.eval();
        if (t.sample_valid) {
            if (produced >= warmup) {
                const int16_t s[2] = {int16_t(t.sample_left), int16_t(t.sample_right)};
                std::fwrite(s, sizeof s, 1, out);
            }
            ++produced;
        }
        if (t.halted) throw std::runtime_error("CPU halted");
        t.clk = 1;
        t.eval();
        if (++clocks > uint64_t(total) * 32 * 400) throw std::runtime_error("board stopped producing samples");
    }
    std::fclose(out);
    std::printf("%ld samples in %" PRIu64 " clocks (%.1f per partial), %u late partials\n",
                produced, clocks, double(clocks) / (produced * 32.0), unsigned(t.late_partials));
    return 0;
}
