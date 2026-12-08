// SPDX-License-Identifier: GPL-2.0-or-later
// Drives the IDE hard disk RTL and 86Box's IDE controller (hdc_ide.c at v6.0,
// fetched by the Makefile and wrapped by ide_86box.c) with the same random
// port accesses on the same disk image, and compares every value read, the
// interrupt line, the status and the images.
//
// The RTL's card port talks to a card model with random latency and gaps.
// 86Box finishes a command step when the test bench fires its timer, which
// happens when the RTL has finished the same step ("settling"); before every
// access both sides are settled, except for accesses made on purpose while
// the RTL waits for the (then frozen) card or for a reset, where both must
// look busy. A reset ends in 86Box when the RTL's reset timer runs out, unless
// an access ends it first.
//
// Where the RTL deliberately differs from 86Box, the test bench avoids the
// case instead of comparing it:
//  - The data port is used only while DRQ is set, in the command's direction.
//    86Box moves its buffer pointer on any access, and a stray write can start
//    a sector commit of its own; the RTL ignores such accesses.
//  - No 32-bit data access starts at a sector's last word. 86Box would take
//    the upper half from the next sector's buffer before loading it.
//  - INTRQ is compared as "nIEN clear and the selected drive's interrupt
//    pending", which is what the RTL drives. 86Box updates its line only when
//    nIEN is cleared, not when it is set.
//  - VERIFY is never sent while IDENTIFY data is pending. 86Box accepts it then
//    as a workaround for one Intel board.
//  - The card never fails, since 86Box's image never does, and the device is
//    never reset while a sector commit is in progress: the RTL cannot take
//    back a write the card has started.
//
// Usage: Vide_tb SCENARIO [SEED] [STEPS]
#include "ide_ref.h"

#include "Vide_tb.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>

enum { P_IDLE, P_DELAY, P_READ_WAIT, P_WRITE, P_FORMAT, P_DIVIDE, P_MOUNT };

static Vide_tb *t;
static uint64_t now = 0;
static int errors = 0;

// The last accesses, printed with the first failure.
static char trace[64][96];
static unsigned trace_next = 0;
#define TRACE(...) std::snprintf(trace[trace_next++ % 64], sizeof trace[0], __VA_ARGS__)
static void dump_trace() {
    for (unsigned i = trace_next > 64 ? trace_next - 64 : 0; i < trace_next; i++) std::printf("  %s\n", trace[i % 64]);
}

#define FAIL(...)                                                                                  \
    do {                                                                                           \
        if (errors == 0) dump_trace();                                                             \
        if (++errors <= 25) {                                                                      \
            std::printf("FAIL at clock %llu: ", (unsigned long long)now);                          \
            std::printf(__VA_ARGS__);                                                              \
            std::printf("\n");                                                                     \
        }                                                                                          \
        if (errors > 200) std::exit(1);                                                            \
    } while (0)

static std::mt19937_64 rng;
static uint64_t rnd(uint64_t n) { return n ? rng() % n : 0; }
static bool chance(int percent) { return (int)rnd(100) < percent; }

static ref_image_t *rtl_image, *ref_image;
static uint32_t sectors;

// Coverage.
static long n_access, n_reads, n_data_words, n_states, n_busy_access, n_reset_access, n_invalidate;
static long n_cmd[256], n_ok[256], n_failed[256], n_card_reads, n_card_read_sectors, n_card_writes;
static int last_cmd = -1;
static unsigned cfg_heads = 16, cfg_sectors = 63, specify_heads, specify_sectors;

// ---- Card model ----------------------------------------------------------
struct Card {
    enum { IDLE, LATENCY, STREAM, FINISH } state = IDLE;
    bool frozen = false;
    long wait = 0;
    bool write = false;
    uint32_t lba = 0;
    unsigned count = 0, index = 0, pending_index = 0;
    bool pending = false;
    // Card errors for the errors scenario: let fail_skip transfers pass, then
    // fail fail_count of them.
    int fail_skip = 0, fail_count = 0;
    bool failing = false;
    uint32_t loaded = ~0u;
    uint8_t sector[512];
    uint8_t data[32 * 512];
} card;

static long card_latency() {
    if (chance(5)) return 2000 + rnd(6000);
    if (chance(30)) return 1 + rnd(10);
    return 20 + rnd(400);
}

