// Drives the Sound Blaster resampler from a model of the DSP's output timing:
// a 32-bit phase accumulator in the 100 MHz clock whose wraps time the frames,
// with dac_phase its top 16 bits. Requests come at 48 kHz. Every output must
// match a bit-exact C++ model of the resampler.
//
// Tones at the DSP's typical rates and at random rates measure passband gain,
// noise and distortion against the ideal waveform, and the level of the first
// images above the input Nyquist frequency. A sweep, rate changes and
// misaligned dac_valid and dac_phase are compared with the ideal waveform
// too. Gaps between DMA blocks, pauses, the end of a stream and a restart are
// compared with an ideal interpolation of what the DSP outputs at each wrap
// of its accumulator, where a gap repeats the held value. Direct DAC writes
// must reach the output unfiltered, and a DSP whose accumulator stops or
// restarts at each block must still give a continuous output.
#include "Vsb_resampler.h"
#include <algorithm>
#include <cinttypes>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <fstream>
#include <functional>
#include <random>
#include <string>
#include <vector>

static Vsb_resampler t;
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL line %d at %" PRIu64 ": ", __LINE__, now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static constexpr double CLOCK_HZ = 100e6;
static constexpr int TAPS = 128, DELAY = 66, HOLD_COUNT = TAPS + 4, GUARD = 4;
static std::vector<int32_t> table;
static std::mt19937_64 rng(1);

struct Inputs {
    bool valid = false, streaming = false, muted = false, request = false;
    int16_t left = 0, right = 0;
    uint16_t phase = 0;
};

// Bit-exact model of sb_resampler, clocked like the RTL.
struct Model {
    uint32_t history[256] = {};
    uint16_t count = 0;
    unsigned fresh = 0, copies = HOLD_COUNT;
    uint32_t held = 0, value_q = 0;
    bool locked = false, lock_broken = false, refill = false;
    uint32_t since_frame = 0x1ffff;
    unsigned phase_q = 0, wraps = 0;
    enum { IDLE, WAIT, DECIDE, SETUP } state = IDLE;
    int wait_count = 0;
    uint16_t phase_s = 0, count_s = 0;
    bool recent_s = false;
    uint64_t position = 0;   // 40 bits: index and a 24-bit fraction
    int64_t offset = 0;
    uint32_t step = 0x800000;
    unsigned settle = 0;
    bool was_locked = false;
    std::deque<std::pair<int16_t, int16_t>> out;

