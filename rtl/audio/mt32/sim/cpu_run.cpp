// Headless MT-32 run with CPU tracing, shared by the reference tracer (MAME's
// p8098 core) and the co-simulation (Verilated mt32_mcs96).
//
//   run MODEL CONTROL.rom PCM.rom REVERB.rom EVENTS.txt OUT.pcm [options]
//
//   --emit           write the trace to stdout
//   --compare REF    run REF with the same arguments and --emit, and compare
//                    its trace with this run's, record by record
//   --wait SEED      (co-simulation) pseudo-random bus wait states
//   --gap N          (co-simulation) idle clocks before each step, default 16
//   --la32-ram2 FILE initial contents of the LA32's ram2, which Nuked-MT32
//                    leaves uninitialized (see cpu_ram2_probe.cpp)
//
// The trace holds every bus transfer with its CPU time, address, data and
// direction, every instruction with its time, address and PSW, and every
// interrupt entry. Arguments and event files are those of reference.cpp.
#include "mt32.h"
#include "la32.h"
#include <cstdio>
#include <unistd.h>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <vector>

#ifdef CPU_COSIM
#include "mame/i8x9x.h"
#endif

namespace {

enum : uint8_t { BUS_READ, BUS_WRITE, INSN, IRQ, STEP, EXTINT, SERIAL };

struct record_t {
    uint64_t cycle;
    uint16_t addr;
    uint16_t extra;
    uint8_t kind;
    uint8_t data;
    uint8_t pad[2];
};
static_assert(sizeof(record_t) == 16, "trace record layout");

const char *kind_name(uint8_t kind)
{
    switch (kind) {
    case BUS_READ: return "read ";
    case BUS_WRITE: return "write";
    case INSN: return "insn ";
    case IRQ: return "irq  ";
    case STEP: return "step ";
    case EXTINT: return "extint";
    default: return "serial";
    }
}

std::string describe(const record_t &r)
{
    char text[96];
    if (r.kind == INSN)
        std::snprintf(text, sizeof text, "%12llu insn  pc=%04x psw=%04x", (unsigned long long)r.cycle, r.addr, r.extra);
    else if (r.kind == IRQ)
        std::snprintf(text, sizeof text, "%12llu irq   level=%d", (unsigned long long)r.cycle, r.data);
    else if (r.kind == STEP)
        std::snprintf(text, sizeof text, "%12llu step  target=%u", (unsigned long long)r.cycle,
                      unsigned(r.addr) | unsigned(r.extra) << 16);
    else if (r.kind >= EXTINT)
        std::snprintf(text, sizeof text, "%12llu %s %02x", (unsigned long long)r.cycle, kind_name(r.kind), r.data);
    else
        std::snprintf(text, sizeof text, "%12llu %s %04x=%02x", (unsigned long long)r.cycle, kind_name(r.kind),
                      r.addr, r.data);
    return text;
}

class tracer_t : public cpu_hooks_t {
public:
    std::FILE *out = nullptr;   // --emit
    std::FILE *ref = nullptr;   // --compare
    uint64_t counts[8] = {};
    record_t history[64];
    uint64_t seen = 0;

    void bus(uint64_t cycle, uint16_t address, uint8_t data, bool write) override
    {
        put({cycle, address, 0, write ? BUS_WRITE : BUS_READ, data, {}});
    }
    void insn(uint64_t cycle, uint16_t pc, uint16_t psw) override
    {
        put({cycle, pc, psw, INSN, 0, {}});
    }
    void irq(uint64_t cycle, int level) override
    {
        put({cycle, 0, 0, IRQ, uint8_t(level), {}});
    }
    void event(uint64_t cycle, int kind, uint32_t value) override
    {
        put({cycle, uint16_t(value), uint16_t(value >> 16), uint8_t(kind), uint8_t(value), {}});
    }

    void put(const record_t &r)
    {
        ++counts[r.kind];
        if (out) {
            std::fwrite(&r, sizeof r, 1, out);
            return;
        }
        if (!ref) return;
        record_t expect;
        if (std::fread(&expect, sizeof expect, 1, ref) != 1) fail(r, nullptr);
        if (expect.cycle != r.cycle || expect.addr != r.addr || expect.extra != r.extra ||
            expect.kind != r.kind || expect.data != r.data)
            fail(r, &expect);
        history[seen++ % 64] = r;
    }

