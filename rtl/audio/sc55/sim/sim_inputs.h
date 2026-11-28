#pragma once

#include <cstdint>
#include <fstream>
#include <stdexcept>
#include <vector>

struct MidiEvent {
    uint32_t frame;
    uint8_t data;
};

struct Inputs {
    uint32_t frames;
    uint32_t warmup;
    std::vector<MidiEvent> events;
};

inline Inputs read_inputs(const char *path)
{
    std::ifstream file(path);
    Inputs result{};
    if (!(file >> result.frames >> result.warmup))
        throw std::runtime_error("missing frame and warmup counts in MIDI input");
    uint32_t frame;
    unsigned byte;
    while (file >> std::dec >> frame >> std::hex >> byte)
        result.events.push_back({frame, static_cast<uint8_t>(byte)});
    return result;
}

inline void write_u32(std::ostream &stream, uint32_t word)
{
    for (int i = 0; i < 4; ++i) {
        stream.put(static_cast<char>(word));
        word >>= 8;
    }
}