    static int16_t saturate(int64_t v)
    {
        const int64_t r = (v + (1 << 20)) >> 21;
        return int16_t(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
    void filter()
    {
        const uint16_t n = uint16_t((position >> 24) - DELAY);
        const uint16_t base = uint16_t(n - (TAPS / 2 - 1));
        const uint16_t age0 = uint16_t(count - 1 - base);
        const int phase = position >> 16 & 255, frac = position >> 8 & 255;
        int64_t sum_l = 0, sum_r = 0;
        for (int j = 0; j < TAPS; ++j) {
            const bool stale = uint16_t(age0 - j) >= fresh;
            const uint32_t s = stale ? held : history[(base + j) & 255];
            const bool right = j >= 64;
            const int distance = right ? j & 63 : 63 - (j & 63);
            const int ia = right ? (distance + 1) * 256 - phase : distance * 256 + phase;
            const int ib = right ? ia - 1 : ia + 1;
            const int32_t a = ia >= 16384 ? 0 : table[ia], b = ib >= 16384 ? 0 : table[ib];
            const int32_t w = a + int32_t((int64_t(b - a) * frac) >> 8);
            sum_l += int64_t(int16_t(s >> 16)) * w;
            sum_r += int64_t(int16_t(s)) * w;
        }
        out.emplace_back(saturate(sum_l), saturate(sum_r));
    }
    void clock(const Inputs &in)
    {
        const uint32_t value = in.muted ? 0 : uint32_t(uint16_t(in.left)) << 16 | uint16_t(in.right);
        const bool frame = in.valid && in.streaming;
        const bool wrap = phase_q == 3 && in.phase >> 14 == 0;
        const bool missed = (wraps >> (GUARD - 1) & 1) && since_frame > 2 * GUARD;
        const bool unlock = !in.streaming || missed || since_frame == 0x1ffff;
        const bool hold = !locked && copies >= unsigned(HOLD_COUNT);
        const uint16_t frames_after = uint16_t(count - count_s), latest_s = uint16_t(count_s - 1);
        const uint16_t frame_used = frames_after != 0 && !(phase_s >> 15) ? uint16_t(latest_s + 1) :
                                    recent_s && (phase_s >> 15) ? uint16_t(latest_s - 1) : latest_s;
        constexpr uint64_t MASK = (uint64_t(1) << 40) - 1;
        auto sign40 = [](uint64_t v) { return int64_t(v << 24) >> 24; };
        const uint64_t dsp_position = uint64_t(frame_used) << 24 | uint64_t(phase_s) << 8;
        const uint64_t free_step = std::max<uint32_t>(step, 0x100000);
        const uint64_t free_position = (position + free_step) & MASK;
        const int64_t gap = sign40((free_position - dsp_position) & MASK);
        const int64_t new_offset = std::clamp<int64_t>(gap, -0x2000000, 0xffffff);
        const bool resume = !was_locked || lock_broken;
        const uint64_t locked_position = (dsp_position + uint64_t(offset)) & MASK;
        const uint64_t advance = (locked_position - position) & MASK;
        const uint32_t measured = advance >> 24 ? 0xffffff : uint32_t(advance);
        const int64_t whole = (offset + 0x800000) & ~int64_t(0xffffff);
        const int64_t slewed = offset < whole - 256 ? offset + 256 : offset > whole + 256 ? offset - 256 : whole;
        const bool due = !locked && !hold && int16_t(uint16_t((free_position >> 24) - count)) >= 0;
        const bool hold_next = !locked && (copies >= unsigned(HOLD_COUNT) || (due && copies == unsigned(HOLD_COUNT - 1)));
        // The RTL pipelines this arithmetic and decides only when no frame
        // has changed it for three clocks, so it equals the values here.
        const bool decide = state == DECIDE && !frame && since_frame >= 3;
        const bool append = decide && due;
        if (state == SETUP) filter();

        // Registers.
        if (frame || append) history[count & 255] = value;
        const bool old_locked = locked;
        const uint32_t old_value_q = value_q;
        const bool old_refill = refill;
        value_q = value;
        phase_q = in.phase >> 14;
        wraps = (wraps << 1 | wrap) & ((1 << GUARD) - 1);
        const uint32_t old_since = since_frame;
        since_frame = frame ? 0 : since_frame + (since_frame != 0x1ffff);
        const uint16_t old_count = count;
        if (frame) {
            ++count;
            copies = 0;
            locked = true;
            if (hold) {
                held = old_value_q;
                fresh = 1;
                refill = true;
            } else if (fresh != 255)
                ++fresh;
        } else {
            if (append) {
                ++count;
                if (copies != unsigned(HOLD_COUNT)) ++copies;
                if (fresh != 255) ++fresh;
            }
            if (unlock) locked = false;
        }
        if (old_locked && !frame && unlock)
            lock_broken = true;
        else if (decide)
            lock_broken = false;
        if (decide) refill = false;
        switch (state) {
        case IDLE:
            if (in.request) {
                phase_s = in.phase;
                count_s = old_count;
                recent_s = old_since <= unsigned(GUARD);
                wait_count = GUARD - 1;
                state = WAIT;
            }
            break;
        case WAIT:
            if (wait_count-- == 0) state = DECIDE;
            break;
        case DECIDE:
            if (!decide) break;
            was_locked = old_locked;
            if (old_locked) {
                if (old_refill) {
                    offset = 0;
                    position = dsp_position;
                    settle = 0;
                } else if (resume) {
                    offset = new_offset;
                    position = (dsp_position + uint64_t(new_offset)) & MASK;
                } else {
                    offset = slewed;
                    position = (dsp_position + uint64_t(slewed)) & MASK;
                    step = (step + uint32_t(int32_t(measured - step) >> settle)) & 0xffffff;
                    if (settle != 6) ++settle;
                }
            } else
                position = free_position;
            if (hold_next) {
                out.emplace_back(int16_t(value >> 16), int16_t(value));
                state = IDLE;
            } else
                state = SETUP;
            break;
        case SETUP:
            state = IDLE;
            break;
        }
    }
};

static double exact_kernel(double tau)
{
    const double x = 2 * tau / TAPS;
    if (std::fabs(x) >= 1) return 0;
    const double c = 0.475;
    const double sinc = tau == 0 ? 1 : std::sin(2 * M_PI * c * tau) / (2 * M_PI * c * tau);
    return 2 * c * sinc * std::cyl_bessel_i(0.0, 10.0 * std::sqrt(1 - x * x)) / std::cyl_bessel_i(0.0, 10.0);
}

// The exact kernel every 1/4096 sample, interpolated: errors near -140 dB.
static double kernel(double tau)
{
    static std::vector<double> dense;
    if (dense.empty())
        for (int i = 0; i <= TAPS / 2 * 4096 + 1; ++i) dense.push_back(exact_kernel(i / 4096.0));
    const double a = std::fabs(tau) * 4096;
    const size_t i = size_t(a);
    if (i >= dense.size() - 1) return 0;
    return dense[i] + (dense[i + 1] - dense[i]) * (a - double(i));
}

// The DSP's output timing. Each wrap of the accumulator is one entry of the
// ideal output: a new frame while a block streams, the held value otherwise.
struct Dsp {
    uint32_t acc = 0, increment = 0;
    bool running = true;      // accumulator runs between blocks
    bool streaming = false, muted = false;
    int64_t block_left = 0;   // frames left in the current block
    int lag = 0;              // > 0: dac_valid lags dac_phase; < 0: leads
    std::function<std::pair<int16_t, int16_t>(int64_t)> source;
    int64_t data_index = 0;
    int16_t left = 0, right = 0;
    std::vector<int16_t> grid_left, grid_right;   // one entry per wrap
    bool stream_valid = false;                    // a block's last frame this cycle
    bool direct = false;                          // a direct DAC write this cycle
    int16_t direct_left = 0, direct_right = 0;
    struct Raw { bool valid; int16_t l, r; uint16_t phase; };
    std::deque<Raw> pipe;
    // The exact position each cycle, to match a dac_phase that lags.
    std::deque<double> positions;

    void set_rate(double hz) { increment = uint32_t(std::llround(hz * 4294967296.0 / CLOCK_HZ)); }
    double rate() const { return increment * CLOCK_HZ / 4294967296.0; }
    void start_block(int64_t frames)
    {
        streaming = true;
        block_left = frames;
    }
    // Advances one clock and returns the DSP's outputs for this cycle.
    Inputs clock()
    {
        Raw raw{false, left, right, uint16_t(acc >> 16)};
        if (direct) {
            left = direct_left;
            right = direct_right;
            raw = {true, left, right, uint16_t(acc >> 16)};
            direct = false;
        }
        if (running) {
            const uint32_t next = acc + increment;
            const bool wrap = next < acc;
            acc = next;
            raw.phase = uint16_t(acc >> 16);
            if (wrap) {
                if (streaming && block_left > 0) {
                    std::tie(left, right) = source(data_index);
                    raw = {true, left, right, raw.phase};
                    ++data_index;
                    if (--block_left == 0) streaming = false;
                    stream_valid = true;
                }
                grid_left.push_back(muted ? 0 : left);
                grid_right.push_back(muted ? 0 : right);
            }
        }
        // Keep streaming high through the cycle of the block's last frame.
        const bool stream_out = streaming || stream_valid;
        stream_valid = false;
        // Misalign dac_valid and the data against dac_phase.
        pipe.push_back(raw);
        while (pipe.size() > size_t(std::abs(lag)) + 1) pipe.pop_front();
        const Raw &late = pipe.front(), &cur = pipe.back();
        const Raw &frame = lag > 0 ? late : cur, &phase = lag < 0 ? late : cur;
        positions.push_back(double(grid_left.size()) - 1 + acc / 4294967296.0);
        while (positions.size() > size_t(std::abs(lag)) + 1) positions.pop_front();
        Inputs in;
        in.valid = frame.valid;
        in.left = frame.l;
        in.right = frame.r;
        in.phase = phase.phase;
        in.streaming = stream_out || (lag > 0 && frame.valid);
        in.muted = muted;
        return in;
    }
    // Exact position of the newest grid entry plus the elapsed fraction, as
    // dac_phase reports it.
    double grid_position() const { return lag < 0 ? positions.front() : positions.back(); }
    // Ideal band-limited interpolation of the grid entries, with `before`
    // ahead of the first entry.
    std::pair<double, double> ideal(double x, std::pair<int16_t, int16_t> before) const
    {
        const int64_t n = int64_t(std::floor(x));
        const double phi = x - n;
        double l = 0, r = 0;
        for (int k = -(TAPS / 2 - 1); k <= TAPS / 2; ++k) {
            const int64_t i = n + k;
            const double w = kernel(k - phi);
            const bool known = i >= 0 && i < int64_t(grid_left.size());
            l += w * (known ? grid_left[i] : before.first);
            r += w * (known ? grid_right[i] : before.second);
        }
        return {l, r};
    }
};

static Model model;
static int64_t compared = 0;

// One clock of the RTL and the model with the same inputs. Returns true with
// the RTL's output when one is valid in this cycle.
static bool clock(const Inputs &in, int16_t &l, int16_t &r)
{
    t.dac_valid = in.valid;
    t.dac_left = in.left;
    t.dac_right = in.right;
    t.dac_phase = in.phase;
    t.dac_streaming = in.streaming;
    t.dac_muted = in.muted;
    t.request = in.request;
    t.clk = 0;
    t.eval();
    model.clock(in);
    t.clk = 1;
    t.eval();
    ++now;
    if (!t.out_valid) return false;
    l = int16_t(t.out_left);
    r = int16_t(t.out_right);
    if (model.out.empty()) {
        CHECK(false, "RTL output without a model output");
        return true;
    }
    const auto [ml, mr] = model.out.front();
    model.out.pop_front();
    CHECK(l == ml && r == mr, "output %" PRId64 ": %d/%d, model %d/%d", compared, l, r, ml, mr);
    ++compared;
    return true;
}

// 48 kHz requests with a clock of jitter, as from the HDMI side.
struct Requests {
    uint64_t start = now, count = 0, due = 0;
    bool next()
    {
        if (due == 0) due = start + 1;
        if (now + 1 < due) return false;
        ++count;
        due = start + uint64_t(std::llround(double(count) * CLOCK_HZ / 48000)) + rng() % 3;
        return true;
    }
};

struct Output { int16_t l, r; double x; std::pair<double, double> ideal; Inputs at_decide; };

// Runs the DSP and requests, collecting outputs with their true positions.
// `event` runs before each cycle and may change the DSP.
static std::vector<Output> run(Dsp &dsp, int outputs, const std::function<void(Dsp &, int)> &event,
                               std::pair<int16_t, int16_t> before = {0, 0}, bool ideal = true)
{
    std::vector<Output> result;
    Requests requests;
    std::deque<std::pair<double, std::pair<double, double>>> pending;
    std::deque<Inputs> recent;
    while (int(result.size()) < outputs) {
        event(dsp, int(result.size()));
        Inputs in = dsp.clock();
        in.request = requests.next();
        if (in.request) {
            const double x = dsp.grid_position() - DELAY;
            pending.emplace_back(x, ideal ? dsp.ideal(x, before) : std::make_pair(0.0, 0.0));
        }
        recent.push_back(in);
        if (recent.size() > 8) recent.pop_front();
        int16_t l, r;
        if (clock(in, l, r)) {
            if (pending.empty()) { CHECK(false, "output without a request"); continue; }
            // Hold outputs take the DAC value at the decision, in this clock.
            result.push_back({l, r, pending.front().first, pending.front().second, recent.back()});
            pending.pop_front();
        }
    }
    return result;
}

// Resets the RTL with idle inputs, which leave it in the model's reset state.
static void reset()
{
    t.reset = 1;
    t.dac_valid = t.dac_streaming = t.dac_muted = t.request = 0;
    t.dac_left = t.dac_right = t.dac_phase = 0;
    for (int n = 0; n < 8; ++n) {
        t.clk = 0; t.eval(); t.clk = 1; t.eval();
    }
    t.reset = 0;
    model = Model();
}

// Gain, noise and distortion, and image levels of one channel's tone.
struct Quality { double gain_db, noise_db, image_db; };

static Quality measure(const std::vector<Output> &outs, size_t first, bool right, double amplitude, double tone,
                       double input_hz, const std::function<double(double)> &ideal_at)
{
    double cross = 0, sig2 = 0, out2 = 0;
    size_t n = 0;
    for (size_t i = first; i < outs.size(); ++i) {
        const double ideal = ideal_at(outs[i].x);
        const double o = right ? outs[i].r : outs[i].l;
        cross += o * ideal;
        sig2 += ideal * ideal;
        out2 += o * o;
        ++n;
    }
    const double gain = cross / sig2;
    const double residual = std::max(out2 - 2 * gain * cross + gain * gain * sig2, 1e-9) / n;
    // The images of the tone at input_hz -/+ tone_hz, as heard at 48 kHz.
    double image = 0;
    for (double image_hz : {input_hz - tone * input_hz, input_hz + tone * input_hz}) {
        std::complex<double> acc = 0;
        for (size_t i = first; i < outs.size(); ++i) {
            const double o = right ? outs[i].r : outs[i].l;
            const double res = o - gain * ideal_at(outs[i].x);
            acc += res * std::polar(1.0, -2 * M_PI * image_hz * double(i) / 48000);
        }
        image = std::max(image, 2 * std::abs(acc) / double(outs.size() - first));
    }
    return {20 * std::log10(gain), 10 * std::log10(std::pow(32767.0, 2) / 2 / residual),
            20 * std::log10(std::max(image, 1e-9) / (amplitude * 32767))};
}

// Tones on both channels at one rate, streamed from the hold.
static void tone_test(double rate_hz, double tone_l, double tone_r, double amplitude, int lag, double &worst_noise,
                      double &worst_gain, double &worst_image, bool print)
{
    reset();
    Dsp dsp;
    dsp.set_rate(rate_hz);
    dsp.lag = lag;
    dsp.acc = uint32_t(rng());
    const double input_hz = dsp.rate();
    auto value = [&](double tone, double index) { return amplitude * 32767 * std::sin(2 * M_PI * tone * index + 0.3); };
    dsp.source = [&](int64_t i) {
        return std::make_pair(int16_t(std::lround(value(tone_l, double(i)))), int16_t(std::lround(value(tone_r, double(i)))));
    };
    int64_t first_frame = -1;
    const int settle = int(std::ceil((TAPS + 8) * 48000 / input_hz)) + 50;
    const int outputs = settle + 3000;
    // Let the accumulator run for a while before the stream starts.
    auto outs = run(dsp, outputs, [&](Dsp &d, int produced) {
        if (produced == 20 && !d.streaming && first_frame < 0) {
            d.start_block(1 << 30);
            first_frame = int64_t(d.grid_left.size());
        }
    }, {0, 0}, false);
    for (int side = 0; side < 2; ++side) {
        const double tone = side ? tone_r : tone_l;
        const auto q = measure(outs, settle, side, amplitude, tone, input_hz,
                               [&](double x) { return value(tone, x - double(first_frame)); });
        worst_noise = std::min(worst_noise, q.noise_db);
        worst_gain = std::max(worst_gain, std::fabs(q.gain_db));
        if (tone > 0.4) worst_image = std::max(worst_image, q.image_db);
        if (print)
            std::printf("%8.1f Hz, tone %5.3f fs (%7.1f Hz): gain %+.4f dB, noise and distortion -%.1f dBFS, "
                        "images %.1f dB\n", input_hz, tone, tone * input_hz, q.gain_db, q.noise_db, q.image_db);
        CHECK(std::fabs(q.gain_db) < 0.01, "%.1f Hz tone %.3f: gain %.4f dB", input_hz, tone, q.gain_db);
        CHECK(q.noise_db > 86, "%.1f Hz tone %.3f: noise and distortion -%.1f dBFS", input_hz, tone, q.noise_db);
        CHECK(q.image_db < -90, "%.1f Hz tone %.3f: images %.1f dB", input_hz, tone, q.image_db);
    }
}

// Error of every output against the ideal interpolation of the grid entries.
static double grid_error(const std::vector<Output> &outs, size_t first, double &max_error)
{
    double err2 = 0;
    max_error = 0;
    for (size_t i = first; i < outs.size(); ++i) {
        for (int side = 0; side < 2; ++side) {
            const double e = (side ? outs[i].r : outs[i].l) - (side ? outs[i].ideal.second : outs[i].ideal.first);
            err2 += e * e;
            max_error = std::max(max_error, std::fabs(e));
        }
    }
    return 10 * std::log10(std::pow(32767.0, 2) / 2 / std::max(err2 / (2 * (outs.size() - first)), 1e-9));
}

int main(int argc, char **argv)
{
    std::ifstream file(argc > 1 ? argv[1] : "sb_resampler.mem");
    std::string line;
    while (std::getline(file, line)) {
        int32_t v = int32_t(std::stoul(line, nullptr, 16));
        if (v & 0x200000) v -= 0x400000;
        table.push_back(v);
    }
    if (table.size() != 16384) { std::printf("coefficient table has %zu entries\n", table.size()); return 1; }
    reset();

    // Tones at the usual rates and at random ones: 0.05 to 0.45 of the input rate.
    {
        double noise = 1e9, gain = 0, image = -1e9;
        std::vector<double> rates = {4000, 5512, 8000, 11025, 15000, 22050, 32000, 44100, 45454};
        std::uniform_real_distribution<double> random_rate(3906, 46000);
        for (int n = 0; n < 6; ++n) rates.push_back(random_rate(rng));
        for (double rate : rates) {
            tone_test(rate, 0.05, 0.45, 0.9, 0, noise, gain, image, true);
            tone_test(rate, 0.2, 0.35, 0.9, 0, noise, gain, image, true);
        }
        std::printf("tones: gain within %.4f dB, noise and distortion below -%.1f dBFS, images below %.1f dB\n",
                    gain, noise, image);
        // dac_valid up to three clocks before or after dac_phase.
        double lag_noise = 1e9, lag_gain = 0, lag_image = -1e9;
        for (int lag : {-3, -2, -1, 1, 2, 3})
            tone_test(lag & 1 ? 44100 : 22050, 0.1, 0.4, 0.9, lag, lag_noise, lag_gain, lag_image, false);
        std::printf("misaligned dac_valid: gain within %.4f dB, noise and distortion below -%.1f dBFS\n",
                    lag_gain, lag_noise);
    }

    // A sweep from 0.01 to 0.45 of the input rate, with rate changes on the way.
    {
        reset();
        Dsp dsp;
        dsp.set_rate(22050);
        const double frames = 22050 * 0.5;
        auto phase = [&](double i) { return 2 * M_PI * (0.01 * i + 0.44 * i * i / (2 * frames)); };
        dsp.source = [&](int64_t i) {
            const int16_t v = int16_t(std::lround(0.9 * 32767 * std::sin(phase(double(i)))));
            return std::make_pair(v, int16_t(-v));
        };
        int64_t first_frame = -1;
        auto outs = run(dsp, 24000, [&](Dsp &d, int produced) {
            if (produced == 10 && first_frame < 0) {
                d.start_block(int64_t(frames));
                first_frame = int64_t(d.grid_left.size());
            }
            // The accumulator keeps its phase when the rate changes.
            if (produced == 6000) d.set_rate(11025);
            if (produced == 9000) d.set_rate(44100);
            if (produced == 12000) d.set_rate(31000);
        }, {0, 0}, false);
        double err2 = 0, sig2 = 0;
        int n = 0;
        for (const auto &o : outs) {
            const double i = o.x - double(first_frame);
            if (i < TAPS || i > frames - TAPS) continue;
            const double ideal = 0.9 * 32767 * std::sin(phase(i));
            err2 += std::pow(o.l - ideal, 2) + std::pow(o.r + ideal, 2);
            sig2 += 2 * ideal * ideal;
            ++n;
        }
        const double snr = 10 * std::log10(sig2 / err2);
        std::printf("sweep 0.01-0.45 fs with rate changes 22050/11025/44100/31000 Hz: signal to error %.1f dB\n", snr);
        CHECK(snr > 84, "sweep: signal to error %.1f dB", snr);
    }

    // Single-cycle blocks with gaps between them, a pause, the end of the
    // stream and a restart, with the accumulator running throughout.
    for (double rate : {8000.0, 22050.0, 44100.0}) {
        reset();
        Dsp dsp;
        dsp.set_rate(rate);
        dsp.acc = uint32_t(rng());
        const double tone = 0.037;
        dsp.source = [&](int64_t i) {
            const int16_t l = int16_t(std::lround(0.7 * 32767 * std::sin(2 * M_PI * tone * double(i))));
            const int16_t r = int16_t(std::lround(0.5 * 32767 * std::cos(2 * M_PI * 3.1 * tone * double(i))));
            return std::make_pair(l, r);
        };
        const int64_t block = int64_t(rate / 40);   // 25 ms blocks
        int stage = 0;
        uint64_t resume_at = 0;
        std::uniform_int_distribution<int> gap_cycles(200, int(3 * CLOCK_HZ / rate));
        auto outs = run(dsp, 48000 / 2, [&](Dsp &d, int produced) {
            if (stage == 0 && produced == 10) { d.start_block(block); stage = 1; }
            else if (stage == 1 && !d.streaming && resume_at == 0) {
                // The IRQ handler starts the next block after a short gap.
                resume_at = now + gap_cycles(rng);
            } else if (stage == 1 && resume_at && now >= resume_at) {
                resume_at = 0;
                d.start_block(block);
                if (produced > 48000 / 8) stage = 2;
            } else if (stage == 2 && produced > 48000 / 6) {
                // A 5 ms pause: streaming stays high, frames stop.
                d.block_left = 0;
                d.streaming = true;
                resume_at = now + uint64_t(0.005 * CLOCK_HZ);
                stage = 3;
            } else if (stage == 3 && now >= resume_at) {
                d.block_left = int64_t(rate / 20);
                stage = 4;
            } else if (stage == 4 && !d.streaming && produced > 48000 / 5 && resume_at < now) {
                // Stream end, hold for 40 ms, then restart from the hold.
                resume_at = now + uint64_t(0.04 * CLOCK_HZ);
                stage = 5;
            } else if (stage == 5 && now >= resume_at) {
                d.start_block(1 << 30);
                stage = 6;
            }
        });
        double max_error;
        const double snr = grid_error(outs, 10, max_error);
        std::printf("%5.0f Hz blocks with gaps, a pause, an end and a restart: signal to error %.1f dB, "
                    "largest error %.1f LSB\n", rate, snr, max_error);
        CHECK(snr > 84 && max_error < 20, "%.0f Hz gaps: signal to error %.1f dB, largest error %.1f", rate, snr,
              max_error);
    }

    // A stream that ends with a nonzero value, settles on it, then direct
    // DAC writes, which the output follows at once, then a stream from there.
    {
        reset();
        Dsp dsp;
        dsp.set_rate(11025);
        dsp.source = [&](int64_t i) { return std::make_pair(int16_t(1000 + 40 * i), int16_t(-2000 - 30 * i)); };
        int stage = 0;
        std::uniform_int_distribution<int> value(-32768, 32767);
        int hold_outputs = 0, direct_outputs = 0, direct_matches = 0;
        int largest_step = 0;
        int64_t direct_until = 0, restart = 0;
        int16_t last_left = 0, last_right = 0;
        auto outs = run(dsp, 48000 / 2, [&](Dsp &d, int produced) {
            if (stage == 0 && produced == 5) { d.start_block(300); stage = 1; }
            else if (stage == 1 && produced == 7000) stage = 2;
            else if (stage == 2 && rng() % 700 == 0) {
                d.direct = true;
                d.direct_left = int16_t(value(rng));
                d.direct_right = int16_t(value(rng));
                if (produced > 14000) { stage = 3; direct_until = produced; }
            } else if (stage == 3 && produced > direct_until + 50) {
                d.start_block(1 << 30);
                restart = produced;
                last_left = d.left;
                last_right = d.right;
                stage = 4;
            }
        }, {0, 0}, false);
        for (size_t i = 1; i < outs.size(); ++i) {
            if (i < 7000) {
                if (i > 1000) largest_step = std::max(largest_step, std::abs(outs[i].l - outs[i - 1].l));
                if (i > 5000) hold_outputs += outs[i].l == int16_t(1000 + 40 * 299) && outs[i].r == int16_t(-2000 - 30 * 299);
            } else if (i > 7010 && i < 14000) {
                ++direct_outputs;
                direct_matches += outs[i].l == outs[i].at_decide.left && outs[i].r == outs[i].at_decide.right;
            }
        }
        std::printf("end of stream: largest step %d LSB, %d of 1999 outputs hold the last value exactly; "
                    "direct writes: %d of %d outputs follow at once\n", largest_step, hold_outputs, direct_matches,
                    direct_outputs);
        CHECK(largest_step < 30, "largest step %d at the end of a stream", largest_step);
        CHECK(hold_outputs == 1999, "%d hold outputs", hold_outputs);
        CHECK(direct_matches == direct_outputs, "%d of %d direct outputs", direct_matches, direct_outputs);
        // A stream from the hold starts at the held value.
        int restart_error = 0;
        for (int64_t i = restart; i < restart + 20; ++i)
            restart_error = std::max({restart_error, std::abs(outs[i].l - last_left), std::abs(outs[i].r - last_right)});
        std::printf("stream from a direct value: first 20 outputs within %d LSB of it\n", restart_error);
        CHECK(restart_error <= 2, "restart error %d", restart_error);
    }

    // DSPs whose accumulator stops between blocks, or restarts at each block:
    // the output must stay continuous and settle on the held value.
    for (int variant = 0; variant < 2; ++variant) {
        reset();
        Dsp dsp;
        dsp.set_rate(variant ? 15000 : 22050);
        const double tone = 0.011;
        dsp.source = [&](int64_t i) {
            const int16_t v = int16_t(std::lround(0.8 * 32767 * std::sin(2 * M_PI * tone * double(i))));
            return std::make_pair(v, int16_t(v / 2));
        };
        const int64_t block = int64_t(dsp.rate() / 30);
        uint64_t resume_at = 0;
        int blocks = 0;
        std::uniform_int_distribution<int> gap_cycles(500, 20000);
        auto outs = run(dsp, 48000 / 3, [&](Dsp &d, int produced) {
            if (produced == 10 && blocks == 0) { d.start_block(block); blocks = 1; }
            else if (blocks && !d.streaming && resume_at == 0 && blocks < 7) {
                if (variant == 0) d.running = false;
                resume_at = now + gap_cycles(rng);
            } else if (resume_at && now >= resume_at) {
                resume_at = 0;
                if (variant == 0) d.running = true; else d.acc = 0;
                d.start_block(block);
                ++blocks;
            }
        }, {0, 0}, false);
        // A step in the output beyond what the tone's slope gives is a click.
        const double slope = 0.8 * 32767 * 2 * M_PI * tone * dsp.rate() / 48000;
        int largest = 0;
        for (size_t i = 1; i < outs.size(); ++i) largest = std::max(largest, std::abs(outs[i].l - outs[i - 1].l));
        std::printf("accumulator %s between blocks: largest step %d LSB (tone slope %.0f LSB per output), "
                    "final output %d/%d\n", variant ? "restarted" : "stopped", largest, slope, outs.back().l,
                    outs.back().r);
        CHECK(largest < slope * 1.3 + 4, "variant %d: largest step %d", variant, largest);
        const auto [l, r] = dsp.source(dsp.data_index - 1);
        CHECK(outs.back().l == l && outs.back().r == r, "variant %d: settles on %d/%d, not %d/%d", variant,
              outs.back().l, outs.back().r, l, r);
    }

    // Muting silences the stream and the hold.
    {
        reset();
        Dsp dsp;
        dsp.set_rate(16000);
        dsp.source = [&](int64_t i) { return std::make_pair(int16_t(9000 * std::sin(0.1 * i)), int16_t(5000)); };
        auto outs = run(dsp, 12000, [&](Dsp &d, int produced) {
            if (produced == 5 && d.data_index == 0 && !d.streaming) d.start_block(16000 / 8);
            d.muted = (produced / 1500) % 2 == 1;
        }, {0, 0}, false);
        int silent = 0;
        for (size_t i = 11500; i < outs.size(); ++i) silent += outs[i].l == 0 && outs[i].r == 0;
        std::printf("mute: %d of 500 outputs silent while muted and stopped\n", silent);
        CHECK(silent == 500, "%d silent outputs", silent);
    }

    std::printf("%" PRId64 " outputs compared with the model\n", compared);
    t.final();
    std::printf("%s: %d errors\n", errors ? "FAILED" : "PASSED", errors);
    return errors != 0;
}
