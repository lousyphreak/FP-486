// The H8 and the sub-CPU on their shared RAM, access flags and mailboxes at
// the same time. The sub-CPU runs random programs of loads and stores while
// the host port makes random accesses, mostly to the same few bytes and at
// every distance in clocks. Each value read is compared with a model of the
// M37409's rules:
//  - Writing a shared byte sets its access flag. The side that RAM direction
//    selects clears it by reading. A write on the same clock keeps it set.
//  - Two writes on one clock leave the host's value.
//  - The host reads a mailbox byte and clears it in one step.
//  - Any write that meets another access to its byte sets the collision bit.
// The CPU may miss a host write of the clock before, but then the flag that
// announces the write has to stay set.
#include "Vsub_ram_tb.h"
#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>

static Vsub_ram_tb t;
static std::mt19937 rng(1);
static uint64_t now = 0;
static int errors = 0;
static unsigned pick(unsigned n) { return rng() % n; }
template <size_t N> static uint8_t pick(const uint8_t (&list)[N]) { return list[pick(N)]; }

static const uint8_t HOT[] = {0x00, 0x01, 0x1f, 0x23, 0x47, 0x80, 0xa5, 0xbf};
static uint8_t shared_byte() { return pick(4) ? pick(HOT) : uint8_t(pick(0xc0)); }

static std::vector<uint8_t> program()
{
    std::vector<uint8_t> rom;
    auto put = [&](std::initializer_list<int> bytes) { for (int b : bytes) rom.push_back(uint8_t(b)); };
    while (rom.size() < 0xf00) {
        const uint8_t shared = shared_byte();
        switch (pick(16)) {
        case 0: case 1: case 2: case 3: put({0xad, shared, 0x02}); break;               // LDA shared
        case 4: case 5: case 6: put({0xa9, int(pick(256)), 0x8d, shared, 0x02}); break; // STA shared
        case 7: case 8: put({0xa5, 0xc0 + shared / 8}); break;                          // LDA flags
        case 9: put({0xa5, 0xf0 + int(pick(4))}); break;                                // LDA host mailbox
        case 10: case 11: put({0xa9, int(pick(256)), 0x85, 0xf4 + int(pick(4))}); break;// STA sub mailbox
        case 12: put({0xa5, 0xfa, 0xa9, 0x00, 0x85, 0xfa}); break;                      // collision: read, clear
        case 13: put({0xa5, int(pick(8))}); break;                                      // LDA zero page
        case 14: put({0x85, int(pick(8))}); break;                                      // STA zero page
        default: if (pick(4) == 0) put({0xa9, int(pick(64)), 0x85, 0xe2}); break;       // RAM direction
        }
    }
    put({0x4c, 0x00, 0x10});            // JMP 1000h
    rom.resize(0x1000);
    rom[0xffe] = 0x00;                  // reset vector
    rom[0xfff] = 0x10;
    return rom;
}

struct Model {
    uint8_t shared[192] = {}, zero[128] = {}, to_sub[4] = {}, to_host[4] = {};
    bool flag[192] = {};
    uint8_t direction = 0;
    bool collision = false;
};