// Runs after each rising edge and sets the card inputs for the next one.
static void card_step() {
    t->sd_accept = 0;
    t->sd_done = 0;
    t->sd_buf_we = 0;
    if (card.frozen) return;
    switch (card.state) {
    case Card::IDLE:
        if (!t->sd_req) {
            card.wait = rnd(3);
            break;
        }
        if (card.wait > 0) {
            card.wait--;
            break;
        }
        card.write = t->sd_write;
        card.lba = t->sd_lba;
        card.count = t->sd_count;
        if (card.count == 0 || card.count > (card.write ? 1u : 16u))
            FAIL("card %s of %u sectors", card.write ? "write" : "read", card.count);
        if ((uint64_t)card.lba + card.count > sectors)
            FAIL("card %s of %u sectors at %u, past the image's %u", card.write ? "write" : "read", card.count,
                 card.lba, sectors);
        if (card.count == 0 || card.count > 32 || (uint64_t)card.lba + card.count > sectors) card.count = 0;
        card.failing = false;
        if (card.fail_count > 0) {
            if (card.fail_skip > 0) card.fail_skip--;
            else {
                card.failing = true;
                card.fail_count--;
            }
        }
        t->sd_accept = 1;
        card.state = Card::LATENCY;
        card.wait = card_latency();
        card.index = 0;
        card.pending = false;
        break;
    case Card::LATENCY:
        if (--card.wait <= 0) card.state = Card::STREAM;
        break;
    case Card::STREAM:
        if (card.write) {
            if (card.pending) {
                std::memcpy(&card.data[card.pending_index * 4], &t->sd_buf_rdata, 4);
                card.pending = false;
            }
            if (card.index == card.count * 128) {
                for (unsigned s = 0; s < card.count && !card.failing; s++)
                    image_write(rtl_image, card.lba + s, &card.data[s * 512]);
                card.state = Card::FINISH;
            } else if (chance(80)) {
                t->sd_buf_addr = card.index;
                card.pending_index = card.index++;
                card.pending = true;
            }
        } else if (card.index == card.count * 128) {
            card.state = Card::FINISH;
        } else if (chance(85)) {
            uint32_t s = card.lba + card.index / 128;
            if (card.loaded != s) {
                image_read(rtl_image, s, card.sector);
                card.loaded = s;
            }
            uint32_t word;
            std::memcpy(&word, &card.sector[(card.index % 128) * 4], 4);
            t->sd_buf_addr = card.index;
            t->sd_buf_wdata = word;
            t->sd_buf_we = 1;
            card.index++;
        }
        break;
    case Card::FINISH:
        t->sd_done = 1;
        t->sd_error = card.failing ? 0x08 : 0;
        if (card.write) n_card_writes++;
        else {
            n_card_reads++;
            n_card_read_sectors += card.count;
        }
        card.loaded = ~0u;
        card.state = Card::IDLE;
        card.wait = rnd(3);
        break;
    }
}

static uint64_t debug_from = ~0ull;
static void tick() {
    t->clk = 1;
    t->eval();
    now++;
    if (now >= debug_from && now < debug_from + 40)
        std::printf("  clock %llu: phase %d busy %d status %02x srst %d stb %d ctrl %d we %d wdata %08x sd_req %d\n",
                    (unsigned long long)now, t->phase, t->busy, t->status, t->srst, t->stb, t->ctrl_cyc, t->we,
                    t->wdata, t->sd_req);
    card_step();
    t->clk = 0;
    t->eval();
}

// ---- Port accesses ---------------------------------------------------------
static uint32_t bus(bool ctrl, int addr, unsigned sel, bool we, uint32_t wdata) {
    t->cmd_cyc = !ctrl;
    t->ctrl_cyc = ctrl;
    t->stb = 1;
    t->we = we;
    t->addr = addr;
    t->sel = sel;
    t->wdata = wdata;
    tick();
    t->stb = 0;
    if (!t->ack) FAIL("no acknowledge");
    uint32_t value = t->rdata;
    t->cmd_cyc = 0;
    t->ctrl_cyc = 0;
    tick();
    return value;
}

