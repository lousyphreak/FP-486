// SPDX-License-Identifier: GPL-2.0-or-later
// The CD-ROM drive's RTL (cdrom_drive.sv with its firmware) as a drive under
// test for the CD-ROM differential test: Verilator's model of the module,
// with a card and a memory that answer after random latencies.
//
// The card is an array of 512-byte sectors (the whole SD card, which the
// BIOS mounts as slot 2); the drive's reads stream into its sector cache
// word by word with gaps, as sd_disk does. The memory behind the DMA line
// port answers each line after a random wait, and none while a host access
// is outstanding: on the board a DMA line first snoops the 486's cache,
// which needs the CPU's bus, which the CPU keeps while it waits for the
// drive. While a timer callback runs, the bench polls the registers that
// reading does not change, as a driver waiting for the drive would; the
// drive must answer them without deadlocking its DMA. The microsecond
// counter is frozen, so the firmware's timers fire only when the bench says
// so.
#include "cd_rtl.h"
#include "cd_dut.h"

#include "Vcdrom_drive.h"
#include "verilated.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

namespace {

Vcdrom_drive *t;
uint64_t now;
std::mt19937_64 rng;
uint64_t rnd(uint64_t n) { return n ? rng() % n : 0; }
bool chance(int percent) { return (int)rnd(100) < percent; }

const uint8_t *card;
uint32_t card_sectors;
uint8_t *mem;
uint32_t mem_bytes;
long watchdogs, card_reads, card_read_sectors, mem_reads, mem_writes, polls;

// ---- Card ------------------------------------------------------------------
struct {
    enum { IDLE, LATENCY, STREAM, FINISH } state = IDLE;
    long wait = 0;
    uint32_t lba = 0;
    unsigned count = 0, index = 0;
    bool bad = false;
} sd;

long sd_latency() {
    if (chance(3)) return 2000 + rnd(20000);
    if (chance(30)) return 1 + rnd(10);
    return 50 + rnd(600);
}

// Runs after each rising edge and sets the card inputs for the next one.
void sd_step() {
    t->sd_accept = 0;
    t->sd_done = 0;
    t->sd_buf_we = 0;
    switch (sd.state) {
    case sd.IDLE:
        if (!t->sd_req) {
            sd.wait = rnd(4);
            break;
        }
        if (sd.wait-- > 0) break;
        sd.lba = t->sd_lba;
        sd.count = t->sd_count;
        // As sd_disk: a read past the slot or of no or too many sectors
        // fails at once.
        sd.bad = sd.count == 0 || sd.count > 32 || (uint64_t)sd.lba + sd.count > card_sectors;
        if (sd.bad) std::printf("cd_rtl: card read of %u sectors at %u (card %u)\n", sd.count, sd.lba, card_sectors);
        t->sd_accept = 1;
        sd.state = sd.bad ? sd.FINISH : sd.LATENCY;
        sd.wait = sd_latency();
        sd.index = 0;
        break;
    case sd.LATENCY:
        if (--sd.wait <= 0) sd.state = sd.STREAM;
        break;
    case sd.STREAM:
        if (sd.index == sd.count * 128) sd.state = sd.FINISH;
        else if (chance(80)) {
            uint32_t word;
            std::memcpy(&word, card + (uint64_t)sd.lba * 512 + sd.index * 4, 4);
            t->sd_buf_addr = sd.index;
            t->sd_buf_wdata = word;
            t->sd_buf_we = 1;
            sd.index++;
        }
        break;
    case sd.FINISH:
        t->sd_done = 1;
        t->sd_error = sd.bad ? 8 : 0;
        if (!sd.bad) {
            card_reads++;
            card_read_sectors += sd.count;
        }
        sd.state = sd.IDLE;
        sd.wait = rnd(4);
        break;
    }
}

// ---- Memory behind the DMA line port -----------------------------------------
long mem_wait = -1;

void mem_step() {
    t->mem_ack = 0;
    if (!t->mem_req) {
        mem_wait = -1;
        return;
    }
    if (mem_wait < 0) mem_wait = chance(10) ? 20 + rnd(300) : rnd(8);
    if (t->cyc) return; // the CPU holds its bus
    if (mem_wait-- > 0) return;
    uint64_t at = (uint64_t)t->mem_addr << 4;
    for (int b = 0; b < 16; b++) {
        int word = b / 4, shift = 8 * (b % 4);
        if (t->mem_we) {
            if ((t->mem_sel >> b & 1) && at + b < mem_bytes) mem[at + b] = t->mem_wdata[word] >> shift;
        } else {
            uint32_t v = at + b < mem_bytes ? mem[at + b] : 0xff;
            t->mem_rdata[word] = (t->mem_rdata[word] & ~(0xffu << shift)) | v << shift;
        }
    }
    (t->mem_we ? mem_writes : mem_reads)++;
    t->mem_ack = 1;
    mem_wait = -1;
}

void tick() {
    t->clk = 1;
    t->eval();
    now++;
    if (t->watchdog) {
        watchdogs++;
        std::printf("cd_rtl: the watchdog answered a host access at clock %llu\n", (unsigned long long)now);
        std::exit(1);
    }
    if (t->trap) {
        std::printf("cd_rtl: the firmware trapped at clock %llu\n", (unsigned long long)now);
        std::exit(1);
    }
    sd_step();
    mem_step();
    t->clk = 0;
    t->eval();
}

} // namespace