    [[noreturn]] void fail(const record_t &got, const record_t *expect)
    {
        std::fprintf(stderr, "MISMATCH after %llu matching records\n", (unsigned long long)seen);
        uint64_t first = seen > 64 ? seen - 64 : 0;
        for (uint64_t i = first; i < seen; ++i)
            std::fprintf(stderr, "  both %s\n", describe(history[i % 64]).c_str());
        std::fprintf(stderr, "  rtl  %s\n", describe(got).c_str());
        if (!expect) {
            std::fprintf(stderr, "  ref  <end of trace>\n");
        } else {
            std::fprintf(stderr, "  ref  %s\n", describe(*expect).c_str());
            record_t more;
            for (int i = 0; i < 16 && std::fread(&more, sizeof more, 1, ref) == 1; ++i)
                std::fprintf(stderr, "  ref+ %s\n", describe(more).c_str());
        }
        std::exit(1);
    }
};

std::vector<uint8_t> load(const char *path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error(std::string("cannot open ") + path);
    return {std::istreambuf_iterator<char>{file}, {}};
}

std::string quote(const std::string &s)
{
    std::string q = "'";
    for (char c : s) q += c == '\'' ? std::string("'\\''") : std::string(1, c);
    return q + "'";
}


// The trace takes over stdout; MAME's logerror() and other text go to stderr.
std::FILE *trace_stdout()
{
    int fd = dup(1);
    dup2(2, 1);
    return fdopen(fd, "wb");
}

}  // namespace

int main(int argc, char **argv)
{
    if (argc < 7) {
        std::fprintf(stderr, "usage: %s MODEL CONTROL PCM REVERB EVENTS OUT [--emit | --compare REF] [--wait SEED] [--gap N]\n",
                     argv[0]);
        return 2;
    }
    tracer_t tracer;
    std::string compare, ram2_path;
    static uint8_t ram2[3 * 32 * 4];
    for (int i = 7; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--emit") tracer.out = trace_stdout();
        else if (arg == "--compare" && i + 1 < argc) compare = argv[++i];
        else if (arg == "--la32-ram2" && i + 1 < argc) ram2_path = argv[++i];
#ifdef CPU_COSIM
        else if (arg == "--wait" && i + 1 < argc) cpu_shim_wait_seed = unsigned(std::strtoul(argv[++i], nullptr, 0));
        else if (arg == "--gap" && i + 1 < argc) cpu_shim_gap = unsigned(std::strtoul(argv[++i], nullptr, 0));
#endif
        else {
            std::fprintf(stderr, "unknown option %s\n", arg.c_str());
            return 2;
        }
    }
    if (!compare.empty()) {
        std::string cmd = quote(compare);
        for (int i = 1; i < 6; ++i) cmd += " " + quote(argv[i]);
        cmd += " /dev/null --emit";
        if (!ram2_path.empty()) cmd += " --la32-ram2 " + quote(ram2_path);
        tracer.ref = popen(cmd.c_str(), "r");
        if (!tracer.ref) throw std::runtime_error("cannot start " + compare);
    }
    if (tracer.out || tracer.ref) cpu_hooks = &tracer;
    if (!ram2_path.empty()) {
        auto data = load(ram2_path.c_str());
        if (data.size() != sizeof ram2) throw std::runtime_error("LA32 ram2 image must be 384 bytes");
        std::memcpy(ram2, data.data(), sizeof ram2);
        la32_ram2_init = ram2;
    }

    const std::string model = argv[1];
    auto control = load(argv[2]), pcm = load(argv[3]), reverb = load(argv[4]);
    static mt32_t mt32;
    if (model == "mt32" && control.size() == 0x20000) {
        std::memcpy(mt32.rom, control.data(), 0x20000);
    } else if ((model == "cm32l" || model == "mt32old") && control.size() == 0x10000) {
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
    if (tracer.out) std::fflush(tracer.out);

    if (tracer.ref) {
        record_t extra;
        if (std::fread(&extra, sizeof extra, 1, tracer.ref) == 1) {
            std::fprintf(stderr, "MISMATCH: the reference continues with %s\n", describe(extra).c_str());
            return 1;
        }
        int status = pclose(tracer.ref);
        if (status != 0) {
            std::fprintf(stderr, "reference tracer failed (%d)\n", status);
            return 1;
        }
        std::printf("match: %llu bus reads, %llu bus writes, %llu instructions, %llu interrupts, "
                    "%llu steps, %llu EXTINT changes, %llu MIDI bytes\n",
                    (unsigned long long)tracer.counts[BUS_READ], (unsigned long long)tracer.counts[BUS_WRITE],
                    (unsigned long long)tracer.counts[INSN], (unsigned long long)tracer.counts[IRQ],
                    (unsigned long long)tracer.counts[STEP], (unsigned long long)tracer.counts[EXTINT],
                    (unsigned long long)tracer.counts[SERIAL]);
    }
    return 0;
}
