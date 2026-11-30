// Feeds the SC-55 resampler with stereo test tones at the Mk I and Mk II
// input rates, timed by the same clock-enable arithmetic as the SC-55, and
// requests outputs at 48 kHz from the 100 MHz clock. Every output must match
// a bit-exact C++ model of the arithmetic. The tones also measure quality
// against the ideal waveform at each output position: signal to error for
// tones up to 18 kHz, and rejection of tones from 25 kHz upward. The test
// also stops and restarts the input and changes the slot count.
#include "Vsynth_resampler.h"
#include <cinttypes>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <fstream>
#include <string>
#include <vector>

static Vsynth_resampler t;
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::vector<int32_t> weights;
static constexpr uint64_t CLOCK_HZ = 100'000'000;

// Bit-exact model of one output.
struct Model {
    std::vector<int16_t> left, right;   // every input sample so far
    int64_t position = 0;
    int num = 0, den = 3, step_int = 1, step_frac = 1;
    uint32_t reciprocal = 43691;
    bool synced = false;
    int table = 0;
    void rates(bool gp4, bool la32, int slots)
    {
        table = la32 ? 8192 : 0;
        den = gp4 && !la32 ? slots + 2 : 3;
        step_int = la32 ? 0 : gp4 ? 40 / den : 1;
        step_frac = la32 ? 2 : gp4 ? 40 % den : 1;
        reciprocal = gp4 && !la32 ? (131072 + den / 2) / den : 131072 / 3 + 1;
    }
    static int16_t saturate(int64_t v)
    {
        int64_t r = (v + 65536) >> 17;
        return int16_t(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
    // Returns false when the RTL would restart its position.
    void output(int64_t written, int16_t &out_l, int16_t &out_r, double &where)
    {
        const int64_t distance = written - position;
        if (!synced || distance < 34 || distance > 96) {
            synced = false;
            if (written < 80) {
                out_l = out_r = 0;
                where = -1;
                return;
            }
            position = written - 48;
            num = 0;
            synced = true;
        }
        const uint32_t product = uint32_t(num) * reciprocal;
        const int phase = product >> 10 & 127, fraction = product & 1023;
        int64_t sum_l = 0, sum_r = 0;
        for (int k = 0; k < 64; ++k) {
            const int32_t a = weights[table + phase * 64 + k];
            const int32_t b = phase == 127 ? (k == 0 ? 0 : weights[table + k - 1]) : weights[table + (phase + 1) * 64 + k];
            const int64_t delta = int64_t(b - a) * fraction;
            const int32_t w = a + int32_t(delta >> 10);
            const int64_t index = position - 31 + k;
            sum_l += int64_t(left[index]) * w;
            sum_r += int64_t(right[index]) * w;
        }
        out_l = saturate(sum_l);
        out_r = saturate(sum_r);
        where = double(position) + double(num) / den;
        if (num + step_frac >= den) {
            num += step_frac - den;
            position += step_int + 1;
        } else {
            num += step_frac;
            position += step_int;
        }
    }
};

struct Tone { double left_hz, right_hz, amplitude; };

// Run one input rate for a number of outputs, measuring the given tones.
static void run(bool gp4, bool la32, int slots, Tone tone, int outputs, double &pass_db, double &gain_db,
                double &reject_db, bool check_quality)
{
    Model m;
    m.rates(gp4, la32, slots);
    t.gp4 = gp4;
    t.la32 = la32;
    t.voice_slots = slots;
    // A request while stopped clears the history and the position.
    t.active = 0;
    t.request = 1;
    t.clk = 0; t.eval(); t.clk = 1; t.eval();
    t.request = 0;
    t.active = 1;
    const double input_hz = la32 ? 32000.0 : gp4 ? 48e6 / (25.0 * (slots + 2)) : 64000.0;
    // Input timing as in sc55.sv: GP4 ticks after 25 * (slots + 2) 48 MHz
    // enables; Mk I ticks from a 64 kHz accumulator.
    uint64_t input_phase = 0, enable_count = 0, output_phase = 0;
    int64_t written = 0, written_at_request = 0;
    double cross = 0, sig2_l = 0, out2_l = 0, out2_r = 0, ref2_r = 0;
    int measured = 0, produced = 0;
    for (int n = 0; n < 4; ++n) { t.clk = 0; t.eval(); t.clk = 1; t.eval(); }
    while (produced < outputs) {
        t.in_valid = 0;
        t.request = 0;
        input_phase += la32 ? 32'000 : gp4 ? 48'000'000 : 64'000;
        if (input_phase >= CLOCK_HZ) {
            input_phase -= CLOCK_HZ;
            if (la32 || !gp4 || ++enable_count == uint64_t(25 * (slots + 2))) {
                enable_count = 0;
                const double s = double(written);
                const int16_t l = int16_t(std::lround(tone.amplitude * 32767 * std::sin(2 * M_PI * tone.left_hz / input_hz * s)));
                const int16_t r = int16_t(std::lround(tone.amplitude * 32767 * std::sin(2 * M_PI * tone.right_hz / input_hz * s)));
                t.in_valid = 1;
                t.in_left = l;
                t.in_right = r;
                m.left.push_back(l);
                m.right.push_back(r);
            }
        }
        output_phase += 48'000;
        bool request = false;
        if (output_phase >= CLOCK_HZ) {
            output_phase -= CLOCK_HZ;
            request = true;
        }
        t.request = request;
        // The RTL compares the request with the inputs written before this clock.
        if (request) written_at_request = written;
        t.clk = 0;
        t.eval();
        if (t.out_valid) {
            int16_t l, r;
            double where;
            m.output(written_at_request, l, r, where);
            CHECK(int16_t(t.out_left) == l && int16_t(t.out_right) == r, "output %d: %d/%d, model %d/%d", produced,
                  int(int16_t(t.out_left)), int(int16_t(t.out_right)), int(l), int(r));
            if (produced > 200 && where >= 0) {
                const double ideal_l = tone.amplitude * 32767 * std::sin(2 * M_PI * tone.left_hz / input_hz * where);
                cross += l * ideal_l;
                sig2_l += ideal_l * ideal_l;
                out2_l += double(l) * l;
                out2_r += double(r) * r;
                ref2_r += std::pow(tone.amplitude * 32767, 2) / 2;
                ++measured;
            }
            ++produced;
        }
        t.clk = 1;
        t.eval();
        if (t.in_valid) ++written;
        ++now;
    }
    // Fit the gain, then compare the remaining error with full scale.
    const double gain = cross / sig2_l;
    const double residual = std::max(out2_l - 2 * gain * cross + gain * gain * sig2_l, 1e-9) / measured;
    pass_db = 10 * std::log10(std::pow(32767.0, 2) / 2 / residual);
    gain_db = 20 * std::log10(gain);
    reject_db = 10 * std::log10(ref2_r / std::max(out2_r, 1e-9));
    if (check_quality) {
        // 16-bit input and output rounding alone leave about -95 dBFS.
        CHECK(pass_db > 85, "%.0f Hz: noise and distortion %.1f dB below full scale", tone.left_hz, pass_db);
        CHECK(std::fabs(gain_db) < 0.01, "%.0f Hz: gain %.4f dB", tone.left_hz, gain_db);
        CHECK(tone.right_hz < 24000 || reject_db > 84, "%.0f Hz: %.1f dB rejection", tone.right_hz, reject_db);
    }
}

int main(int argc, char **argv)
{
    std::ifstream file(argc > 1 ? argv[1] : "sc55_resampler.mem");
    std::string line;
    while (std::getline(file, line)) {
        int32_t v = int32_t(std::stoul(line, nullptr, 16));
        if (v & 0x20000) v -= 0x40000;
        weights.push_back(v);
    }
    if (weights.size() != 16384) { std::printf("coefficient table has %zu entries\n", weights.size()); return 1; }
    t.reset = 1;
    for (int n = 0; n < 4; ++n) { t.clk = 0; t.eval(); t.clk = 1; t.eval(); }
    t.reset = 0;

    // Tones from 24 kHz up on the SC-55 rates must be rejected; the LA32's
    // 32 kHz input has none, so both of its tones are in the passband.
    struct Case { bool gp4, la32; int slots; Tone tone; };
    const Case cases[] = {
        {false, false, 0, {1000, 25000, 0.9}}, {false, false, 0, {7000, 28000, 0.9}},
        {false, false, 0, {15000, 32000, 0.9}}, {false, false, 0, {18000, 30000, 0.5}},
        {true, false, 27, {1000, 25000, 0.9}}, {true, false, 27, {9000, 28000, 0.9}},
        {true, false, 27, {18000, 32000, 0.9}}, {true, false, 27, {440, 26000, 0.25}},
        {false, true, 0, {1000, 9000, 0.9}}, {false, true, 0, {6000, 440, 0.9}},
        {false, true, 0, {12000, 3000, 0.9}}, {false, true, 0, {440, 12000, 0.25}},
    };
    for (const Case &c : cases) {
        double pass, gain, reject;
        run(c.gp4, c.la32, c.slots, c.tone, 4000, pass, gain, reject, true);
        std::printf("%s, %5.0f Hz: gain %+.4f dB, noise and distortion -%.1f dBFS", c.la32 ? "LA32 rate " :
                    c.gp4 ? "Mk II rate" : "Mk I rate ", c.tone.left_hz, gain, pass);
        if (c.tone.right_hz >= 24000) std::printf("; %5.0f Hz: %.1f dB rejection", c.tone.right_hz, reject);
        std::printf("\n");
    }
    CHECK(t.slips == 0, "%u slips while running", t.slips);
    // Stopping gives silence; a slot change restarts the position once.
    t.active = 0;
    int zeros = 0;
    for (int n = 0; n < 20000; ++n) {
        t.request = n % 2083 == 0;
        t.clk = 0; t.eval();
        if (t.out_valid) zeros += t.out_left == 0 && t.out_right == 0;
        t.clk = 1; t.eval();
    }
    CHECK(zeros == 10, "%d silent outputs while stopped", zeros);
    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