// One access of 1, 2 or 4 bytes to both sides; returns 86Box's value. Like
// the CPU, the RTL side splits an access that crosses a dword.
static uint32_t port(uint16_t address, int width, bool we, uint32_t value = 0) {
    uint32_t mask = width == 4 ? ~0u : (1u << (8 * width)) - 1;
    n_access++;
    uint32_t got = 0;
    for (int done = 0; done < width;) {
        int at = (address + done) & 3;
        int part = std::min(width - done, 4 - at);
        unsigned sel = ((1u << part) - 1) << at;
        uint32_t piece = bus(address == 0x3f6, ((address + done) >> 2) & 1, sel, we,
                             (uint32_t)((uint64_t)value >> (8 * done)) << (8 * at));
        got |= (uint32_t)((uint64_t)((piece >> (8 * at)) & (part == 4 ? ~0u : (1u << (8 * part)) - 1)) << (8 * done));
        done += part;
    }
    if (we) {
        TRACE("%8llu out %x/%d %0*x  (status %02x phase %d)", (unsigned long long)now, address, width, 2 * width,
              value & mask, ref_status(), t->phase);
        if (width == 1) ref_outb(address, value);
        else if (width == 2) ref_outw(address, value);
        else ref_outl(address, value);
        return 0;
    }
    n_reads++;
    uint32_t want = width == 1 ? ref_inb(address) : width == 2 ? ref_inw(address) : ref_inl(address);
    if (address != 0x1f0 || ref_selected())
        TRACE("%8llu in  %x/%d %0*x  (RTL %0*x, phase %d)", (unsigned long long)now, address, width, 2 * width, want,
              2 * width, got & mask, t->phase);
    got &= mask;
    if (got != want)
        FAIL("read %x (%d bytes): %0*x, 86Box %0*x", address, width, 2 * width, got, 2 * width, want);
    return want;
}

static void check_state() {
    n_states++;
    if (t->resetting != (ref_board_pending() != 0))
        FAIL("reset running: RTL %d, 86Box %d", t->resetting, ref_board_pending());
    if (t->irq != ref_irq()) FAIL("IRQ: RTL %d, 86Box %d", t->irq, ref_irq());
    port(0x3f6, 1, false);
    port(0x1f1, 1, false);
    port(0x1f2, 2, false);
    port(0x1f4, 2, false);
    port(0x1f6, 1, false);
}

// Lets both sides finish their pending command steps.
static void settle() {
    card.frozen = false;
    long n = 0;
    while (t->busy) {
        tick();
        if (++n > 20000000) {
            FAIL("the drive stays busy (phase %d)", t->phase);
            std::exit(1);
        }
    }
    if (ref_device_pending()) TRACE("%8llu settle", (unsigned long long)now);
    for (int fired = 0; ref_device_pending(); fired++) {
        if (fired > 1000) {
            FAIL("86Box keeps scheduling steps");
            std::exit(1);
        }
        ref_fire_device();
    }
    check_state();
    if (last_cmd >= 0 && !(ref_status() & 0x88)) {
        if (ref_status() & 0x01) n_failed[last_cmd]++;
        else n_ok[last_cmd]++;
        if (last_cmd == 0x91 && !(ref_status() & 0x01)) {
            cfg_heads = specify_heads;
            cfg_sectors = specify_sectors;
        }
        last_cmd = -1;
    }
}

static void finish_reset() {
    TRACE("%8llu reset ends", (unsigned long long)now);
    while (t->resetting) tick();
    ref_fire_board();
    check_state();
}

// ---- Fuzz ------------------------------------------------------------------
enum Dir { NONE, IN, OUT };
static Dir data_direction() {
    if (!(ref_status() & 0x08) || ref_selected()) return NONE;
    switch (ref_command()) {
    case 0x20: case 0x21: case 0xc4: case 0xec: return IN;
    case 0x30: case 0x31: case 0xc5: case 0x50: return OUT;
    default: return NONE;
    }
}

static bool srst_on = false, nien_on = false;
static uint32_t next_lba = 0, recent_lba = 0, recent_count = 1, recent_end = 0;
static bool present() { return sectors >= 1008; }
static uint32_t tracks() { return sectors / 1008 > 65535 ? 65535 : sectors / 1008; }

static void write_devctl(bool srst, bool nien) {
    srst_on = srst;
    nien_on = nien;
    port(0x3f6, 1, true, (srst ? 4 : 0) | (nien ? 2 : 0) | (chance(20) ? rnd(256) & 0xf9 : 0));
}

