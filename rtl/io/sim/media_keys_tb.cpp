// Drives media_keys with random scan-set-2 keyboard traffic: ordinary and
// extended makes and breaks, Pause, command replies, the volume keys with
// typematic repeats, scan-set changes, failed commands and CPU resets. The
// input arrives with random gaps and the i8042 side applies random
// backpressure. Every non-volume byte must reach the i8042 unchanged and in
// order, the volume keys must disappear in scan set 2 and pass in sets 1
// and 3, and the volume steps and mute must follow a model. The steps drive
// a master volume held between 0 and 31, as in sb_mixer.
#include "Vmedia_keys.h"
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>

static Vmedia_keys t;
static uint64_t now = 0;
static int errors = 0;
#define CHECK(c, ...) do { if (!(c)) { if (errors++ < 20) { std::printf("FAIL at %" PRIu64 ": ", now); std::printf(__VA_ARGS__); std::printf("\n"); } } } while (0)

static std::mt19937_64 rng(11);
static std::vector<uint8_t> got;
static int ready_percent = 70;
// The master volume the steps reach, as sb_mixer keeps it.
static int seen = 31;
static long steps = 0;

static void observe()
{
    if (t.volume_up && t.volume_down) std::printf("FAIL at %" PRIu64 ": both volume steps\n", now), ++errors;
    if (t.volume_up && seen < 31) ++seen;
    if (t.volume_down && seen > 0) --seen;
    steps += t.volume_up + t.volume_down;
}

static void cycle()
{
    t.out_ready = int(rng() % 100) < ready_percent;
    t.clk = 0;
    t.eval();
    const bool out = t.out_valid && t.out_ready;
    const uint8_t data = t.out_data;
    t.clk = 1;
    t.eval();
    observe();
    if (out) got.push_back(data);
    ++now;
}

static void send(uint8_t b)
{
    while (rng() % 3 == 0) cycle();
    t.in_valid = 1;
    t.in_data = b;
    for (int n = 0; ; ++n) {
        t.clk = 0;
        t.eval();
        const bool taken = t.in_ready;
        t.out_ready = int(rng() % 100) < ready_percent;
        t.eval();
        const bool out = t.out_valid && t.out_ready;
        const uint8_t data = t.out_data;
        t.clk = 1;
        t.eval();
        observe();
        ++now;
        if (out) got.push_back(data);
        if (taken) break;
        CHECK(n < 1000, "input stalled");
        if (n >= 1000) break;
    }
    t.in_valid = 0;
}

static void drain()
{
    for (int n = 0; n < 50 || t.out_valid; ++n) cycle();
}

static void command(uint8_t b, bool fail = false)
{
    t.tx_data = b;
    t.tx_done = 1;
    t.tx_failed = fail;
    cycle();
    t.tx_done = 0;
    t.tx_failed = 0;
}

// Model.
static int volume = 31;
static bool mute = false, mute_down = false, set2 = true;
static std::vector<uint8_t> expected;
static long media_events = 0, passed_media = 0;

static void check_state(const char *what)
{
    CHECK(got == expected, "%s: %zu bytes out, %zu expected", what, got.size(), expected.size());
    if (got != expected) {
        for (size_t i = 0; i < got.size() || i < expected.size(); ++i)
            if (i >= got.size() || i >= expected.size() || got[i] != expected[i]) {
                std::printf("  first difference at byte %zu\n", i);
                break;
            }
        got = expected;
    }
    CHECK(seen == volume && bool(t.mute) == mute, "%s: volume %d mute %d, model %d %d", what, seen, t.mute,
          volume, mute);
}

static uint8_t plain_code()
{
    for (;;) {
        const uint8_t b = uint8_t(1 + rng() % 0x83);
        if (b != 0xe0 && b != 0xe1 && b != 0xf0) return b;
    }
}

static uint8_t extended_code()
{
    static const uint8_t codes[] = {0x11, 0x14, 0x1f, 0x27, 0x2f, 0x4a, 0x5a, 0x69, 0x6b, 0x6c, 0x70, 0x71,
                                    0x72, 0x74, 0x75, 0x7a, 0x7d, 0x12, 0x7c, 0x2b, 0x34, 0x3b, 0x37, 0x3f,
                                    0x48, 0x50, 0x10, 0x18, 0x20, 0x28, 0x30, 0x38, 0x40, 0x3a, 0x15, 0x4d};
    return codes[rng() % sizeof codes];
}

