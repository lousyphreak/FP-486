// SPDX-License-Identifier: GPL-2.0-or-later
// Drives the IDE hard disk RTL and its bus master (ide_disk, ide_busmaster)
// and 86Box's IDE controller and SFF-8038i bus master (hdc_ide.c and
// hdc_ide_sff8038i.c at v6.0, fetched by the Makefile and wrapped by
// ide_86box.c) with the same random port accesses on the same disk image and
// memory, and compares every value read, the interrupt line, the status, the
// images and memory.
//
// DMA commands run with PRD tables that fit their data, end short or run
// long, with the bus master started before the command or after the drive
// waits for it. The RTL's bus master moves 16-byte lines through a memory
// model with random latency; 86Box moves a command's data at once.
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
//  - The status is compared only between a DMA command's start and end, not
//    during its data phase: 86Box shows DRQ until it moves all the data at
//    once.
//  - A WRITE DMA whose table ends before its data aborts in both, but 86Box
//    then writes nothing while the RTL has committed the whole sectors it
//    received. The bench copies those sectors to 86Box's image.
//  - The images are compared only while the RTL holds no sectors of a PIO
//    write in its buffer: 86Box writes each sector as it is reported done,
//    the RTL when the buffer fills or the data ends. A run that ends during
//    such a write ends with a soft reset, which commits them.
//  - The table pointers stay inside the 1 MiB memory: 86Box wraps them at
//    the size of memory, the RTL keeps all 32 bits as the PIIX3 does.
//  - Outside the DMA test steps, the bench stops the bus master before a DMA
//    command. 86Box keeps the descriptor a command ended on, so a later
//    command on a still running bus master would move that region again.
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
#include <vector>

enum { P_IDLE, P_DELAY, P_READ_WAIT, P_WRITE, P_FORMAT, P_DIVIDE, P_MOUNT, P_DMA_END };

static Vide_tb *t;
static uint64_t now = 0;
static int errors = 0;

