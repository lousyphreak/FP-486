// Headless renderer around the patched Nuked-MT32 reference model.
//
//   reference MODEL CONTROL.rom PCM.rom REVERB.rom EVENTS.txt OUT.pcm
//
// MODEL is mt32 (second generation, 128 KiB control ROM), cm32l (CM-32L,
// LAPC-I and CM-32LN, 64 KiB control ROM mirrored into the 128 KiB space) or
// mt32old (first-generation MT-32 with 1.0x firmware, 64 KiB mirrored). EVENTS
// starts with the frame and warm-up counts, then one "frame hexbyte" line
// per MIDI byte. Frame numbers count 32 kHz output samples after the
// warm-up, so warm-up bytes have negative frames. OUT receives the captured
// frames as little-endian signed 16-bit left and right samples.
#include "mt32.h"
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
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
    if (argc != 7) {
        std::fprintf(stderr, "usage: reference mt32|cm32l|mt32old CONTROL.rom PCM.rom REVERB.rom EVENTS.txt OUT.pcm\n");
        return 2;
    }
    const std::string model = argv[1];
    auto control = load(argv[2]), pcm = load(argv[3]), reverb = load(argv[4]);
    static mt32_t mt32;
    if (model == "mt32" && control.size() == 0x20000) {
        std::memcpy(mt32.rom, control.data(), 0x20000);
    } else if ((model == "cm32l" || model == "mt32old") && control.size() == 0x10000) {
        // The 64 KiB ROM leaves the top bank address line unconnected.
        std::memcpy(mt32.rom, control.data(), 0x10000);
        std::memcpy(mt32.rom + 0x10000, control.data(), 0x10000);
    } else {
        throw std::runtime_error("control ROM size does not match the model");
    }
    mt32.gen1 = model == "mt32old";
    if (pcm.size() != 0x80000 && pcm.size() != 0x100000) throw std::runtime_error("PCM ROM must be 512 KiB or 1 MiB");
    std::memcpy(mt32.pcm, pcm.data(), pcm.size());
    mt32.pcm_size = uint32_t(pcm.size());
    if (reverb.size() != 0x8000) throw std::runtime_error("reverb ROM must be 32 KiB");
    std::memcpy(mt32.rvrom, reverb.data(), reverb.size());

    std::ifstream events(argv[5]);
    long frames, warmup;
    if (!(events >> frames >> warmup)) throw std::runtime_error("missing frame and warm-up counts");
    std::vector<std::pair<long, int>> bytes;
    long frame;
    unsigned value;
    while (events >> std::dec >> frame >> std::hex >> value) bytes.push_back({frame, int(value)});

    std::FILE *out = std::fopen(argv[6], "wb");
    size_t next = 0;
    for (long t = -warmup; t < frames; ++t) {
        while (next < bytes.size() && bytes[next].first <= t) mt32.post_midi(uint8_t(bytes[next++].second));
        mt32.clock(1);
        if (t >= 0) std::fwrite(mt32.samples[0], sizeof(int16_t), 2, out);
    }
    std::fclose(out);
    return 0;
}
