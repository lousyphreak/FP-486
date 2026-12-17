// Checks the HDMI audio mix arithmetic. Random sources and CT1745 controls,
// including overdriven ones, must match a bit-exact C++ model computed from
// the documented curves. Then the curves themselves: every volume level
// against -62 dB to 0 dB in 2 dB steps with FM 12 dB above voice, line and
// CD, the output gain, bass and treble against the response of the designed
// shelves, the SB Pro filter, the voice input's coupling capacitor, the line
// and CD switches and saturation.
#include "Vaudio_mixer.h"
#include <algorithm>
#include <cinttypes>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>

static Vaudio_mixer t;
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::mt19937_64 rng(7);
static constexpr double RATE = 48000;

struct Controls {
    int master[2] = {31, 31}, voice[2] = {31, 31}, fm[2] = {31, 31}, line[2] = {31, 31}, cd[2] = {31, 31};
    bool line_switch[2] = {true, true}, cd_switch[2] = {true, true};
    int gain[2] = {0, 0}, treble[2] = {8, 8}, bass[2] = {8, 8};
    bool filter = false;
    bool mute = false;
};
struct Sources { int16_t speaker = 0, fm[2] = {}, voice[2] = {}, line[2] = {}, cd[2] = {}; };

// Curves from the documented steps.
static int64_t volume(int level) { return std::lround(32768 * std::pow(10.0, -(31 - level) / 10.0)); }
static double shelf_db(int level) { return level < 8 ? 2.0 * (level - 7) : 2.0 * (level - 8); }
static double shelf_g(int level) { return std::pow(10.0, shelf_db(level) / 20); }
static double pole(bool treble, int level)
{
    const double corner = treble ? 3500 * std::sqrt(shelf_g(level)) : 350 / std::sqrt(shelf_g(level));
    const double k = std::tan(M_PI * corner / RATE);
    return 2 * k / (1 + k);
}
static int64_t pole_q17(bool treble, int level) { return std::lround(pole(treble, level) * 131072); }
static int64_t shelf_q14(int level) { return std::lround((shelf_g(level) - 1) * 16384); }

static int64_t wrap(int64_t v, int bits) { return int64_t(uint64_t(v) << (64 - bits)) >> (64 - bits); }
static int64_t headroom(int64_t v) { return std::clamp<int64_t>(v, -(1 << 23), (1 << 23) - 1); }

// Bit-exact model of one channel.
struct Channel {
    int64_t voice_dc_q16 = 0, filtered_q6 = 0, previous = 0, bass_previous = 0, bass_lowpass = 0, treble_lowpass = 0;
    int16_t mix(const Controls &c, const Sources &s, int ch)
    {
        // The coupling capacitor: the voice input less its DC level.
        const int64_t coupled = s.voice[ch] - ((voice_dc_q16 + 32768) >> 16);
        voice_dc_q16 += ((int64_t(s.voice[ch]) << 16) - voice_dc_q16) >> 12;
        const int64_t error = wrap((coupled << 6) - filtered_q6, 24);
        filtered_q6 = wrap(filtered_q6 + ((11 * error) >> 5), 23);
        const int64_t voice = c.filter ? wrap(filtered_q6 >> 6, 17) : coupled;
        const int64_t sum = (int64_t(s.speaker) << 15) + 4 * s.fm[ch] * volume(c.fm[ch]) + voice * volume(c.voice[ch]) +
                            (c.line_switch[ch] ? s.line[ch] * volume(c.line[ch]) : 0) +
                            (c.cd_switch[ch] ? s.cd[ch] * volume(c.cd[ch]) : 0);
        const int64_t mixed = wrap((sum + 1024) >> 11, 24);
        const int64_t direct = c.mute ? 0 : wrap((mixed * volume(c.master[ch]) + 16384) >> 15, 24);
        bass_lowpass += (((direct + previous) >> 1) - (bass_lowpass >> 17)) * pole_q17(false, c.bass[ch]);
        previous = direct;
        const int64_t bass = headroom(direct + ((shelf_q14(c.bass[ch]) * (bass_lowpass >> 17) + 8192) >> 14));
        treble_lowpass += (((bass + bass_previous) >> 1) - (treble_lowpass >> 17)) * pole_q17(true, c.treble[ch]);
        bass_previous = bass;
        const int64_t treble = headroom(bass + ((shelf_q14(c.treble[ch]) * (bass - (treble_lowpass >> 17)) + 8192) >> 14));
        const int64_t out = ((treble << c.gain[ch]) + 8) >> 4;
        return int16_t(std::clamp<int64_t>(out, -32768, 32767));
    }
};

static Channel model[2];

static void cycle()
{
    t.clk = 0; t.eval(); t.clk = 1; t.eval();
    ++now;
}

