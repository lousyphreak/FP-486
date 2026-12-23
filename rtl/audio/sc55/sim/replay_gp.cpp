#include "Vsc55_gp_tb.h"
#include "Vsc55_gp_tb___024root.h"
#include "sim_inputs.h"
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <string>
#include <fstream>
#include <iterator>
#include <random>
#include <stdexcept>
#include <vector>

struct Record {
    uint32_t type, a, b;
};

struct Replay {
    explicit Replay(const char* rom_path)
    {
        std::ifstream rom_file(rom_path, std::ios::binary);
        rom.assign(std::istreambuf_iterator<char>{rom_file}, {});
        if (rom.size() != 0x400000) throw std::runtime_error("wrong ROM size");
    }

    Vsc55_gp_tb dut;
    std::vector<uint8_t> rom;
    std::vector<uint32_t> samples;
    std::mt19937 rng{0x5c55};
    int max_wait = 0, wait = -1;
    uint32_t clocks = 0, longest_frame = 0;

    // Drive the ROM port for this clock. A read takes 1 to 1 + max_wait clocks.
    void settle()
    {
        dut.clk = 0;
        dut.eval();
        if (dut.wave_valid && wait < 0) wait = max_wait ? rng() % (max_wait + 1) : 0;
        dut.wave_ready = dut.wave_valid && wait == 0;
        dut.wave_data = dut.wave_ready ? rom.at(dut.wave_address) : 0;
        dut.eval();
    }

    void clock()
    {
        settle();
        if (!dut.wave_valid) wait = -1;
        else --wait;
        ++clocks;
        dut.clk = 1;
        dut.eval();
        if (dut.pcm_valid) samples.push_back(dut.pcm_left | (uint32_t(dut.pcm_right) << 16));
    }

    void ready()
    {
        for (int n = 0; settle(), !dut.reg_ready; ++n) {
            if (n == 20000) throw std::runtime_error("GP did not return to idle");
            clock();
        }
    }

    void tick()
    {
        dut.sample_tick = 1;
        clock();
        dut.sample_tick = 0;
        clock();
    }

    void frame()
    {
        samples.clear();
        // Reads other than of the read latch are accepted only between frames
        // and once the queued writes have taken effect.
        dut.reg_write = 0;
        dut.reg_address = 0;
        ready();
        clocks = 0;
        tick();
        ready();
        longest_frame = std::max(longest_frame, clocks);
        tick();
        // The second sample follows 13 clocks after its tick.
        for (int n = 0; n < 12; ++n) clock();
        ready();
    }

    uint8_t transfer(bool write, uint32_t addr, uint32_t data)
    {
        dut.reg_valid = 1;
        dut.reg_write = write;
        dut.reg_address = addr;
        dut.reg_wdata = data;
        ready();
        const uint8_t reply = dut.reg_rdata;
        clock();
        dut.reg_valid = 0;
        return reply;
    }
};

static uint16_t sample(uint32_t value)
{
    const int32_t signed_value = static_cast<int32_t>(value) >> 15;
    return signed_value > 32767 ? 32767 : signed_value < -32768 ? 32768 : uint16_t(signed_value);
}

int main(int argc, char **argv)
{
    std::setvbuf(stdout, nullptr, _IOLBF, BUFSIZ);
    if (argc != 6 && argc != 7)
        throw std::runtime_error("usage: replay-gp ROM.pack GP.trace PCM.bin PREROLL_MCU_CYCLES MODEL [MAX_WAVE_WAIT]");
    const uint64_t preroll = std::stoull(argv[4]);
    std::ofstream pcm(argv[3], std::ios::binary);
    pcm.exceptions(std::ios::badbit | std::ios::failbit);
    std::ifstream trace(argv[2], std::ios::binary);
    trace.exceptions(std::ios::badbit);
    Replay gp(argv[1]);
    gp.dut.gp4 = std::stoul(argv[5]) != 0;
    if (argc == 7) gp.max_wait = std::stoi(argv[6]);
    gp.dut.reg_valid = 0;
    gp.dut.sample_tick = 0;
    gp.dut.pcm_ready = 1;
    gp.dut.reset = 1;
    gp.clock();
    gp.dut.reset = 0;
    gp.ready();

    uint32_t frames = 0, sample_mismatches = 0, read_mismatches = 0, accum_mismatches = 0;
    constexpr uint32_t max_errors = 6;
    uint32_t sample_index = 0, captured = 0;
    uint64_t reference_cycle = 0;
    Record e{};
    bool started = false;
    while (trace.read(reinterpret_cast<char*>(&e), sizeof e)) {
        switch (e.type) {
        case 'F':
            if (started && sample_index != gp.samples.size())
                throw std::runtime_error("different numbers of samples in frame");
            started = true;
            ++frames;
            reference_cycle = uint64_t(e.b) << 32 | e.a;
            gp.frame();
            sample_index = 0;
            break;
        case 'E': {
            // The mix temporaries LEFT and RIGHT (gp_microcode.sv).
            auto rtl_left = 0xfffff & gp.dut.rootp->sc55_gp_tb__DOT__gp__DOT__temp[0];
            auto rtl_right = 0xfffff & gp.dut.rootp->sc55_gp_tb__DOT__gp__DOT__temp[1];
            if ((e.a & 0xfffff) != rtl_left || (e.b & 0xfffff) != rtl_right) {
                if (accum_mismatches++ < max_errors)
                    printf("frame %u ref cycle %llu left/right accumulation: ref %05x,%05x RTL %05x,%05x\n",
                           frames, static_cast<unsigned long long>(reference_cycle), e.a & 0xfffff, e.b & 0xfffff, rtl_left, rtl_right);
            }
            break;
        }
        case 'S': {
            const uint32_t expected = sample(e.a) | (uint32_t(sample(e.b)) << 16);
            const uint32_t actual = gp.samples.at(sample_index);
            if (expected != actual) {
                if (sample_mismatches++ < max_errors)
                    printf("frame %u ref cycle %llu sample %u: ref %08x RTL %08x\n",
                           frames, static_cast<unsigned long long>(reference_cycle), sample_index, expected, actual);
            }
            if (reference_cycle > preroll) {
                write_u32(pcm, actual);
                ++captured;
            }
            ++sample_index;
            break;
        }
        case 'R': {
            uint8_t reply = gp.transfer(false, e.a, 0);
            if (reply != e.b) {
                if (read_mismatches++ < max_errors)
                    printf("frame %u ref cycle %llu read %02x: ref %02x RTL %02x\n",
                           frames, static_cast<unsigned long long>(reference_cycle), e.a, e.b, reply);
            }
            break;
        }
        case 'W':
            gp.transfer(true, e.a, e.b);
            break;
        default:
            throw std::runtime_error("unknown trace event");
        }
    }
    if (!started || sample_index != gp.samples.size())
        throw std::runtime_error("incomplete GP trace");
    printf("%u GP frames, %u captured stereo samples, %u PCM differences, "
           "%u read differences, %u accumulation differences, longest frame %u clocks\n",
           frames, captured, sample_mismatches, read_mismatches, accum_mismatches, gp.longest_frame);
    return sample_mismatches || read_mismatches || accum_mismatches;
}