static void stream(const std::vector<uint8_t> &bytes, bool pass)
{
    for (uint8_t b : bytes) send(b);
    if (pass) expected.insert(expected.end(), bytes.begin(), bytes.end());
}

static void media_key(uint8_t code, int repeats)
{
    ++media_events;
    for (int r = 0; r < repeats; ++r) {
        stream({0xe0, code}, !set2);
        if (set2) {
            if (code == 0x32) { mute = false; if (volume < 31) ++volume; }
            if (code == 0x21) { mute = false; if (volume > 0) --volume; }
            if (code == 0x23) { if (!mute_down) mute = !mute; mute_down = true; }
        } else ++passed_media;
    }
    stream({0xe0, 0xf0, code}, !set2);
    if (set2 && code == 0x23) mute_down = false;
}

int main()
{
    t.reset = 1;
    t.kbd_reset = 0;
    t.in_valid = 0;
    t.tx_done = t.tx_failed = 0;
    for (int n = 0; n < 4; ++n) cycle();
    t.reset = 0;
    cycle();
    check_state("power-on");

    // Down to the bottom and past it, back up past the top.
    for (int i = 0; i < 40; ++i) media_key(0x21, 1);
    drain();
    check_state("volume down 40 times");
    CHECK(seen == 0, "volume %d after 40 steps down", seen);
    media_key(0x32, 35);
    drain();
    check_state("volume up held");
    CHECK(seen == 31, "volume %d after 35 repeats up", seen);
    media_key(0x23, 6);
    drain();
    check_state("mute held");
    CHECK(t.mute, "mute held with repeats toggles once");
    media_key(0x21, 1);
    drain();
    check_state("volume down unmutes");

    for (long n = 0; n < 200000; ++n) {
        ready_percent = n % 5000 < 2500 ? 70 : 5;
        const int kind = int(rng() % 100);
        if (kind < 30) stream({plain_code()}, true);
        else if (kind < 45) stream({0xf0, plain_code()}, true);
        else if (kind < 55) stream({0xe0, extended_code()}, true);
        else if (kind < 63) stream({0xe0, 0xf0, extended_code()}, true);
        else if (kind < 65) stream({0xe1, 0x14, 0x77, 0xe1, 0xf0, 0x14, 0xf0, 0x77}, true);
        else if (kind < 67) stream({0xe0, 0x12, 0xe0, 0x7c}, true);
        else if (kind < 69) stream({uint8_t(rng() % 2 ? 0xfa : 0xaa)}, true);
        else if (kind < 85) {
            static const uint8_t media[] = {0x32, 0x21, 0x23};
            media_key(media[rng() % 3], 1 + int(rng() % 4));
        } else if (kind < 87) {
            // Scan set changes, sometimes refused by the keyboard.
            const uint8_t set = uint8_t(rng() % 4);
            const bool fail = rng() % 5 == 0;
            command(0xf0);
            command(set, fail);
            if (!fail && (set == 1 || set == 3)) set2 = false;
            if (!fail && set == 2) set2 = true;
        } else if (kind < 88) {
            command(0xff);
            set2 = true;
        } else if (kind < 90) {
            command(uint8_t(rng() % 2 ? 0xed : 0xf4));
            if (rng() % 2) command(uint8_t(rng() % 8));
        } else if (kind < 91) {
            drain();
            t.kbd_reset = 1;
            cycle();
            t.kbd_reset = 0;
            set2 = true;
            mute_down = false;
        } else {
            drain();
        }
        if (n % 1000 == 999) {
            drain();
            check_state("random traffic");
        }
    }
    drain();
    check_state("end");
    std::printf("%s: %zu bytes passed, %ld volume key events, %ld steps, %ld passed in scan sets 1 and 3, final volume %d "
                "mute %d, %d errors\n",
                errors ? "FAILED" : "PASSED", expected.size(), media_events, steps, passed_media, seen, int(t.mute),
                errors);
    return errors != 0;
}
