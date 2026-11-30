// Random-program test of the 8098, shared by MAME's p8098 core and the
// co-simulation shim. It covers the instructions, addressing modes and
// peripheral paths that the MT-32 firmware does not reach.
//
//   fuzz SEED STEPS [--emit | --compare REF] [--wait SEED] [--gap N] [--program FILE]
//
// --program replaces the random RAM contents by an image loaded at 0000h
// (cpu_fuzz.py generates directed peripheral programs this way).
//
// The 64 KiB board RAM is filled with a stream of valid instructions with
// random operands, so register operands reach the special function registers
// too. Between clock() calls, at the LA32 cadence, the board toggles EXTINT
// and la32_sh3, delivers serial bytes and turns the knob. A run ends after
// STEPS calls. An opcode the reference cannot execute (it loops
// forever on those) is replaced by NOP before it is fetched. Traces are
// compared as in cpu_run.cpp.
#include "mt32.h"
#include "mame/emu.h"
#include "mame/i8x9x.h"
#include <cstdio>
#include <unistd.h>
#include <cstdlib>
#include <cstring>
#include <string>

cpu_hooks_t *cpu_hooks = nullptr;

namespace {

enum : uint8_t { BUS_READ, BUS_WRITE, INSN, IRQ, STEP, EXTINT, SERIAL, END };

struct record_t {
    uint64_t cycle;
    uint16_t addr;
    uint16_t extra;
    uint8_t kind;
    uint8_t data;
    uint8_t pad[2];
};

struct rng_t {
    uint64_t s;
    uint32_t next()
    {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return uint32_t(s >> 11);
    }
    uint32_t below(uint32_t n) { return next() % n; }
};

// Opcodes that MAME's i8x9x executes; FE selects the signed multiply and
// divide forms and is ignored by the others.
bool valid_opcode(uint8_t op)
{
    switch (op) {
    case 0x04: case 0x0b: case 0x10: case 0x14: case 0x1b: case 0x1c: case 0x1d: case 0x1e: case 0x1f:
    case 0xc1: case 0xc5: case 0xcd: case 0xe1: case 0xe2: case 0xe4: case 0xe5: case 0xe6:
    case 0xe8: case 0xe9: case 0xea: case 0xeb: case 0xec: case 0xed: case 0xee:
    case 0xf1: case 0xf4: case 0xf5: case 0xf6: case 0xfe:
        return false;
    default:
        return true;
    }
}

// Number of operand bytes after the opcode; indexed forms depend on the
// first operand byte.
int operand_bytes(uint8_t op, uint8_t first)
{
    if (op < 0x20) {
        switch (op & 0x0f) {
        case 0x0: case 0x1: case 0x2: case 0x3: case 0x5: case 0x6: case 0x7: return 1;
        default: return 2;
        }
    }
    if (op < 0x30) return 1;
    if (op < 0x40) return 2;
    if (op < 0xd0) {
        int n = op < 0x60 ? 3 : op < 0xc8 ? 2 : 1;
        bool word = !(op & 0x10) && op != 0xac && op != 0xbc;
        if (op >= 0xc8) word = true;
        switch (op & 3) {
        case 0: case 2: return n;
        case 1: return n + (word ? 1 : 0);
        default: return n + 1 + (first & 1);
        }
    }
    if (op < 0xe0) return 1;
    if (op == 0xe0) return 2;
    if (op == 0xe3) return 1;
    if (op == 0xe7 || op == 0xef) return 2;
    return 0;
}

void fill_program(uint8_t *mem, rng_t &rng)
{
    unsigned a = 0;
    while (a < 0x10000) {
        uint8_t op;
        do op = uint8_t(rng.next()); while (!valid_opcode(op));
        uint8_t bytes[8];
        int n = 0;
        if (rng.below(8) == 0) bytes[n++] = 0xfe;
        bytes[n++] = op;
        // Operand bytes are mostly values that also decode as supported
        // opcodes, so that jumps into the middle of an instruction keep the
        // program running. Most register operands avoid the special function
        // registers.
        auto operand = [&rng]() {
            uint8_t b = uint8_t(rng.next());
            while (rng.below(16) != 0 && !valid_opcode(b)) b = uint8_t(rng.next());
            if (rng.below(4) != 0 && b < 0x18) b |= 0x18;
            return b;
        };
        uint8_t first = operand();
        int count = operand_bytes(op, first);
        for (int i = 0; i < count; ++i) bytes[n++] = i == 0 ? first : operand();
        for (int i = 0; i < n && a < 0x10000; ++i) mem[a++] = bytes[i];
    }
    // Stack in the upper RAM, interrupt vectors into the program.
    for (int v = 0; v < 9; ++v) {
        uint16_t target = uint16_t(0x2100 + rng.below(0xc000));
        mem[0x2000 + 2 * v] = uint8_t(target);
        mem[0x2001 + 2 * v] = uint8_t(target >> 8);
    }
}

class tracer_t : public cpu_hooks_t {
public:
    std::FILE *out = nullptr, *ref = nullptr;
    mt32_t *board = nullptr;
    uint64_t seen = 0, insns = 0, patched = 0;
    uint8_t coverage[0x200] = {};
    record_t last[16];