// Writes the task file in one of several layouts, ending with the command
// (cmd < 0: none).
static void write_taskfile(uint8_t features, uint8_t count, uint8_t sector, uint16_t cylinder, uint8_t drive_head,
                           int cmd) {
    switch (rnd(3)) {
    case 0:
        port(0x1f1, 1, true, features);
        port(0x1f2, 1, true, count);
        port(0x1f3, 1, true, sector);
        port(0x1f4, 1, true, cylinder & 0xff);
        port(0x1f5, 1, true, cylinder >> 8);
        port(0x1f6, 1, true, drive_head);
        if (cmd >= 0) port(0x1f7, 1, true, cmd);
        break;
    case 1:
        port(0x1f1, 2, true, features | count << 8);
        port(0x1f3, 1, true, sector);
        port(0x1f4, 2, true, cylinder);
        if (cmd >= 0) port(0x1f6, 2, true, drive_head | cmd << 8);
        else port(0x1f6, 1, true, drive_head);
        break;
    default:
        port(0x1f1, 1, true, features);
        port(0x1f2, 2, true, count | sector << 8);
        if (cmd >= 0) port(0x1f4, 4, true, cylinder | drive_head << 16 | (uint32_t)cmd << 24);
        else {
            port(0x1f4, 2, true, cylinder);
            port(0x1f6, 1, true, drive_head);
        }
        break;
    }
}

static uint8_t pick_count() {
    if (chance(25)) return 1;
    if (chance(50)) return 2 + rnd(7);
    if (chance(70)) return 9 + rnd(32);
    if (chance(40)) return 0;
    return rnd(256);
}

// A transfer command's address and count, in LBA or CHS form.
static void transfer_command(int cmd) {
    uint8_t count = pick_count();
    unsigned n = count ? count : 256;
    uint8_t device = chance(3) ? 0x10 : 0x00;
    if (chance(8)) {
        port(0x1f2, 1, true, count);
        port(0x1f7, 1, true, cmd);
        next_lba += n;
        return;
    }
    if (chance(70)) {
        uint32_t start;
        uint32_t span = sectors ? sectors : 1;
        if (chance(35)) start = next_lba;
        // Around the oldest sector the 32-sector ring still holds after a long
        // read and its read-ahead of 8.
        else if (recent_end - recent_lba > 24 && chance(25)) start = recent_end - 34 + rnd(12);
        else if (chance(35)) start = recent_lba + rnd(recent_count + 8) - rnd(4);
        else if (chance(30)) start = rnd(span);
        else if (chance(40)) start = span - n + rnd(3) - (chance(50) ? rnd(300) : 0);
        else if (chance(40)) start = rnd(64);
        else if (chance(50)) start = span + rnd(64);
        else start = rnd(1u << 28);
        start &= 0x0fffffff;
        next_lba = start + n;
        if (cmd == 0x20 || cmd == 0x21 || cmd == 0xc4) {
            recent_lba = start;
            recent_count = n < 64 ? n : 64;
            recent_end = start + n;
        }
        write_taskfile(rnd(256), count, start & 0xff, start >> 8, 0xe0 | device | (start >> 24 & 0xf), cmd);
    } else {
        // Mostly inside the current geometry, often near a track's end.
        uint32_t cylinders = cfg_heads && cfg_sectors ? sectors / (cfg_heads * cfg_sectors) : 0;
        uint16_t cylinder = chance(80) && cylinders ? rnd(cylinders < 65536 ? cylinders : 65536) : rnd(65536);
        uint8_t head = chance(85) ? (chance(30) ? cfg_heads - 1 : rnd(cfg_heads)) : rnd(16);
        uint8_t sector = chance(85) ? (chance(30) ? cfg_sectors - rnd(3) : 1 + rnd(cfg_sectors))
                         : chance(50) ? 0 : rnd(256);
        write_taskfile(rnd(256), count, sector, cylinder, 0xa0 | device | head, cmd);
    }
}

