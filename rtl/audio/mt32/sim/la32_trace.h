// Trace hooks that sim/la32_trace.patch adds to a copy of the reference.
//
// LA32_TRACE names the output file. It receives, in time order:
//   'H' u32 0, u32 ram2[3][32]                      the LA32 envelope and phase
//       state the reference starts from (it leaves them uninitialized)
//   'W' u32 sample, u8 partial, u16 address, u8 data    CPU write to the
//       LA32 (0x0C00-0x0FFF) or the reverb chip (0x0200, 0x0400, 0x0800)
//   'R' u32 sample, u8 partial, u16 address, u8 data    CPU read of the LA32
//   'S' u32 sample, i16 accum[4] (channels 2, 3, 6, 7 after the clamp),
//       i16 reverb input after partials 4 and 20, i16 reverb outputs 0 and 1,
//       u8 PWM, i16 output left and right, u32 interrupt line after each
//       partial (bit per partial), u8 interrupt status after each partial
//   'D' u32 sample, u8 partial, u32 ram2[0..2], i32 output, u8 w46,
//       i32 ring state, u16 w186-w188             only with LA32_TRACE_DEBUG
// Sample counts from the first sample the reference computes. A CPU access
// recorded at (sample, partial) ran after that partial and before the next.
//
// LA32_FUZZ=seed adds random register writes after the firmware starts: at one
// partial boundary in eight a write to a random register file entry, and
// now and then to an LA32 control register or a reverb control register.
// They go through the CPU write decode and are recorded like CPU writes.
//
// LA32_FUZZ_REVERB=seed replaces the reverb chip's input once the firmware
// has started, in stretches of 2048 samples, by a full-scale square wave or
// full-scale noise. Only the reverb replay can follow such a trace.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <initializer_list>
#include <random>
#include <utility>

namespace la32_trace {

inline std::FILE *file = nullptr;
inline bool debug = false;
inline bool opened = false;
inline uint32_t sample = 0;
inline uint8_t partial = 0;
inline int16_t rv_input[2] = {};
inline uint32_t irq_line = 0;
inline uint8_t irq_status[32] = {};

inline bool fuzzing = false;
inline std::mt19937 fuzz_rng;
inline std::deque<std::pair<uint16_t, uint8_t>> fuzz_queue;
inline uint64_t fuzz_boundary = ~uint64_t(0);

inline bool reverb_fuzzing = false;
inline std::mt19937 reverb_rng;

inline std::FILE *out()
{
    if (!opened) {
        opened = true;
        if (const char *path = std::getenv("LA32_TRACE")) file = std::fopen(path, "wb");
        debug = std::getenv("LA32_TRACE_DEBUG") != nullptr;
        if (const char *seed = std::getenv("LA32_FUZZ")) {
            fuzzing = true;
            fuzz_rng.seed(uint32_t(std::strtoul(seed, nullptr, 0)));
        }
        if (const char *seed = std::getenv("LA32_FUZZ_REVERB")) {
            reverb_fuzzing = true;
            reverb_rng.seed(uint32_t(std::strtoul(seed, nullptr, 0)));
        }
    }
    return file;
}

// Next random write at this partial boundary, if any.
inline bool fuzz(uint16_t &address, uint8_t &data)
{
    out();
    if (!fuzzing || sample < 24000) return false;
    uint64_t boundary = uint64_t(sample) * 32 + partial;
    if (boundary != fuzz_boundary) {
        fuzz_boundary = boundary;
        if (fuzz_rng() % 8 == 0) {
            uint32_t kind = fuzz_rng() % 32;
            if (kind == 0) {
                fuzz_queue.push_back({uint16_t(0x0dc0 + fuzz_rng() % 4), uint8_t(fuzz_rng())});
            } else if (kind == 1) {
                static const uint16_t reverb[] = {0x0200, 0x0400, 0x0800};
                fuzz_queue.push_back({reverb[fuzz_rng() % 3], uint8_t(fuzz_rng())});
            } else {
                uint16_t base = uint16_t(0x0c00 + (fuzz_rng() % 7) * 64 + (fuzz_rng() % 32) * 2);
                uint32_t value = fuzz_rng();
                fuzz_queue.push_back({base, uint8_t(value)});
                fuzz_queue.push_back({uint16_t(base | 1), uint8_t(value >> 8)});
            }
        }
    }
    if (fuzz_queue.empty()) return false;
    address = fuzz_queue.front().first;
    data = fuzz_queue.front().second;
    fuzz_queue.pop_front();
    return true;
}

template <typename T> inline void put(T value)
{
    std::fwrite(&value, sizeof(T), 1, file);
}

inline void access(char type, uint16_t address, uint8_t data)
{
    if (!out()) return;
    put<char>(type);
    put<uint32_t>(sample);
    put<uint8_t>(partial);
    put<uint16_t>(address);
    put<uint8_t>(data);
}

inline void initial(const uint32_t *ram2)
{
    if (!out()) return;
    put<char>('H');
    put<uint32_t>(0);
    for (int k = 0; k < 96; ++k) put<uint32_t>(ram2[k]);
}

// The reverb chip input, possibly replaced.
inline int16_t reverb_input(int16_t value)
{
    out();
    if (!reverb_fuzzing || sample < 24000) return value;
    switch ((sample / 2048) % 3) {
    case 1: return (sample / 37) & 1 ? int16_t(32767) : int16_t(-32768);
    case 2: return int16_t(reverb_rng());
    default: return value;
    }
}

inline bool sound_write(uint16_t address)
{
    uint32_t hi = address >> 7;
    return (hi >= 0x18 && hi < 0x20) || hi == 4 || hi == 8 || hi == 16;
}

inline void end_sample(const int32_t *accum, const int16_t *reverb, uint8_t pwm, int32_t left, int32_t right)
{
    if (out()) {
        put<char>('S');
        put<uint32_t>(sample);
        for (int ch : {2, 3, 6, 7}) put<int16_t>(int16_t(accum[ch]));
        put<int16_t>(rv_input[0]);
        put<int16_t>(rv_input[1]);
        put<int16_t>(reverb[0]);
        put<int16_t>(reverb[1]);
        put<uint8_t>(pwm);
        put<int16_t>(int16_t(left));
        put<int16_t>(int16_t(right));
        put<uint32_t>(irq_line);
        std::fwrite(irq_status, 1, 32, file);
    }
    ++sample;
}

inline void partial_debug(const uint32_t *ram2, int32_t oo, uint8_t w46, int32_t prev,
                          uint16_t w186, uint16_t w187, uint16_t w188)
{
    if (!out() || !debug) return;
    put<char>('D');
    put<uint32_t>(sample);
    put<uint8_t>(partial);
    for (int k = 0; k < 3; ++k) put<uint32_t>(ram2[k]);
    put<int32_t>(oo);
    put<uint8_t>(w46);
    put<int32_t>(prev);
    put<uint16_t>(w186);
    put<uint16_t>(w187);
    put<uint16_t>(w188);
}

}  // namespace la32_trace
