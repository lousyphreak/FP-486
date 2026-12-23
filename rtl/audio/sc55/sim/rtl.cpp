// Plays a MIDI scenario on the SC-55 without the synth host and writes its PCM
// and GP writes for sim/scenarios.py. Every ROM read takes ROM_WAIT clocks
// more than the shortest. The run fails on a CPU fault, a skipped synthesis
// frame, a gap in the output or MIDI bytes left over.
#include "Vsc55.h"
#include "sim_inputs.h"
#include <algorithm>
#include <cstdio>
#include <fstream>
#include <iterator>
#include <string>

static int render(Vsc55 &dut, char **argv)
{
    const auto input = read_inputs(argv[2]);
    const unsigned rom_wait = std::stoul(argv[5]);
    const unsigned model = std::stoul(argv[6]);
    std::ifstream rom_file(argv[1], std::ios::binary);
    std::vector<uint8_t> rom(std::istreambuf_iterator<char>{rom_file}, {});
    std::ofstream audio(argv[3], std::ios::binary), writes(argv[4], std::ios::binary);
    audio.exceptions(std::ios::failbit | std::ios::badbit);
    writes.exceptions(std::ios::failbit | std::ios::badbit);

    dut.clk = 0;
    dut.reset = 1;
    dut.model_select = model;
    dut.midi_valid = 0;
    dut.midi_data = 0;
    dut.irom_load_valid = 1;
    dut.irom_load_sub = 0;
    dut.rom_ready = 0;
    dut.rom_data = 0;
    dut.pcm_ready = 1;
    for (unsigned addr = 0; addr < 0x8000; ++addr) {
        dut.clk = 0;
        dut.irom_load_addr = addr;
        dut.irom_load_data = rom.at(0x300000 + addr);
        dut.eval();
        dut.clk = 1;
        dut.eval();
    }
    if (model != 0) {
        dut.irom_load_sub = 1;
        for (unsigned addr = 0; addr < 0x1000; ++addr) {
            dut.clk = 0;
            dut.irom_load_addr = addr;
            dut.irom_load_data = rom.at(0x308000 + addr);
            dut.eval();
            dut.clk = 1;
            dut.eval();
        }
    }
    dut.irom_load_valid = 0;
    dut.reset = 0;

    // The GP emits both samples of a frame 13 clocks after their ticks, so gaps
    // are the period of the tick, rounded up or down. A Mk II or ST sample
    // takes 25 clocks of 24 MHz for each of 28 voices and one more.
    const double period = model == 0 ? dut.clock_hz / 64000.0 : 25.0 * 29 * dut.clock_hz / 48e6;
    auto next = input.events.begin();
    unsigned wait = 0;
    bool configured = false;
    uint32_t frames = 0, startup_frames = 0;
    uint32_t warmup_remaining = input.warmup;
    uint64_t cycles = 0, first_frame = 0, previous_frame = 0, max_interval = 0, reads = 0;
    const uint64_t cycle_limit = 300'000'000 +
                                 (static_cast<uint64_t>(input.frames) + input.warmup) * 80'000;
    for (; frames < input.frames && cycles < cycle_limit; ++cycles) {
        dut.clk = 0;
        dut.eval();
        if (dut.rom_valid && wait == rom_wait) {
            const auto addr = dut.rom_addr;
            dut.rom_data = rom.at(addr) | (uint32_t(rom.at(addr + 1)) << 8) |
                           (uint32_t(rom.at(addr + 2)) << 16) | (uint32_t(rom.at(addr + 3)) << 24);
            dut.rom_ready = 1;
            ++reads;
            wait = 0;
        } else {
            wait = dut.rom_valid ? wait + 1 : 0;
            dut.rom_ready = 0;
        }

        if (dut.pcm_valid && !configured) {
            ++startup_frames;
        } else if (dut.pcm_valid && warmup_remaining) {
            --warmup_remaining;
        } else if (dut.pcm_valid) {
            write_u32(audio, (uint32_t(dut.pcm_right) << 16) | dut.pcm_left);
            if (frames == 0)
                first_frame = cycles;
            else
                max_interval = std::max(max_interval, cycles - previous_frame);
            if (max_interval > period + 1)
                throw std::runtime_error("SC-55 left a gap of " + std::to_string(max_interval) +
                                         " clocks before output frame " + std::to_string(frames));
            previous_frame = cycles;
            ++frames;
        }
        if (dut.gp_write) {
            write_u32(writes, (uint32_t(dut.gp_addr) << 8) | dut.gp_data);
            if (dut.gp_addr == 0x3c && (dut.gp_data & 0x40))
                configured = true;
        }
        if (dut.fault) {
            std::fprintf(stderr, "Illegal H8 instruction at %06x after %llu clocks\n",
                         dut.fault_pc, static_cast<unsigned long long>(cycles));
            return 1;
        }

        if (dut.frame_missed)
            throw std::runtime_error("SC-55 skipped a synthesis frame");
        if (dut.sub_fault) {
            std::fprintf(stderr, "Illegal Mitsubishi 740 instruction at %04x after %llu clocks\n",
                         dut.sub_fault_pc, static_cast<unsigned long long>(cycles));
            return 1;
        }

        const int64_t event_frame = int64_t(frames) - warmup_remaining;
        dut.midi_valid = configured && next != input.events.end() && next->frame <= event_frame;
        if (dut.midi_valid) {
            dut.midi_data = next->data;
            if (dut.midi_ready)
                ++next;
        }
        dut.clk = 1;
        dut.eval();
    }
    if (frames != input.frames)
        throw std::runtime_error("SC-55 simulation exceeded its cycle limit");
    if (next != input.events.end())
        throw std::runtime_error("SC-55 did not receive every scheduled MIDI byte");
    std::printf("%u PCM frames, %llu clocks (%llu after first frame), max gap %llu clocks, %llu ROM reads, %u startup frames\n",
                frames, static_cast<unsigned long long>(cycles),
                static_cast<unsigned long long>(cycles - first_frame),
                static_cast<unsigned long long>(max_interval), static_cast<unsigned long long>(reads), startup_frames);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc != 7)
        throw std::runtime_error("usage: Vsc55 ROM.pack events.txt PCM.bin GP.bin ROM_WAIT MODEL");
    Vsc55 dut;
    const int result = render(dut, argv);
    dut.final();
    return result;
}