// The last accesses, printed with the first failure.
#ifndef TRACE_LINES
#define TRACE_LINES 256
#endif
static char trace[TRACE_LINES][96];
static unsigned trace_next = 0;
#define TRACE(...) std::snprintf(trace[trace_next++ % TRACE_LINES], sizeof trace[0], __VA_ARGS__)
static void dump_trace() {
    for (unsigned i = trace_next > TRACE_LINES ? trace_next - TRACE_LINES : 0; i < trace_next; i++) std::printf("  %s\n", trace[i % TRACE_LINES]);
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
static long n_cmd[256], n_ok[256], n_failed[256], n_card_reads, n_card_read_sectors, n_card_writes, n_card_write_sectors;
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
// Sectors the RTL committed, for syncing a WRITE DMA that 86Box dropped.
static std::vector<uint32_t> written;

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
        if (card.count == 0 || card.count > (card.write ? 32u : 16u))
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
                for (unsigned s = 0; s < card.count && !card.failing; s++) {
                    n_card_write_sectors++;
                    image_write(rtl_image, card.lba + s, &card.data[s * 512]);
                    written.push_back(card.lba + s);
                }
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

// ---- Memory behind the bus master's line port --------------------------------
// Both sides see the same contents; the RTL's port answers after a random
// latency. Bytes past the end read as FFh and ignore writes, as outside RAM.
static const uint32_t MEM_KIB = 1024, MEM_BYTES = MEM_KIB * 1024;
static std::vector<uint8_t> rtl_mem(MEM_BYTES), ref_mem(MEM_BYTES);
static long mem_wait = -1, n_mem_reads, n_mem_writes;

static void mem_step() {
    t->mem_ack = 0;
    if (!t->mem_req) {
        mem_wait = -1;
        return;
    }
    if (mem_wait < 0) mem_wait = chance(10) ? 20 + rnd(300) : rnd(8);
    if (mem_wait-- > 0) return;
    uint64_t at = (uint64_t)t->mem_addr << 4;
    for (int b = 0; b < 16; b++) {
        int word = b / 4, shift = 8 * (b % 4);
        if (t->mem_we) {
            if ((t->mem_sel >> b & 1) && at + b < MEM_BYTES) rtl_mem[at + b] = t->mem_wdata[word] >> shift;
        } else {
            uint32_t v = at + b < MEM_BYTES ? rtl_mem[at + b] : 0xff;
            t->mem_rdata[word] = (t->mem_rdata[word] & ~(0xffu << shift)) | v << shift;
        }
    }
    (t->mem_we ? n_mem_writes : n_mem_reads)++;
    t->mem_ack = 1;
    mem_wait = -1;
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
    if (std::getenv("BM_DEBUG") && (t->bm_state != 0 || t->dma_pending_out))
        std::printf("  %llu: bm state %d count %u eot %d active %d pending %d dmarq %d phase %d status %02x\n",
                    (unsigned long long)now, t->bm_state, t->bm_count, t->bm_eot, t->bm_active,
                    t->dma_pending_out, t->dmarq_out, t->phase, t->status);
    if (std::getenv("SD_DEBUG") && t->sd_req)
        std::printf("  %llu: sd_req write %d lba %u count %u\n", (unsigned long long)now, t->sd_write, t->sd_lba, t->sd_count);
    card_step();
    mem_step();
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
static uint32_t bm_port(int offset, int width, bool we, uint32_t value = 0);
static bool ref_bm_running();
static bool dma_action_running = false;
static uint32_t port(uint16_t address, int width, bool we, uint32_t value = 0) {
    // 86Box's bus master keeps the descriptor it ended a command on, so a
    // later DMA command on a still running bus master moves that region
    // again. Drivers stop the bus master after each command; outside
    // dma_action the bench does too before writing a DMA command.
    if (we && address != 0x3f6 && address <= 0x1f7 && address + width > 0x1f7 && !dma_action_running &&
        ((value >> (8 * (0x1f7 - address))) & 0xfc) == 0xc8 && ref_bm_running())
        bm_port(0, 1, true, 0x00);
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

// One access of 1, 2 or 4 bytes inside a dword of the bus master's block at
// BMIBA + offset. 86Box gets each byte through its byte handler, which is
// how the PIIX3 decodes them; its word and dword handlers drop the upper
// bytes at offsets 0-3.
static uint32_t bm_port(int offset, int width, bool we, uint32_t value) {
    int at = offset & 3;
    uint32_t mask = width == 4 ? ~0u : (1u << (8 * width)) - 1;
    t->bm_cyc = 1;
    t->stb = 1;
    t->we = we;
    t->bm_addr = offset >> 2 & 3;
    t->sel = ((1u << width) - 1) << at;
    t->wdata = (uint32_t)((uint64_t)(value & mask) << (8 * at));
    tick();
    t->stb = 0;
    if (!t->bm_ack) FAIL("no bus master acknowledge");
    uint32_t got = (uint32_t)((uint64_t)t->bm_rdata >> (8 * at)) & mask;
    t->bm_cyc = 0;
    tick();
    n_access++;
    if (we) {
        TRACE("%8llu bm out +%x/%d %0*x", (unsigned long long)now, offset, width, 2 * width, value & mask);
        for (int b = 0; b < width; b++) ref_bm_outb(offset + b, value >> (8 * b));
        return 0;
    }
    n_reads++;
    uint32_t want = 0;
    for (int b = 0; b < width; b++) want |= (uint32_t)ref_bm_inb(offset + b) << (8 * b);
    TRACE("%8llu bm in  +%x/%d %0*x  (RTL %0*x)", (unsigned long long)now, offset, width, 2 * width, want, 2 * width,
          got);
    if (got != want) FAIL("bus master read +%x (%d bytes): %0*x, 86Box %0*x", offset, width, 2 * width, got,
                          2 * width, want);
    return want;
}

static void compare_memory() {
    if (rtl_mem == ref_mem) return;
    for (uint32_t a = 0; a < MEM_BYTES; a++)
        if (rtl_mem[a] != ref_mem[a]) {
            FAIL("memory differs at %05x: %02x, 86Box %02x", a, rtl_mem[a], ref_mem[a]);
            ref_mem = rtl_mem;
            return;
        }
}

static bool is_dma(int cmd) { return cmd >= 0xc8 && cmd <= 0xcb; }

// 86Box retries a DMA command's step until its bus master is started.
static bool ref_bm_running() { return ref_bm_active(); }

static bool ref_dma_waiting() {
    return is_dma(ref_command()) && ref_status() == 0x58 && !ref_bm_active();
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
    bm_port(2, 1, false);
    bm_port(chance(80) ? 0 : 8 + 2 * rnd(2), chance(50) ? 1 : 2, false);
    if (chance(10)) bm_port(4 + 8 * rnd(2), 4, false);
}

// Lets both sides finish their pending command steps.
static void settle() {
    card.frozen = false;
    long n = 0;
    // A READ DMA ends only once its data is in memory: what memory holds
    // when the drive reports the end must already be final.
    static std::vector<uint8_t> at_end;
    bool ended = false;
    while (t->busy || t->bm_busy || t->write_busy) {
        tick();
        if (!ended && !t->busy && !(t->status & 0x88) && t->bm_busy) {
            at_end = rtl_mem;
            ended = true;
        }
        if (++n > 20000000) {
            FAIL("the drive stays busy (phase %d, bus master %d)", t->phase, t->bm_busy);
            std::exit(1);
        }
    }
    if (ref_device_pending()) TRACE("%8llu settle", (unsigned long long)now);
    for (int fired = 0; ref_device_pending() && !ref_dma_waiting(); fired++) {
        if (fired > 1000) {
            FAIL("86Box keeps scheduling steps");
            std::exit(1);
        }
        ref_fire_device();
    }
    check_state();
    if (ended && at_end != rtl_mem && rtl_mem == ref_mem)
        FAIL("the drive ended its command before the bus master's last memory writes");
    compare_memory();
    if (!(ref_status() & 0x88)) {
        // 86Box writes nothing when the table ends before the data of a WRITE
        // DMA; the RTL has committed the sectors it received.
        if ((ref_command() & 0xfe) == 0xca && (ref_status() & 1) && ref_error() == 0x04) {
            uint8_t sector[512];
            for (uint32_t s : written) {
                image_read(rtl_image, s, sector);
                image_write(ref_image, s, sector);
            }
        }
        written.clear();
    }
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

// A transfer command's address and count, in LBA or CHS form; returns the
// sector count.
static unsigned transfer_command(int cmd, int count_value = -1) {
    uint8_t count = count_value >= 0 ? count_value : pick_count();
    unsigned n = count ? count : 256;
    uint8_t device = chance(3) ? 0x10 : 0x00;
    if (chance(8)) {
        port(0x1f2, 1, true, count);
        port(0x1f7, 1, true, cmd);
        next_lba += n;
        return n;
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
        if (cmd == 0x20 || cmd == 0x21 || cmd == 0xc4 || cmd == 0xc8 || cmd == 0xc9) {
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
    return n;
}

static void command_action() {
    static const uint8_t features_data[] = {0x00, 0x01, 0x02, 0x03, 0x08, 0x09, 0x0b, 0x0c, 0x0d, 0x10, 0x22, 0x23,
                                            0x46, 0x47,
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

// ---- Bus master DMA ------------------------------------------------------------
static long n_dma_cmd, n_dma_prd, n_dma_short, n_dma_long, n_dma_late;

static void poke(uint32_t at, const uint8_t *data, uint32_t size) {
    for (uint32_t i = 0; i < size && at + i < MEM_BYTES; i++) rtl_mem[at + i] = ref_mem[at + i] = data[i];
}

// A PRD table for a transfer of `bytes`: usually exact, sometimes longer
// (the engine stays active) or shorter (the drive aborts). The table lives
// below 64 KiB, the buffers above it; buffers for WRITE DMA hold random data.
static uint32_t build_prd(unsigned bytes, bool to_drive) {
    unsigned total = bytes;
    int variant = rnd(100);
    bool longer = variant < 12, shorter = variant >= 12 && variant < 20 && bytes > 2;
    if (longer) total += 2 * (1 + rnd(chance(50) ? 8 : 2000));
    else if (shorter) total -= 2 * (1 + rnd(std::min<unsigned>(bytes / 2 - 1, chance(50) ? 8 : 4000)));
    n_dma_long += longer;
    n_dma_short += shorter;
    uint32_t table = 4 * rnd(65536 / 4 - 1024), cursor = 65536 + 2 * rnd(4096);
    unsigned entries = 0;
    for (unsigned left = total; left > 0; entries++) {
        unsigned len = chance(30) ? left : chance(50) ? 2 * (1 + rnd(std::min(left / 2, 64u))) : 2 * (1 + rnd(left / 2));
        len = std::min({len, left, 65536u});
        if (entries == 60) len = std::min(left, 65536u);
        if (cursor + len > MEM_BYTES - 16) cursor = 65536 + 2 * rnd(256);
        uint32_t at = chance(2) ? MEM_BYTES - 2 * rnd(64) : cursor;
        cursor += len + (chance(50) ? 0 : 2 * rnd(40));
        left -= len;
        bool last = left == 0;
        uint32_t dw0 = at | (chance(10) ? 1 : 0);
        uint32_t dw1 = (len == 65536 ? 0 : len) | (chance(10) ? 1 : 0) | (chance(10) ? rnd(1 << 15) << 16 : 0) |
                       (last && (shorter || !chance(longer ? 10 : 3)) ? 0x80000000u : 0);
        if (last && !longer) dw1 |= 0x80000000u;
        uint8_t prd[8];
        std::memcpy(prd, &dw0, 4);
        std::memcpy(prd + 4, &dw1, 4);
        poke(table + 8 * entries, prd, 8);
        std::vector<uint8_t> data(len);
        for (auto &b : data) b = to_drive || chance(50) ? rng() : 0x5a;
        poke(at, data.data(), len);
    }
    n_dma_prd += entries;
    return table;
}

static void bm_start(uint32_t table, bool to_memory) {
    if (chance(70)) bm_port(4, 4, true, table | (chance(10) ? rnd(4) : 0));
    else
        for (int b = 0; b < 4; b++) bm_port(4 + b, 1, true, table >> (8 * b));
    if (chance(80)) bm_port(2, 1, true, 0x06 | (chance(50) ? 0x20 : 0) | (chance(30) ? 0x40 : 0));
    bm_port(0, 1, true, 0x01 | (to_memory ? 0x08 : 0) | (chance(5) ? rnd(256) & 0xf6 : 0));
}

static void bm_register_action();
static void dma_action() {
    dma_action_running = true;
    bm_port(0, 1, true, chance(90) ? 0x00 : 0x08);
    bool to_memory = chance(55);
    int cmd = to_memory ? (chance(80) ? 0xc8 : 0xc9) : (chance(80) ? 0xca : 0xcb);
    uint8_t count = chance(25) ? 1 : chance(60) ? 2 + rnd(15) : chance(80) ? rnd(128) : rnd(256);
    unsigned n = count ? count : 256;
    uint32_t table = build_prd(512 * n, !to_memory);
    bool late = chance(35);
    n_dma_late += late;
    n_dma_cmd++;
    n_cmd[cmd]++;
    if (!late) bm_start(table, to_memory);
    // Register traffic beside the running primary channel.
    if (chance(15)) bm_register_action();
    if (chance(10)) {
        // Restart the secondary channel, which has no drive.
        bm_port(8, 1, true, 0x00);
        bm_port(8, 1, true, 0x01 | (rnd(256) & 0xf6));
    }
    last_cmd = ref_status() & 0x88 ? -1 : cmd;
    transfer_command(cmd, count);
    if (late) {
        settle();
        bm_start(table, to_memory);
    }
    settle();
    if (chance(50)) bm_port(2, 1, true, 0x06);
    if (chance(70)) bm_port(0, 1, true, 0x00);
    dma_action_running = false;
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
    if (is_dma(ref_command())) return;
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

static bool check_images_each_step = false;
static void check_images_now() {
    {
        int64_t d = image_difference(rtl_image, ref_image);
        if (d >= 0) {
            uint8_t a[512], b[512];
            for (int64_t x = d - 4; x < d + 20 && x < sectors; x++) {
                image_read(rtl_image, x, a); image_read(ref_image, x, b);
                std::printf("sector %lld %s\n", (long long)x, std::memcmp(a, b, 512) ? "differs" : "same");
            }
            std::printf("error %02x\n", ref_error());
            FAIL("images differ at sector %lld after command %02x", (long long)d, ref_command()); std::exit(1); }
    }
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

    // A 40-sector write: the buffer's 32 sectors reach the card, the last
    // eight fail there.
    card.fail_skip = 1;
    card.fail_count = 1;
    rtl_command(2100, 40, 0x30);
    for (int s = 0; s < 40; s++) write_sector(0x10 + s);
    expect_status("failed long write", 0x51, 0x40);
    for (uint32_t s = 2100; s < 2140; s++) {
        image_read(rtl_image, s, sector);
        bool written = sector[0] == 0x10 + (s - 2100) && sector[511] == sector[0];
        if (written != (s < 2132)) FAIL("long write: sector %u %s", s, written ? "written" : "not written");
    }
    if (card.fail_count != 0) FAIL("the long write's card error was not used");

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

    // A 40-sector WRITE DMA whose second commit fails on the card: the
    // first 32 sectors are written, the command ends with UNC.
    for (uint32_t i = 0; i < 40 * 512; i++) rtl_mem[0x20000 + i] = 0x40 + i / 512;
    for (int b = 0; b < 8; b++) rtl_mem[0x1000 + b] = (b < 4 ? 0x20000u : 0x80005000u) >> (8 * (b & 3));
    bm_port(0, 1, true, 0x00);
    bm_port(4, 4, true, 0x1000);
    bm_port(0, 1, true, 0x01);
    card.fail_skip = 1;
    card.fail_count = 1;
    rtl_command(7000, 40, 0xca);
    for (long n = 0; t->busy || t->bm_busy || (rtl_port(0x3f6, 1, false) & 0x88); n++) {
        tick();
        if (n > 20000000) {
            FAIL("the DMA write does not end");
            break;
        }
    }
    expect_status("failed DMA write", 0x51, 0x40);
    bm_port(0, 1, true, 0x00);
    for (uint32_t s = 7000; s < 7040; s++) {
        image_read(rtl_image, s, sector);
        bool written = sector[0] == 0x40 + (s - 7000) && sector[511] == sector[0];
        if (written != (s < 7032)) FAIL("DMA write: sector %u %s", s, written ? "written" : "not written");
    }
    if (card.fail_count != 0) FAIL("the DMA write's card error was not used");
}

// Bus master register traffic that 86Box and the RTL treat alike: the
// primary channel's mode, status and unused bytes, any access to the
// secondary channel, and reads anywhere.
static void bm_register_action() {
    int roll = rnd(100);
    if (roll < 30) bm_port(2, 1, true, rnd(256));
    else if (roll < 40) bm_port(chance(50) ? 1 : 3, 1, true, rnd(256));
    else if (roll < 75) {
        int offset = 8 + rnd(8);
        int width = offset & 1 ? 1 : (offset & 2 ? 1 << rnd(2) : 1 << rnd(3));
        // 86Box wraps the table pointer at the size of memory.
        uint32_t value = rng();
        if (offset >= 12) {
            uint32_t pointer = rng() & (MEM_BYTES - 1);
            value = pointer >> 8 * (offset - 12);
        }
        bm_port(offset, width, true, value);
    } else {
        int offset = rnd(16);
        int width = offset & 1 ? 1 : (offset & 2 ? 1 << rnd(2) : 1 << rnd(3));
        bm_port(offset, width, false);
    }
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
            else if (roll < 77 && (ref_selected() || !present())) port(0x1f0, 1 << rnd(3), chance(50), rng());
            else if (roll < 80) bm_register_action();
            else if (roll < 90 && !srst_on) dma_action();
            else if (srst_on) write_devctl(false, nien_on);
            else command_action();
        }
        if (t->busy && t->phase == P_DELAY && t->delay > 20 && ref_device_pending() && chance(30))
            port(0x3f6, 1, false);
        if (t->busy && chance(25)) busy_actions();
        // Not while a PIO write holds sectors that 86Box has written.
        if (check_images_each_step && !t->busy && !t->bm_busy && !t->write_busy && !t->write_buffered)
            check_images_now();
        if (step % 256 == 255) {
            settle();
            if (!t->write_buffered) compare_images();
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
    check_images_each_step = std::getenv("IDE_IMAGE_CHECK") != nullptr;
    if (std::getenv("IDE_DEBUG_FROM")) debug_from = std::strtoull(std::getenv("IDE_DEBUG_FROM"), nullptr, 0);
    t = new Vide_tb;
    rtl_image = image_new(sectors);
    ref_image = image_new(sectors);
    ref_init(ref_image);
    ref_memory(ref_mem.data(), MEM_KIB);
    for (uint32_t a = 0; a < MEM_BYTES; a++) rtl_mem[a] = ref_mem[a] = rng();
    t->master_enable = 1;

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
    // A soft reset commits what a PIO write left in the buffer.
    if (t->write_buffered) {
        write_devctl(true, nien_on);
        write_devctl(false, nien_on);
        finish_reset();
        settle();
    }
    for (int quiet = 0; quiet < 200; quiet = card.state == Card::IDLE && !t->sd_req ? quiet + 1 : 0) tick();
    compare_images();

    std::printf("%s %s seed %llu: %ld steps, %ld accesses (%ld reads, %ld while busy, %ld during resets), "
                "%ld data words, %ld state checks, %ld invalidations, card %ld reads (%ld sectors) %ld writes (%ld sectors), "
                "%llu clocks, %d errors\n",
                errors ? "FAILED" : "PASSED", name, (unsigned long long)seed, steps, n_access, n_reads, n_busy_access,
                n_reset_access, n_data_words, n_states, n_invalidate, n_card_reads, n_card_read_sectors,
                n_card_writes, n_card_write_sectors, (unsigned long long)now, errors);
    std::printf("  DMA: %ld commands (%ld started late, %ld short tables, %ld long), %ld descriptors, "
                "%ld line reads, %ld line writes\n",
                n_dma_cmd, n_dma_late, n_dma_short, n_dma_long, n_dma_prd, n_mem_reads, n_mem_writes);
    if (std::getenv("IDE_COVERAGE")) {
        for (int c = 0; c < 256; c++)
            if (n_cmd[c]) std::printf("  command %02x: %ld sent, %ld done, %ld failed\n", c, n_cmd[c], n_ok[c], n_failed[c]);
    }
    delete t;
    image_free(rtl_image);
    image_free(ref_image);
    return errors != 0;
}