static void command_action() {
    static const uint8_t features_data[] = {0x00, 0x01, 0x02, 0x03, 0x08, 0x09, 0x0b, 0x0c, 0x10,
                                            0x12, 0x20, 0x22, 0x40, 0x42, 0x45};
    static const uint8_t other[] = {0x00, 0xe0, 0xe1, 0xe3, 0xe5, 0xe6, 0xc8, 0xc9, 0xca, 0xcb, 0xa0, 0xa1, 0x08};
    int roll = rnd(100);
    int cmd;
    if (roll < 26) cmd = chance(80) ? 0x20 : 0x21;
    else if (roll < 36) cmd = 0xc4;
    else if (roll < 48) cmd = chance(80) ? 0x30 : 0x31;
    else if (roll < 54) cmd = 0xc5;
    else if (roll < 58) cmd = chance(80) ? 0x40 : 0x41;
    else if (roll < 60) cmd = 0x50;
    if (roll < 60) {
        if (cmd == 0x40 || cmd == 0x41) {
            if (ref_command() == 0xec && (ref_status() & 0x88)) return;
        }
        n_cmd[cmd]++;
        last_cmd = ref_status() & 0x88 ? -1 : cmd;
        transfer_command(cmd);
        return;
    }
    uint8_t device = chance(4) ? 0x10 : 0x00;
    uint8_t lba = chance(50) ? 0x40 : 0x00;
    bool taken = !(ref_status() & 0x88);
    if (roll < 63) cmd = 0x70 | rnd(16), write_taskfile(rnd(256), rnd(256), rnd(256),
                                                       chance(50) ? tracks() + rnd(3) - 1 : rnd(tracks() + 3),
                                                       0xa0 | lba | device | rnd(16), cmd);
    else if (roll < 65) cmd = 0x10 | rnd(16), write_taskfile(rnd(256), rnd(256), rnd(256), rnd(65536),
                                                       0xa0 | lba | device | rnd(16), cmd);
    else if (roll < 70) cmd = 0xec, port(0x1f6, 1, true, 0xa0 | lba | device), port(0x1f7, 1, true, cmd);
    else if (roll < 74) {
        cmd = 0xef;
        uint8_t f = chance(60) ? 0x03 : chance(50) ? (chance(50) ? 0x66 : 0xcc) : chance(50) ? 0x5d : rnd(256);
        uint8_t d = chance(25)   ? 0x0b + rnd(2)
                    : chance(80) ? features_data[rnd(sizeof features_data)]
                                 : rnd(256);
        write_taskfile(f, d, rnd(256), rnd(65536), 0xa0 | lba | device, cmd);
    } else if (roll < 78) {
        cmd = 0xc6;
        static const uint8_t edges[] = {0, 1, 2, 3, 15, 16, 17, 255};
        port(0x1f2, 1, true, chance(50) ? 2 + rnd(15) : chance(70) ? edges[rnd(8)] : rnd(256));
        port(0x1f7, 1, true, cmd);
    } else if (roll < 81) {
        cmd = 0x91;
        static const uint8_t spt[] = {63, 63, 17, 32, 1, 0, 255, 63};
        uint8_t s = spt[rnd(8)], h = chance(50) ? 15 : rnd(16);
        specify_heads = h + 1;
        specify_sectors = s ? s : 256;
        write_taskfile(rnd(256), s, rnd(256), rnd(65536), 0xa0 | device | h, cmd);
    } else if (roll < 83) cmd = 0x90, port(0x1f7, 1, true, cmd);
    else if (roll < 86) cmd = 0xf8, port(0x1f6, 1, true, 0xa0 | lba | device | rnd(16)), port(0x1f7, 1, true, cmd);
    else if (roll < 93) cmd = other[rnd(sizeof other)], port(0x1f7, 1, true, cmd);
    else cmd = rnd(256), port(0x1f7, 1, true, cmd);
    n_cmd[cmd]++;
    last_cmd = taken ? cmd : -1;
}

static void data_action(Dir dir) {
    bool whole = chance(85);
    for (;;) {
        int word = ref_pos() / 2;
        int left = 256 - word;
        int width = left >= 2 && chance(65) ? 4 : chance(90) ? 2 : 1;
        if (dir == IN) port(0x1f0, width, false);
        else port(0x1f0, width, true, width == 4 ? (uint32_t)rng() : rnd(1u << (8 * width)));
        n_data_words += width == 4 ? 2 : 1;
        int done = width == 4 ? 2 : 1;
        if (done >= left || (!whole && chance(15))) break;
    }
}