int main()
{
    t.clk = 0;
    t.eval();
    uint64_t cpu_reads = 0, host_reads = 0, same_clock = 0, next_clock = 0, lost_mail = 0;
    for (int round = 0; round < 24; ++round) {
        const auto rom = program();
        t.reset = 1;
        t.enable = t.host_select = 0;
        auto clock = [] {
            t.clk = 1;
            t.eval();
            t.clk = 0;
            t.eval();
            ++now;
        };
        for (unsigned a = 0; a < 0x1000; ++a) {
            t.load_addr = a;
            t.rom_data = rom[a];
            clock();
        }
        t.reset = 0;
        Model m, before;                // before: without the last clock's accesses
        int next_enable = 20, host_phase = -int(pick(20));
        int expected_host = -1;
        bool host_wrote = false;        // on the last clock
        uint8_t host_wrote_at = 0;
        for (int n = 0; n < 400000; ++n) {
            // The sub-CPU's enables, and host accesses of three clocks with
            // the select on the first and the read data on the second.
            t.enable = --next_enable == 0;
            if (t.enable) next_enable = 16 + pick(9);
            t.host_select = host_phase == 0;
            if (t.host_select) {
                t.host_write = pick(2);
                t.host_wdata = pick(256);
                t.host_addr = pick(4) ? shared_byte() : 0xf8 + pick(4);
                // Often the byte that the CPU is about to access.
                const uint8_t next = uint8_t(t.cpu_addr);
                if (t.cpu_addr >= 0x200 && t.cpu_addr < 0x2c0 && pick(4)) t.host_addr = next;
                if (t.cpu_addr >= 0xf4 && t.cpu_addr < 0xf8 && pick(4)) t.host_addr = next + 4;
            }
            t.eval();
            if (host_phase == 1 && expected_host >= 0) {
                ++host_reads;
                if (t.host_rdata != expected_host && errors++ < 10)
                    std::printf("clock %llu: host read %02x: %02x, expected %02x\n", (unsigned long long)now,
                                t.host_addr, t.host_rdata, expected_host);
            }
            const Model start = m;
            const bool host = t.host_select, cpu = t.cpu_select;
            const bool host_shared = host && t.host_addr < 0xc0, cpu_shared = cpu && t.cpu_addr >= 0x200 && t.cpu_addr < 0x2c0;
            const uint8_t ha = t.host_addr, ca = uint8_t(t.cpu_addr);
            if (cpu && t.cpu_write) {
                if (cpu_shared) { m.shared[ca] = t.cpu_wdata; m.flag[ca] = true; }
                else if (t.cpu_addr < 0x80) m.zero[ca] = t.cpu_wdata;
                else if (ca >= 0xf4 && ca < 0xf8) m.to_host[ca - 0xf4] = t.cpu_wdata;
                else if (ca == 0xe2) m.direction = t.cpu_wdata & 0x3f;
                else if (ca == 0xfa) m.collision = m.collision && (t.cpu_wdata & 0x80);
            } else if (cpu && t.cpu_addr < 0x1000) {
                const int got = t.cpu_rdata;
                bool good = true;
                ++cpu_reads;
                if (cpu_shared) {
                    good = got == start.shared[ca] || got == before.shared[ca];
                    const bool missed = host_wrote && host_wrote_at == ca && got != start.shared[ca];
                    if (host_wrote && host_wrote_at == ca) ++next_clock;
                    // A read that saw a host write may clear its flag, but
                    // the RTL keeps it: the same value read twice is harmless.
                    if ((start.direction >> (ca >> 5) & 1) && !missed && !(host_wrote && host_wrote_at == ca))
                        m.flag[ca] = false;
                } else if (t.cpu_addr < 0x80) good = got == start.zero[ca];
                else if (ca >= 0xc0 && ca < 0xd8) {
                    for (int bit = 0; bit < 8; ++bit) {
                        const int at = (ca - 0xc0) * 8 + bit;
                        good &= (got >> bit & 1) == start.flag[at] || (got >> bit & 1) == before.flag[at];
                    }
                } else if (ca >= 0xf0 && ca < 0xf4) good = got == start.to_sub[ca - 0xf0] || got == before.to_sub[ca - 0xf0];
                else if (ca == 0xfa) good = (got >> 7) == start.collision;
                if (!good && errors++ < 10)
                    std::printf("clock %llu: CPU read %04x: %02x\n", (unsigned long long)now, t.cpu_addr, got);
            }
            expected_host = host_phase == 0 ? -1 : expected_host;
            host_wrote = false;
            if (host_shared) {
                if (cpu_shared && ca == ha) {
                    ++same_clock;
                    if (t.host_write || t.cpu_write) m.collision = true;
                }
                if (t.host_write) {
                    m.shared[ha] = t.host_wdata;
                    m.flag[ha] = true;
                    host_wrote = true;
                    host_wrote_at = ha;
                } else {
                    expected_host = start.shared[ha];
                    if (!(start.direction >> (ha >> 5) & 1) && !(cpu_shared && ca == ha && t.cpu_write)) m.flag[ha] = false;
                }
            } else if (host) {
                if (t.host_write) m.to_sub[ha - 0xf8] = t.host_wdata;
                else {
                    expected_host = start.to_host[ha - 0xf8];
                    lost_mail += cpu && t.cpu_write && ca == ha - 4;
                    m.to_host[ha - 0xf8] = 0;
                }
            }
            before = start;
            if (++host_phase == 3) host_phase = -int(pick(20));
            clock();
        }
        if (t.illegal) { ++errors; std::printf("round %d: illegal instruction at %04x\n", round, t.illegal_pc); }
    }
    std::printf("%llu CPU and %llu host reads, %llu accesses to one byte on the same clock, %llu a clock after a host "
                "write, %llu mailbox bytes met, %d errors\n", (unsigned long long)cpu_reads, (unsigned long long)host_reads,
                (unsigned long long)same_clock, (unsigned long long)next_clock, (unsigned long long)lost_mail, errors);
    t.final();
    return errors || same_clock < 500 || next_clock < 200 || lost_mail < 100;
}