static void reset()
{
    t.reset = 1;
    t.tick = 0;
    for (int n = 0; n < 16; ++n) cycle();
    t.reset = 0;
    model[0] = model[1] = Channel();
}

// One 48 kHz sample through the RTL and the model.
static std::pair<int16_t, int16_t> sample(const Controls &c, const Sources &s)
{
    t.speaker = s.speaker;
    t.pcm_filter = c.filter;
    t.board_mute = c.mute;
    t.line_switch = (c.line_switch[0] ? 1 : 0) | (c.line_switch[1] ? 2 : 0);
    t.cd_switch = (c.cd_switch[0] ? 1 : 0) | (c.cd_switch[1] ? 2 : 0);
    for (int ch = 0; ch < 2; ++ch) {
        t.fm[ch] = uint16_t(s.fm[ch]);
        t.voice[ch] = uint16_t(s.voice[ch]);
        t.line[ch] = uint16_t(s.line[ch]);
        t.cd[ch] = uint16_t(s.cd[ch]);
        t.cd_volume[ch] = c.cd[ch];
        t.master_volume[ch] = c.master[ch];
        t.voice_volume[ch] = c.voice[ch];
        t.fm_volume[ch] = c.fm[ch];
        t.line_volume[ch] = c.line[ch];
        t.output_gain[ch] = c.gain[ch];
        t.treble[ch] = c.treble[ch];
        t.bass[ch] = c.bass[ch];
    }
    t.tick = 1;
    cycle();
    t.tick = 0;
    for (int n = 0; n < 15; ++n) cycle();
    const int16_t l = int16_t(t.samples[0]), r = int16_t(t.samples[1]);
    const int16_t ml = model[0].mix(c, s, 0), mr = model[1].mix(c, s, 1);
    CHECK(l == ml && r == mr, "%d/%d, model %d/%d", l, r, ml, mr);
    return {l, r};
}

// Gain in dB of a sine through the voice input of one configuration.
static double tone_gain(Controls c, double hz, double amplitude, bool filter_check = false)
{
    reset();
    c.filter = filter_check;
    const int settle = 9600, measured = 9600;
    std::complex<double> in_acc = 0, out_acc = 0;
    for (int n = 0; n < settle + measured; ++n) {
        Sources s;
        const double x = amplitude * 32767 * std::sin(2 * M_PI * hz * n / RATE);
        s.voice[0] = s.voice[1] = int16_t(std::lround(x));
        const auto [l, r] = sample(c, s);
        (void)r;
        // The output trails the input by one sample of the pipeline: none.
        if (n >= settle) {
            const auto e = std::polar(1.0, -2 * M_PI * hz * n / RATE);
            in_acc += double(s.voice[0]) * e;
            out_acc += double(l) * e;
        }
    }
    return 20 * std::log10(std::abs(out_acc) / std::abs(in_acc));
}

// The designed digital response of the bass and treble shelves.
static double design_db(int bass, int treble, double hz)
{
    const std::complex<double> z1 = std::polar(1.0, -2 * M_PI * hz / RATE);
    auto lowpass = [&](double k) { return k / 2 * (1.0 + z1) / (1.0 - (1 - k) * z1); };
    const std::complex<double> b = 1.0 + (shelf_g(bass) - 1) * lowpass(pole(false, bass));
    const std::complex<double> tr = 1.0 + (shelf_g(treble) - 1) * (1.0 - lowpass(pole(true, treble)));
    return 20 * std::log10(std::abs(b * tr));
}