static void register_read_action() {
    static const uint16_t bytes[] = {0x1f1, 0x1f2, 0x1f3, 0x1f4, 0x1f5, 0x1f6, 0x1f7, 0x3f6};
    switch (rnd(4)) {
    case 0: port(bytes[rnd(8)], 1, false); break;
    case 1: port(0x1f1 + rnd(3), 2, false); break;
    case 2: port(0x1f4 + rnd(3), 2, false); break;
    default: port(0x1f4, 4, false); break;
    }
}

static void register_write_action() {
    switch (rnd(4)) {
    case 0: port(0x1f1 + rnd(6), 1, true, rnd(256)); break;
    case 1: port(0x1f1 + rnd(5), 2, true, rnd(65536) & (chance(80) ? 0xefff : 0xffff)); break;
    case 2: port(0x1f6, 1, true, 0xa0 | (chance(30) ? 0x10 : 0) | rnd(0x50)); break;
    default: port(0x1f4, 2, true, rnd(65536)); break;
    }
}

// Accesses that must find both sides busy: the RTL is waiting for the
// frozen card, 86Box has the step pending.
static void busy_actions() {
    card.frozen = true;
    long n = 0;
    while (t->busy && t->phase == P_DELAY && n++ < 100000) tick();
    for (int i = 0; i < 4; i++) tick(); // a cache hit leaves the read wait at once
    if ((t->phase == P_READ_WAIT || t->phase == P_WRITE) && ref_device_pending() && !t->resetting) {
        int phase = t->phase;
        for (int i = 1 + rnd(3); i > 0; i--) {
            n_busy_access++;
            switch (rnd(5)) {
            case 0: register_read_action(); break;
            case 1: port(0x3f6, 1, false); break;
            case 2: register_write_action(); break;
            case 3: port(0x1f7, 1, true, chance(50) ? 0x20 : rnd(256)); break;
            default: write_devctl(srst_on, chance(50)); break; // no reset during a commit
            }
            if (!t->busy || t->phase != phase)
                FAIL("the drive left phase %d for %d (busy %d) while the card was frozen", phase, t->phase, t->busy);
        }
    }
    card.frozen = false;
}

static void reset_actions() {
    while (t->resetting && t->reset_count > 50 && chance(60)) {
        n_reset_access++;
        switch (rnd(6)) {
        case 0: register_read_action(); break;
        case 1: register_write_action(); break;
        case 2: port(0x1f6, 1, true, 0xa0 | (chance(60) ? 0x10 : 0)); break;
        case 3: port(0x1f7, 1, true, rnd(256)); break;
        case 4: write_devctl(chance(30), nien_on); break;
        default: port(0x3f6, 1, false); break;
        }
    }
    if (t->resetting && chance(80)) finish_reset();
}

static void invalidate_action() {
    if ((ref_status() & 0x88) || t->resetting || !present()) return;
    uint8_t data[512];
    uint32_t sector = chance(70) ? (recent_lba + rnd(recent_count + 8)) % sectors : rnd(sectors);
    next_lba = sector;
    for (int i = 1 + rnd(4); i > 0; i--, sector = (sector + 1) % sectors) {
        for (auto &b : data) b = rng();
        image_write(rtl_image, sector, data);
        image_write(ref_image, sector, data);
    }
    t->invalidate = 1;
    tick();
    t->invalidate = 0;
    n_invalidate++;
}

static void compare_images() {
    int64_t s = image_difference(rtl_image, ref_image);
    if (s >= 0) FAIL("images differ at sector %lld", (long long)s);
}

// ---- Card errors -------------------------------------------------------------
// 86Box's image never fails, so this scenario checks the RTL alone: a failed
// card transfer ends the command with UNC on the sector that needed it.
static uint32_t rtl_port(uint16_t address, int width, bool we, uint32_t value = 0) {
    int lane = address & 3;
    unsigned sel = ((1u << width) - 1) << lane;
    uint32_t got = bus(address == 0x3f6, (address >> 2) & 1, sel, we, value << (8 * lane));
    return (got >> (8 * lane)) & (width == 4 ? ~0u : (1u << (8 * width)) - 1);
}

static void rtl_settle() {
    for (long n = 0; t->busy; n++) {
        tick();
        if (n > 20000000) {
            FAIL("the drive stays busy");
            std::exit(1);
        }
    }
}