    void bus(uint64_t cycle, uint16_t address, uint8_t data, bool write) override
    {
        put({cycle, address, 0, write ? BUS_WRITE : BUS_READ, data, {}});
    }
    void insn(uint64_t cycle, uint16_t pc, uint16_t psw) override
    {
        put({cycle, pc, psw, INSN, 0, {}});
        ++insns;
        // An opcode that the reference cannot execute becomes NOP in the
        // board RAM before either CPU fetches it.
        bool prefixed = board->mem[pc] == 0xfe;
        uint16_t at = uint16_t(pc + (prefixed ? 1 : 0));
        if (!valid_opcode(board->mem[at])) {
            board->mem[at] = 0xfd;
            ++patched;
        }
        coverage[board->mem[at] | (prefixed ? 0x100 : 0)] = 1;
    }
    void irq(uint64_t cycle, int level) override { put({cycle, 0, 0, IRQ, uint8_t(level), {}}); }
    void event(uint64_t cycle, int kind, uint32_t value) override
    {
        put({cycle, uint16_t(value), uint16_t(value >> 16), uint8_t(kind), uint8_t(value), {}});
    }

    void put(const record_t &r)
    {
        if (out) {
            std::fwrite(&r, sizeof r, 1, out);
            return;
        }
        if (!ref) return;
        record_t expect;
        if (std::fread(&expect, sizeof expect, 1, ref) != 1 || expect.cycle != r.cycle || expect.addr != r.addr ||
            expect.extra != r.extra || expect.kind != r.kind || expect.data != r.data) {
            std::printf("MISMATCH after %llu records\n", (unsigned long long)seen);
            for (uint64_t i = seen > 16 ? seen - 16 : 0; i < seen; ++i) print("both", last[i % 16]);
            print("rtl ", r);
            print("ref ", expect);
            std::exit(1);
        }
        last[seen++ % 16] = r;
    }

    static void print(const char *who, const record_t &r)
    {
        std::printf("  %s %10llu kind=%d addr=%04x extra=%04x data=%02x\n", who, (unsigned long long)r.cycle,
                    r.kind, r.addr, r.extra, r.data);
    }

    [[noreturn]] void finish()
    {
        put({0, 0, 0, END, 0, {}});
        if (out) std::fflush(out);
        if (ref) {
            record_t extra;
            if (std::fread(&extra, sizeof extra, 1, ref) == 1) {
                std::printf("MISMATCH: the reference continues\n");
                std::exit(1);
            }
            std::printf("match %llu records, %llu instructions, %llu patched\ncoverage ", (unsigned long long)seen,
                        (unsigned long long)insns, (unsigned long long)patched);
            for (int i = 0; i < 0x200; ++i) std::putchar(coverage[i] ? '1' : '0');
            std::printf("\n");
        }
        std::fflush(stdout);
        std::_Exit(0);
    }
};

tracer_t tracer;


// The trace takes over stdout; MAME's logerror() and other text go to stderr.
std::FILE *trace_stdout()
{
    int fd = dup(1);
    dup2(2, 1);
    return fdopen(fd, "wb");
}

}  // namespace

uint8_t mt32_t::cpu_read(uint16_t address)
{
    uint8_t data = mem[address];
    if (cpu_hooks) cpu_hooks->bus(mcu->total_cycles(), address, data, false);
    return data;
}

void mt32_t::cpu_write(uint16_t address, uint8_t data)
{
    if (cpu_hooks) cpu_hooks->bus(mcu->total_cycles(), address, data, true);
    mem[address] = data;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        std::fprintf(stderr, "usage: %s SEED STEPS [--emit | --compare REF] [--wait SEED]\n", argv[0]);
        return 2;
    }
    uint64_t seed = std::strtoull(argv[1], nullptr, 0);
    uint64_t steps = std::strtoull(argv[2], nullptr, 0);
    std::string compare, program;
    for (int i = 3; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--emit") tracer.out = trace_stdout();
        else if (arg == "--compare" && i + 1 < argc) compare = argv[++i];
        else if (arg == "--program" && i + 1 < argc) program = argv[++i];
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
        std::string cmd = "'" + compare + "' " + argv[1] + " " + argv[2] + " --emit 2>/dev/null";
        if (!program.empty()) cmd += " --program '" + program + "'";
        tracer.ref = popen(cmd.c_str(), "r");
    }

    static mt32_t board;
    rng_t rng{seed * 0x9e3779b97f4a7c15ull + 1};
    fill_program(board.mem, rng);
    if (!program.empty()) {
        std::FILE *f = std::fopen(program.c_str(), "rb");
        if (!f) {
            std::fprintf(stderr, "cannot open %s\n", program.c_str());
            return 2;
        }
        std::memset(board.mem, 0xfd, sizeof board.mem);
        size_t n = std::fread(board.mem, 1, sizeof board.mem, f);
        (void)n;
        std::fclose(f);
    }
    board.knob = rng.below(1024);
    tracer.board = &board;
    cpu_hooks = &tracer;

    board.mcu = new p8098_device(&board);
    board.mcu->device_start();
    board.mcu->device_reset();

    bool extint = false;
    for (uint64_t k = 1; k <= steps; ++k) {
        board.mcu->clock((k * 375) >> 5);
        if (rng.below(48) == 0) {
            extint = !extint;
            board.mcu->execute_set_input(i8x9x_device::EXTINT_LINE, extint);
        }
        if (rng.below(1500) == 0) board.mcu->serial_w(uint8_t(rng.next()));
        if (rng.below(32) == 0) board.mcu->la32_sh3 = uint8_t(rng.below(2));
        if (rng.below(20000) == 0) board.knob = rng.below(1024);
    }
    tracer.finish();
}