int main()
{
    reset();
    // Random sources and controls, with full-scale and overdriven mixes.
    {
        std::uniform_int_distribution<int> any16(-32768, 32767), level(0, 31), small(-2000, 2000);
        Controls c;
        Sources s;
        int saturated = 0;
        for (int n = 0; n < 200000; ++n) {
            if (n % 97 == 0) {
                for (int ch = 0; ch < 2; ++ch) {
                    c.master[ch] = rng() % 3 ? level(rng) : 31;
                    c.voice[ch] = level(rng);
                    c.fm[ch] = level(rng);
                    c.line[ch] = level(rng);
                    c.line_switch[ch] = rng() % 4 != 0;
                    c.cd[ch] = level(rng);
                    c.cd_switch[ch] = rng() % 4 != 0;
                    c.gain[ch] = int(rng() % 4);
                    c.treble[ch] = int(rng() % 16);
                    c.bass[ch] = int(rng() % 16);
                }
                c.filter = rng() % 2;
                c.mute = rng() % 16 == 0;
            }
            const int mode = n / 5000 % 4;
            for (int ch = 0; ch < 2; ++ch) {
                if (mode == 0) {
                    s.fm[ch] = int16_t(any16(rng));
                    s.voice[ch] = int16_t(any16(rng));
                    s.line[ch] = int16_t(any16(rng));
                    s.cd[ch] = int16_t(any16(rng));
                } else if (mode == 1) {
                    s.fm[ch] = int16_t(small(rng));
                    s.voice[ch] = int16_t(small(rng));
                    s.line[ch] = int16_t(small(rng));
                    s.cd[ch] = int16_t(small(rng));
                } else {
                    // Full-scale square waves: worst cases for the headroom.
                    const bool high = (n / (mode == 2 ? 40 : 3)) % 2;
                    s.fm[ch] = s.voice[ch] = s.line[ch] = s.cd[ch] = high ? 32767 : -32768;
                }
            }
            s.speaker = int16_t(mode == 0 ? small(rng) * 3 : 0);
            const auto [l, r] = sample(c, s);
            saturated += l == 32767 || l == -32768;
            (void)r;
        }
        std::printf("200000 random samples match the model, %d saturated\n", saturated);
    }

    // Each volume level of each source, with a steady input.
    {
        double worst = 0;
        for (int source = 0; source < 5; ++source) {
            for (int level = 0; level < 32; ++level) {
                reset();
                Controls c;
                Sources s;
                const int16_t in = source == 1 ? 5000 : 20000;
                if (source == 0) { c.voice[0] = c.voice[1] = level; s.voice[0] = s.voice[1] = in; }
                if (source == 1) { c.fm[0] = c.fm[1] = level; s.fm[0] = s.fm[1] = in; }
                if (source == 2) { c.line[0] = c.line[1] = level; s.line[0] = s.line[1] = in; }
                if (source == 3) { c.master[0] = c.master[1] = level; s.line[0] = s.line[1] = in; }
                if (source == 4) { c.cd[0] = c.cd[1] = level; s.cd[0] = s.cd[1] = in; }
                std::pair<int16_t, int16_t> out;
                // A steady voice level fades through the coupling capacitor,
                // so voice is measured on the first sample after reset.
                for (int n = 0; n < (source == 0 ? 1 : 50); ++n) out = sample(c, s);
                const double expected = in * (source == 1 ? 4 : 1) * std::pow(10.0, -2.0 * (31 - level) / 20);
                worst = std::max(worst, std::fabs(out.first - expected));
                CHECK(std::fabs(out.first - expected) < 1.0 && out.first == out.second,
                      "source %d level %d: %d, expected %.2f", source, level, out.first, expected);
            }
        }
        // The keyboard's Mute key silences the output.
        {
            reset();
            Controls c;
            Sources s;
            s.line[0] = s.line[1] = 30000;
            c.mute = true;
            std::pair<int16_t, int16_t> out;
            for (int n = 0; n < 50; ++n) out = sample(c, s);
            CHECK(out.first == 0 && out.second == 0, "muted: %d/%d", out.first, out.second);
        }
        std::printf("voice, FM (+12 dB), line, CD and master levels 0-31 within %.2f LSB of -62 dB to 0 dB in 2 dB "
                    "steps\n",
                    worst);
    }

    // Output gain and line switches.
    {
        for (int gain = 0; gain < 4; ++gain) {
            reset();
            Controls c;
            c.gain[0] = c.gain[1] = gain;
            Sources s;
            s.line[0] = 3000;
            s.line[1] = -3000;
            std::pair<int16_t, int16_t> out;
            for (int n = 0; n < 20; ++n) out = sample(c, s);
            CHECK(out.first == 3000 << gain && out.second == -(3000 << gain), "gain %d: %d/%d", gain, out.first, out.second);
        }
        reset();
        Controls c;
        c.line_switch[1] = false;
        Sources s;
        s.line[0] = s.line[1] = 12345;
        std::pair<int16_t, int16_t> out;
        for (int n = 0; n < 20; ++n) out = sample(c, s);
        CHECK(out.first == 12345 && out.second == 0, "line switches: %d/%d", out.first, out.second);
        reset();
        c = Controls();
        c.cd_switch[0] = false;
        s = Sources();
        s.cd[0] = s.cd[1] = -23456;
        for (int n = 0; n < 20; ++n) out = sample(c, s);
        CHECK(out.first == 0 && out.second == -23456, "CD switches: %d/%d", out.first, out.second);
        std::printf("output gain x1/x2/x4/x8 exact; line and CD switches gate each side\n");
    }

    // Bass and treble against the designed shelves.
    {
        double worst = 0;
        // Each fits a whole number of cycles in the 0.2 s measurement.
        const double freqs[] = {40, 100, 350, 1000, 3500, 10000, 20000};
        std::printf("bass and treble gain in dB at");
        for (double f : freqs) std::printf(" %7.0f", f);
        std::printf(" Hz\n");
        for (int which = 0; which < 2; ++which) {
            for (int level : {0, 4, 7, 8, 11, 15}) {
                Controls c;
                (which ? c.treble : c.bass)[0] = (which ? c.treble : c.bass)[1] = level;
                std::printf("  %s %2d (%+3.0f dB):", which ? "treble" : "bass  ", level, shelf_db(level));
                for (double f : freqs) {
                    const double g = tone_gain(c, f, 0.15);
                    const double d = design_db(which ? 8 : level, which ? level : 8, f);
                    worst = std::max(worst, std::fabs(g - d));
                    CHECK(std::fabs(g - d) < 0.05, "%s %d at %.0f Hz: %.3f dB, design %.3f dB",
                          which ? "treble" : "bass", level, f, g, d);
                    std::printf(" %+7.2f", g);
                }
                std::printf("\n");
            }
        }
        // Both at once, with a cut against a boost.
        Controls c;
        c.bass[0] = c.bass[1] = 15;
        c.treble[0] = c.treble[1] = 2;
        for (double f : {50.0, 1000.0, 12000.0}) {
            const double g = tone_gain(c, f, 0.1), d = design_db(15, 2, f);
            worst = std::max(worst, std::fabs(g - d));
            CHECK(std::fabs(g - d) < 0.05, "bass 15 treble 2 at %.0f Hz: %.3f dB, design %.3f dB", f, g, d);
        }
        std::printf("tone controls within %.3f dB of the designed shelves\n", worst);
    }

    // The SB Pro output filter: one pole with a = 11/32.
    {
        Controls c;
        std::printf("SB Pro filter:");
        for (double f : {1000.0, 3200.0, 8000.0, 16000.0}) {
            const double g = tone_gain(c, f, 0.5, true);
            const std::complex<double> z1 = std::polar(1.0, -2 * M_PI * f / RATE);
            const double d = 20 * std::log10(std::abs((11.0 / 32) / (1.0 - (21.0 / 32) * z1)));
            CHECK(std::fabs(g - d) < 0.05, "filter at %.0f Hz: %.3f dB, design %.3f dB", f, g, d);
            std::printf(" %.0f Hz %+.2f dB", f, g);
        }
        std::printf("\n");
    }

    // The coupling capacitor: a held DAC level fades to silence, a step
    // passes at once, and 20 Hz loses less than 0.05 dB.
    {
        reset();
        Controls c;
        Sources s;
        s.voice[0] = -13048;
        s.voice[1] = 32767;
        std::pair<int16_t, int16_t> out = sample(c, s);
        CHECK(out.first == -13048 && out.second == 32767, "voice step: %d/%d", out.first, out.second);
        for (int n = 1; n < 4096; ++n) out = sample(c, s);
        const int16_t after_85ms = out.first;
        for (int n = 4096; n < 48000; ++n) out = sample(c, s);
        CHECK(out.first == 0 && out.second == 0, "held voice level after 1 s: %d/%d", out.first, out.second);
        CHECK(std::abs(after_85ms + 13048 / M_E) < 300, "held level after 85 ms: %d", after_85ms);
        // Back to zero from the held level: the swing needs the 17th bit.
        s.voice[0] = s.voice[1] = -32768;
        for (int n = 0; n < 48000; ++n) out = sample(c, s);
        s.voice[0] = s.voice[1] = 32767;
        out = sample(c, s);
        CHECK(out.first == 32767 && out.second == 32767, "full-scale swing from a held level: %d/%d", out.first, out.second);
        const double g = tone_gain(Controls(), 20, 0.5);
        CHECK(g > -0.05 && g < 0.01, "voice at 20 Hz: %.3f dB", g);
        std::printf("voice coupling: a held level of -13048 is %d after 85 ms and 0 after 1 s; 20 Hz %+.3f dB\n",
                    after_85ms, g);
    }

    // Overdrive saturates without wrapping, through the largest boosts.
    {
        reset();
        Controls c;
        for (int ch = 0; ch < 2; ++ch) { c.gain[ch] = 3; c.bass[ch] = 15; c.treble[ch] = 15; }
        int wrong = 0;
        for (int n = 0; n < 4800; ++n) {
            Sources s;
            const int16_t v = (n / 24) % 2 ? 32767 : -32768;
            s.speaker = v;
            for (int ch = 0; ch < 2; ++ch) s.fm[ch] = s.voice[ch] = s.line[ch] = s.cd[ch] = v;
            const auto [l, r] = sample(c, s);
            if (n % 24 == 23) wrong += (v > 0) != (l > 0) || (v > 0) != (r > 0);
        }
        CHECK(wrong == 0, "%d saturated samples with the wrong sign", wrong);
        std::printf("overdrive x8 with full bass and treble saturates with the right sign\n");
    }

    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