static void rtl_command(uint32_t lba, uint8_t count, uint8_t cmd) {
    rtl_port(0x1f2, 2, true, count | (lba & 0xff) << 8);
    rtl_port(0x1f4, 4, true, (lba >> 8 & 0xffff) | (0xe0 | (lba >> 24 & 0xf)) << 16 | (uint32_t)cmd << 24);
}

static void expect_status(const char *what, uint8_t status, uint8_t error) {
    rtl_settle();
    uint8_t s = rtl_port(0x3f6, 1, false), e = rtl_port(0x1f1, 1, false);
    if (s != status || ((status & 1) && e != error) || !t->irq)
        FAIL("%s: status %02x error %02x IRQ %d, expected %02x/%02x with IRQ", what, s, e, t->irq, status, error);
    rtl_port(0x1f7, 1, false);
}

static void read_sectors(const char *what, uint32_t lba, unsigned count) {
    uint8_t want[512];
    for (unsigned s = 0; s < count; s++) {
        rtl_settle();
        uint8_t status = rtl_port(0x1f7, 1, false);
        if (status != 0x58) {
            FAIL("%s: sector %u: status %02x", what, s, status);
            return;
        }
        image_read(rtl_image, lba + s, want);
        for (int w = 0; w < 128; w++) {
            uint32_t got = rtl_port(0x1f0, 4, false), expected;
            std::memcpy(&expected, &want[4 * w], 4);
            if (got != expected) {
                FAIL("%s: sector %u word %d: %08x, image %08x", what, s, w, got, expected);
                return;
            }
        }
    }
}

static void write_sector(uint8_t fill) {
    rtl_settle();
    for (int w = 0; w < 128; w++) rtl_port(0x1f0, 4, true, fill * 0x01010101u);
}

static void errors_scenario() {
    uint8_t sector[512];

    card.fail_count = 1;
    rtl_command(1000, 4, 0x20);
    expect_status("failed read", 0x51, 0x40);
    rtl_command(1000, 4, 0x20);
    read_sectors("read after a failed one", 1000, 4);

    // The second fetch of a long read fails at its first sector, 16.
    card.fail_skip = 1;
    card.fail_count = 1;
    rtl_command(4000, 24, 0x20);
    read_sectors("read before the failed fetch", 4000, 16);
    expect_status("failed fetch", 0x51, 0x40);
    rtl_command(4016, 8, 0x20);
    read_sectors("read after the failed fetch", 4016, 8);

    image_read(rtl_image, 2000, sector);
    card.fail_count = 1;
    rtl_command(2000, 1, 0x30);
    write_sector(0xa5);
    expect_status("failed write", 0x51, 0x40);
    rtl_command(2000, 1, 0x20);
    read_sectors("sector after a failed write", 2000, 1);
    rtl_command(2000, 2, 0x30);
    write_sector(0x5a);
    write_sector(0x3c);
    expect_status("write", 0x50, 0);
    rtl_command(2000, 2, 0x20);
    read_sectors("written sectors", 2000, 2);
    image_read(rtl_image, 2001, sector);
    if (sector[0] != 0x3c || sector[511] != 0x3c) FAIL("second written sector holds %02x", sector[0]);

    card.fail_skip = 1;
    card.fail_count = 1;
    rtl_command(3000, 3, 0x50);
    write_sector(0);
    expect_status("failed format", 0x51, 0x40);
    for (uint32_t s = 3000; s < 3003; s++) {
        image_read(rtl_image, s, sector);
        bool zero = sector[0] == 0 && sector[100] == 0 && sector[511] == 0;
        if (zero != (s != 3001)) FAIL("format: sector %u %s", s, zero ? "zeroed" : "kept");
    }
    if (card.fail_count != 0) FAIL("not every card error was used");

    // The ring after a 64-sector read and its read-ahead holds 6040..6071:
    // those come from the cache, the eight before them from the card. (A
    // read's last sector raises no interrupt, so no expect_status here.)
    rtl_command(6000, 64, 0x20);
    read_sectors("long read", 6000, 64);
    rtl_settle();
    for (int n = 0; n < 2000; n++) tick();
    long sectors_before = n_card_read_sectors;
    rtl_command(6040, 32, 0x20);
    read_sectors("cached re-read", 6040, 32);
    // Only its own read-ahead, 6072..6079.
    if (n_card_read_sectors - sectors_before != 8)
        FAIL("cached re-read fetched %ld sectors", n_card_read_sectors - sectors_before);
    rtl_command(6000, 64, 0x20);
    read_sectors("long read", 6000, 64);
    rtl_settle();
    for (int n = 0; n < 2000; n++) tick();
    rtl_command(6032, 8, 0x20);
    read_sectors("read before the ring", 6032, 8);
}