void cd_rtl_init(uint64_t seed, uint8_t *memory, uint32_t memory_kib) {
    rng.seed(seed ^ 0x5bd1e995);
    mem = memory;
    mem_bytes = memory_kib * 1024;
    t = new Vcdrom_drive;
    t->freeze_usec = 1;
    t->master_enable = 1;
    t->reset = 1;
    for (int i = 0; i < 8; i++) tick();
    t->reset = 0;
    cd_rtl_settle();
}

void cd_rtl_card(const uint8_t *data, uint32_t sectors) {
    card = data;
    card_sectors = sectors;
}

// sd_disk's MOUNT: slot 2 is the whole card.
void cd_rtl_mount() {
    t->image_sectors = card_sectors;
    t->mount = 1;
    tick();
    t->mount = 0;
}

void cd_rtl_reset() {
    t->reset = 1;
    for (int i = 0; i < 8; i++) tick();
    t->reset = 0;
    sd.state = sd.IDLE;
    cd_rtl_settle();
}

uint32_t cd_rtl_io(int region, int addr, unsigned sel, int we, uint32_t wdata) {
    t->cyc = 1;
    t->stb = 1;
    t->we = we;
    t->region = region;
    t->addr = addr;
    t->sel = sel;
    t->wdata = wdata;
    tick();
    t->stb = 0;
    for (long n = 0; !t->ack; n++) {
        if (n > 50000000) {
            std::printf("cd_rtl: no acknowledge\n");
            std::exit(1);
        }
        tick();
    }
    uint32_t value = t->rdata;
    t->cyc = 0;
    tick();
    return value;
}

int cd_rtl_irq() { return t->irq; }
unsigned cd_rtl_timers() { return t->timers_armed; }

// A read of a register that reading does not change: 171h-173h, 174h-176h,
// 376h, the bus master's ports.
static void host_poll() {
    static const struct {
        int region, addr;
        unsigned sel;
    } regs[] = {{0, 0, 0xe}, {0, 1, 0x7}, {1, 1, 0x4}, {2, 0, 0xf}, {2, 1, 0xf}, {2, 0, 0x4}};
    const auto &r = regs[rnd(sizeof regs / sizeof regs[0])];
    cd_rtl_io(r.region, r.addr, r.sel, 0, 0);
    polls++;
}

// Fires the timers in mask and waits until the firmware has run their
// callbacks, polling the drive now and then while they run (half the time;
// a poll the callback did not take keeps the firmware busy, hence a limit).
void cd_rtl_fire(unsigned mask) {
    long polls_left = chance(50) ? 1 + rnd(24) : 0;
    const long gap = 1 + rnd(chance(50) ? 50 : 2000);
    t->timer_fire = mask;
    for (long n = 0; t->timers_armed & mask; n++) {
        if (n > 50000000) {
            std::printf("cd_rtl: timer %u does not fire\n", mask);
            std::exit(1);
        }
        tick();
    }
    t->timer_fire = 0;
    // The callbacks clear their armed bits as they begin.
    for (long n = 0; polls_left && t->firmware_busy; n++) {
        if (n % gap == 0) {
            host_poll();
            polls_left--;
        } else
            tick();
    }
    cd_rtl_settle();
}

// Runs until the firmware is idle: no callback running, no card read or DMA
// in flight. A step the firmware takes on its own (its DMA, a card read)
// ends here; a step waiting for a timer stays armed.
void cd_rtl_settle() {
    for (int quiet = 0; quiet < 64;) {
        tick();
        bool idle = !t->firmware_busy && !t->sd_req && sd.state == sd.IDLE && !t->mem_req;
        quiet = idle ? quiet + 1 : 0;
        if (now > (uint64_t)1 << 40) std::exit(1);
    }
}

uint64_t cd_rtl_clocks() { return now; }
long cd_rtl_watchdogs() { return watchdogs; }

void cd_rtl_stats(char *out, size_t size) {
    std::snprintf(out, size,
                  "%llu clocks, card %ld reads (%ld sectors), DMA %ld line reads %ld line writes, %ld polls",
                  (unsigned long long)now, card_reads, card_read_sectors, mem_reads, mem_writes, polls);
}

void cd_rtl_final() {
    t->final();
    delete t;
}

// The RTL has no CD audio output yet and does not show its timer periods.
extern "C" const cd_dut_t cd_rtl_dut = {
    "rtl", cd_rtl_init, cd_rtl_card, cd_rtl_mount, cd_rtl_reset, cd_rtl_io, cd_rtl_irq, cd_rtl_timers,
    cd_rtl_fire, cd_rtl_settle, cd_rtl_stats, nullptr, nullptr,
};