static void fuzz(long steps) {
    for (long step = 0; step < steps; step++) {
        settle();
        if (t->resetting) {
            reset_actions();
            continue;
        }
        Dir dir = data_direction();
        if (dir != NONE && chance(96)) data_action(dir);
        else {
            int roll = rnd(100);
            if (roll < 45) command_action();
            else if (roll < 55) register_read_action();
            else if (roll < 62) register_write_action();
            else if (roll < 66) write_devctl(!srst_on && chance(25), srst_on ? nien_on : chance(30));
            else if (roll < 70) {
                if (srst_on) write_devctl(false, nien_on);
                else port(0x1f6, 1, true, (chance(50) ? 0xb0 : 0xa0) | rnd(16));
            } else if (roll < 73) invalidate_action();
            else if (roll < 80 && (ref_selected() || !present())) port(0x1f0, 1 << rnd(3), chance(50), rng());
            else if (srst_on) write_devctl(false, nien_on);
            else command_action();
        }
        if (t->busy && t->phase == P_DELAY && t->delay > 20 && ref_device_pending() && chance(30))
            port(0x3f6, 1, false);
        if (t->busy && chance(25)) busy_actions();
        if (step % 256 == 255) {
            settle();
            compare_images();
        }
    }
}

int main(int argc, char **argv) {
    const char *name = argc > 1 ? argv[1] : "hdd";
    uint64_t seed = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 1;
    long steps = argc > 3 ? std::strtol(argv[3], nullptr, 0) : 3000;
    static const struct {
        const char *name;
        uint32_t sectors;
    } scenarios[] = {{"absent", 0}, {"tiny", 1000}, {"small", 40 * 1008 + 7}, {"hdd", 524288},
                     {"big", 20000000}, {"huge", 70000000}, {"errors", 524288}};
    bool known = false;
    for (auto &s : scenarios)
        if (!std::strcmp(name, s.name)) sectors = s.sectors, known = true;
    if (!known) {
        std::printf("unknown scenario %s\n", name);
        return 2;
    }
    rng.seed(seed);
    if (std::getenv("IDE_DEBUG_FROM")) debug_from = std::strtoull(std::getenv("IDE_DEBUG_FROM"), nullptr, 0);
    t = new Vide_tb;
    rtl_image = image_new(sectors);
    ref_image = image_new(sectors);
    ref_init(ref_image);

    t->reset = 1;
    for (int i = 0; i < 4; i++) tick();
    t->reset = 0;
    t->image_sectors = sectors;
    t->mount = 1;
    tick();
    t->mount = 0;
    settle();

    if (!std::strcmp(name, "errors")) {
        errors_scenario();
        std::printf("%s errors: %llu clocks, %d errors\n", errors ? "FAILED" : "PASSED", (unsigned long long)now,
                    errors);
        return errors != 0;
    }
    fuzz(steps);

    settle();
    if (t->resetting) finish_reset();
    for (int quiet = 0; quiet < 200; quiet = card.state == Card::IDLE && !t->sd_req ? quiet + 1 : 0) tick();
    compare_images();

    std::printf("%s %s seed %llu: %ld steps, %ld accesses (%ld reads, %ld while busy, %ld during resets), "
                "%ld data words, %ld state checks, %ld invalidations, card %ld reads (%ld sectors) %ld writes, "
                "%llu clocks, %d errors\n",
                errors ? "FAILED" : "PASSED", name, (unsigned long long)seed, steps, n_access, n_reads, n_busy_access,
                n_reset_access, n_data_words, n_states, n_invalidate, n_card_reads, n_card_read_sectors,
                n_card_writes, (unsigned long long)now, errors);
    if (std::getenv("IDE_COVERAGE")) {
        for (int c = 0; c < 256; c++)
            if (n_cmd[c]) std::printf("  command %02x: %ld sent, %ld done, %ld failed\n", c, n_cmd[c], n_ok[c], n_failed[c]);
    }
    delete t;
    image_free(rtl_image);
    image_free(ref_image);
    return errors != 0;
}
