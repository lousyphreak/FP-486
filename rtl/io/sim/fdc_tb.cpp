// Drives the floppy controller RTL (rtl/io/fdc.sv) and QEMU's floppy
// controller (hw/block/fdc.c at v9.2.0, fetched by the Makefile and wrapped
// by fdc_qemu.c) with the same random port accesses, DMA transfers and media
// changes on the same disk image, and compares every value read, the
// interrupt line, DREQ, the controller and drive state, the DMA memory and
// the images, and the FIFO's 512 bytes whenever no DMA transfer is waiting.
//
// The RTL's card port talks to a card model with random latency and gaps,
// and its DMA port to a model of the ISA DMA controller that serves DREQ one
// byte per DACK and marks the last byte of its count with terminal count.
// QEMU moves a whole DMA transfer when the test bench calls it with the same
// count, after the RTL has finished; before every access both sides are
// settled. QEMU's READ ID timer fires when the RTL's has.
//
// Where the RTL deliberately differs from QEMU, the test bench avoids the
// case instead of comparing it:
//  - A DMA transfer, once requested, is always served before the controller
//    is reset or the drive selection (DOR, TDR) or the medium changes. The RTL
//    reads a sector before it requests DMA; QEMU reads it when the DMA
//    controller calls it, and keeps DREQ through a reset (fdc_qemu.c drops it
//    there, as the RTL does).
//  - A DMA write to a read-only medium is given one byte or at least 512.
//    QEMU reads the sector into its FIFO first when the DMA count ends inside
//    it, which the RTL knows only from terminal count on the first byte.
//  - A DMA transfer of no bytes (EOT one below the first sector, or N = 0 with
//    DTL = 0) ends in the RTL without DMA; QEMU ends it on its first DMA call,
//    which the test bench makes right away.
//  - The card never fails, since QEMU's image never does.
//
// Usage: Vfdc_tb SCENARIO [SEED] [STEPS]
#include "fdc_ref.h"

#include "Vfdc.h"
#include "Vfdc___024root.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>

static Vfdc *t;
static uint64_t now = 0;
static int errors = 0;

static char trace[64][112];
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
        if (errors > 100) std::exit(1);                                                            \
    } while (0)

static std::mt19937_64 rng;
static uint64_t rnd(uint64_t n) { return n ? rng() % n : 0; }
static bool chance(int percent) { return (int)rnd(100) < percent; }

enum { PH_COMMAND = 1, PH_EXECUTION = 2, PH_RESULT = 3 };
enum { DIR_WRITE = 0, DIR_READ = 1, DIR_SCANE = 2, DIR_SCANL = 3, DIR_SCANH = 4, DIR_VERIFY = 5 };
enum { RQM = 0x80, DIO = 0x40, NONDMA = 0x20 };

static std::vector<uint8_t> rtl_image, ref_image;
static uint32_t sectors = 0;
static bool read_only = false, inserted = false;
static constexpr int MEMORY = 65536;
static uint8_t rtl_memory[MEMORY], ref_memory[MEMORY];

// Coverage.
static long n_access, n_commands[256], n_dma, n_dma_bytes, n_pio_bytes, n_results, n_resets, n_timer, n_mounts;
static long n_card_reads, n_card_writes, n_short_dma, n_stuck, n_wide;

// ---- Card model ----------------------------------------------------------
struct Card {
    enum { IDLE, LATENCY, STREAM, FINISH } state = IDLE;
    long wait = 0;
    bool write = false, pending = false;
    uint32_t lba = 0;
    unsigned index = 0, pending_index = 0;
    uint8_t data[512];
} card;

static long card_latency() {
    if (chance(3)) return 1000 + rnd(3000);
    if (chance(30)) return 1 + rnd(10);
    return 20 + rnd(300);
}

static void card_step() {
    t->sd_accept = 0;
    t->sd_done = 0;
    t->sd_buf_we = 0;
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
        if (card.lba >= sectors) FAIL("card %s at %u, past the image's %u", card.write ? "write" : "read", card.lba, sectors);
        if (card.write && read_only) FAIL("card write at %u to a read-only medium", card.lba);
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
            if (card.index == 128) {
                if (card.lba < sectors) std::memcpy(&rtl_image[card.lba * 512u], card.data, 512);
                card.state = Card::FINISH;
            } else if (chance(80)) {
                t->sd_buf_addr = card.index;
                card.pending_index = card.index++;
                card.pending = true;
            }
        } else if (card.index == 128) {
            card.state = Card::FINISH;
        } else if (chance(85)) {
            uint32_t word = 0;
            if (card.lba < sectors) std::memcpy(&word, &rtl_image[card.lba * 512u + card.index * 4], 4);
            t->sd_buf_addr = card.index;
            t->sd_buf_wdata = word;
            t->sd_buf_we = 1;
            card.index++;
        }
        break;
    case Card::FINISH:
        t->sd_done = 1;
        t->sd_error = 0;
        if (card.write) n_card_writes++;
        else n_card_reads++;
        card.state = Card::IDLE;
        card.wait = rnd(3);
        break;
    }
}

static uint64_t step_start = 0;
static void tick() {
    if (now - step_start > 30000000) {
        FAIL("a step takes over 30 million clocks");
        std::exit(1);
    }
    t->clk = 1;
    t->eval();
    now++;
    static const uint64_t debug_from = getenv("FDC_DEBUG") ? std::strtoull(getenv("FDC_DEBUG"), nullptr, 0) : ~0ull;
    if (now >= debug_from && now < debug_from + 200)
        std::printf("  clock %llu: state %d dreq %d dack %d chunk %u pos %u len %u ro %d\n", (unsigned long long)now,
                    t->rootp->fdc__DOT__state, t->dreq, t->dack, t->rootp->fdc__DOT__chunk_len, t->dbg_pos, t->dbg_len,
                    t->rootp->fdc__DOT__d_ro[0]);
    card_step();
    t->clk = 0;
    t->eval();
}

// Until the RTL has nothing left to do but wait for the host or DMA.
static void settle() {
    int quiet = 0;
    for (long i = 0; quiet < 3; i++) {
        if (i > 400000) {
            FAIL("the RTL does not settle");
            std::exit(1);
        }
        tick();
        quiet = !t->busy && card.state == Card::IDLE && !t->sd_req ? quiet + 1 : 0;
    }
}

// ---- Port accesses ---------------------------------------------------------
static uint32_t bus(int addr, unsigned sel, bool we, uint32_t wdata) {
    t->cyc = 1;
    t->stb = 1;
    t->we = we;
    t->addr = addr;
    t->sel = sel;
    t->wdata = wdata;
    tick();
    t->stb = 0;
    long wait = 0;
    while (!t->ack) {
        if (++wait > 30000000) {
            FAIL("no acknowledge");
            std::exit(1);
        }
        tick();
    }
    uint32_t value = t->rdata;
    t->cyc = 0;
    tick();
    return value;
}

static void check_state();

// One access of 1, 2 or 4 bytes to both sides; returns QEMU's value. Like the
// CPU, the RTL side splits an access that crosses a dword. QEMU takes the
// bytes one at a time, lowest port first.
static uint32_t port(uint16_t address, int width, bool we, uint32_t value = 0) {
    n_access++;
    if (width > 1) n_wide++;
    uint32_t got = 0;
    for (int done = 0; done < width;) {
        int at = (address + done) & 3;
        int part = std::min(width - done, 4 - at);
        unsigned sel = ((1u << part) - 1) << at;
        uint32_t piece = bus(((address + done) >> 2) & 1, sel, we, (uint32_t)((uint64_t)value >> (8 * done)) << (8 * at));
        got |= (uint32_t)((uint64_t)((piece >> (8 * at)) & (part == 4 ? ~0u : (1u << (8 * part)) - 1)) << (8 * done));
        done += part;
    }
    uint32_t want = 0;
    for (int i = 0; i < width; i++) {
        int reg = (address + i) & 7;
        if (we) fref_write(reg, value >> (8 * i));
        else want |= (uint32_t)fref_read(reg) << (8 * i);
    }
    uint32_t mask = width == 4 ? ~0u : (1u << (8 * width)) - 1;
    if (we)
        TRACE("%9llu out %x/%d %0*x -> msr %02x phase %d", (unsigned long long)now, address, width, 2 * width,
              value & mask, fref_msr(), fref_phase());
    else {
        TRACE("%9llu in  %x/%d %0*x (RTL %0*x)", (unsigned long long)now, address, width, 2 * width, want, 2 * width,
              got & mask);
        if ((got & mask) != want)
            FAIL("read %x (%d bytes): %0*x, QEMU %0*x", address, width, 2 * width, got & mask, 2 * width, want);
    }
    // A DMA transfer of no bytes ends in the RTL at once (see above).
    if (we && fref_dreq() && fref_phase() == PH_EXECUTION && fref_data_len() == 0) fref_dma_run(ref_memory, 1);
    settle();
    check_state();
    return want;
}
static uint8_t inb(uint16_t a) { return port(a, 1, false); }
static void outb(uint16_t a, uint8_t v) { port(a, 1, true, v); }

static bool dma_pending();

static void check_state() {
    if (!dma_pending())
        for (int i = 0; i < 512; i++) {
            uint8_t rtl = t->rootp->fdc__DOT__fifo[i / 4] >> (8 * (i % 4));
            if (rtl != fref_fifo(i)) {
                FAIL("FIFO byte %d: %02x, QEMU %02x (RTL msr %02x phase %d pos %u len %u dreq %d)", i, rtl, fref_fifo(i), t->dbg_msr, t->dbg_phase, t->dbg_pos, t->dbg_len, t->dreq);
                break;
            }
        }
    if (t->dbg_msr != fref_msr()) FAIL("MSR %02x, QEMU %02x", t->dbg_msr, fref_msr());
    if (t->irq != fref_irq()) FAIL("IRQ %d, QEMU %d", t->irq, fref_irq());
    if (t->dreq != fref_dreq()) FAIL("DREQ %d, QEMU %d", t->dreq, fref_dreq());
    if (t->dbg_dor != fref_dor()) FAIL("DOR %02x, QEMU %02x", t->dbg_dor, fref_dor());
    if (t->dbg_phase != fref_phase()) FAIL("phase %d, QEMU %d", t->dbg_phase, fref_phase());
    if (t->dbg_dir != fref_data_dir()) FAIL("data direction %d, QEMU %d", t->dbg_dir, fref_data_dir());
    if (t->dbg_pos != fref_data_pos()) FAIL("data position %u, QEMU %u", t->dbg_pos, fref_data_pos());
    if (t->dbg_len != fref_data_len()) FAIL("data length %u, QEMU %u", t->dbg_len, fref_data_len());
    if (t->dbg_timer != fref_timer_pending()) FAIL("READ ID timer %d, QEMU %d", t->dbg_timer, fref_timer_pending());
    for (int d = 0; d < 2; d++) {
        uint8_t head, track, sect;
        fref_position(d, &head, &track, &sect);
        uint64_t rtl = t->dbg_drives >> (24 * d);
        uint8_t rh = rtl >> 16, rt = rtl >> 8, rs = rtl;
        if (rh != head || rt != track || rs != sect)
            FAIL("drive %d at head %u track %u sector %u, QEMU %u %u %u", d, rh, rt, rs, head, track, sect);
    }
}

static void check_images() {
    if (rtl_image != ref_image) {
        for (uint32_t s = 0; s < sectors; s++)
            if (std::memcmp(&rtl_image[s * 512u], &ref_image[s * 512u], 512)) {
                FAIL("image sector %u differs", s);
                break;
            }
        rtl_image = ref_image;
    }
}

// ---- Media -----------------------------------------------------------------
static void mount(uint32_t n, bool ro) {
    n_mounts++;
    if (n) {
        sectors = n;
        read_only = ro;
        rtl_image.assign(n * 512u, 0);
        for (auto &b : rtl_image) b = rnd(256);
        ref_image = rtl_image;
    }
    t->image_sectors = n;
    t->read_only = ro;
    t->mount = 1;
    tick();
    t->mount = 0;
    settle();
    if (n) fref_insert(ref_image.data(), n, ro);
    else fref_eject();
    inserted = n != 0;
    TRACE("%9llu mount %u sectors%s", (unsigned long long)now, n, ro ? " read-only" : "");
    if (getenv("FDC_DEBUG")) std::printf("mount %u ro %d at %llu: RTL ro %d\n", n, ro, (unsigned long long)now, t->rootp->fdc__DOT__d_ro[0]);
    check_state();
}

// ---- DMA -------------------------------------------------------------------
static bool dma_pending() { return fref_dreq() && !(fref_msr() & RQM); }

static void run_dma(int count) {
    n_dma++;
    int dir = fref_data_dir();
    bool to_memory = dir == DIR_READ;
    if (!to_memory) {
        // Scans compare with the sector under the head more often than not.
        uint8_t head, track, sect;
        fref_position(0, &head, &track, &sect);
        bool copy = (dir == DIR_SCANE || dir == DIR_SCANL || dir == DIR_SCANH) && chance(70) && inserted;
        for (int i = 0; i < count; i++) rtl_memory[i] = rnd(256);
        if (copy) {
            // The image at the start of the transfer, in sector order on the
            // track: close enough to make hits and near misses.
            long base = ((long)track * 2 + head) * 18 + sect - 1;
            for (int i = 0; i < count; i++) {
                long at = base * 512 + i;
                if (at >= 0 && at < (long)sectors * 512) rtl_memory[i] = ref_image[at];
            }
            if (chance(50)) rtl_memory[rnd(std::min(count, 512))] += chance(50) ? 1 : -1;
        }
    } else {
        for (int i = 0; i < count; i++) rtl_memory[i] = rnd(256);
    }
    std::memcpy(ref_memory, rtl_memory, count);
    int moved = 0;
    while (moved < count) {
        if (!t->dreq) break;
        for (int d = rnd(4); d > 0; d--) tick();
        t->dack = 1;
        t->terminal = moved == count - 1;
        t->dma_rdata = rtl_memory[moved];
        uint8_t out = t->dma_wdata;
        tick();
        if (to_memory) rtl_memory[moved] = out;
        t->dack = 0;
        t->terminal = 0;
        moved++;
        for (int d = 0; d < 4; d++) tick();
        settle();
    }
    n_dma_bytes += moved;
    if (count < fref_data_len()) n_short_dma++;
    int ref_moved = fref_dma_run(ref_memory, count);
    TRACE("%9llu DMA of %d bytes (%s): RTL took %d, QEMU %d", (unsigned long long)now, count,
          to_memory ? "to memory" : "from memory", moved, ref_moved);
    settle();
    if (std::memcmp(rtl_memory, ref_memory, count)) {
        for (int i = 0; i < count; i++)
            if (rtl_memory[i] != ref_memory[i]) {
                FAIL("DMA memory byte %d: %02x, QEMU %02x", i, rtl_memory[i], ref_memory[i]);
                break;
            }
    }
    check_state();
    check_images();
}

// ---- Commands --------------------------------------------------------------
// Sectors per track as the medium starts out.
static unsigned medium_sectors() {
    if (!inserted) return 255;
    switch (sectors) {
    case 2880: return 18;
    case 1440: case 720: return 9;
    default: return 36;
    }
}

static uint8_t pick_track() {
    if (chance(80)) return rnd(80);
    if (chance(70)) return 78 + rnd(8);
    return rnd(256);
}

static std::vector<uint8_t> transfer_command(uint8_t op) {
    uint8_t head = chance(90) ? rnd(2) : rnd(256);
    uint8_t drive = chance(92) ? 0 : 1;
    uint8_t n = chance(85) ? 2 : chance(50) ? rnd(4) : rnd(256);
    uint8_t sect = chance(85) ? 1 + rnd(18) : rnd(40);
    uint8_t eot = chance(60) ? 18 : chance(60) ? std::min(18, sect + (int)rnd(4)) : rnd(40);
    if (chance(5)) eot = sect - 1;
    uint8_t dtl = chance(80) ? 0xff : rnd(256);
    uint8_t track = pick_track();
    if (chance(6)) {
        // Another name for the sector under the head: sector 0 of the next
        // side or track is the last sector before it.
        uint8_t h, c, s;
        fref_position(0, &h, &c, &s);
        unsigned last = medium_sectors();
        bool dbl = inserted && sectors != 720;
        track = c;
        head = h;
        if (s == last) {
            sect = 0;
            if (dbl && h == 0) head = 1;
            else {
                head = 0;
                track = c + 1;
            }
        } else if (s == 0) {
            sect = last;
            if (dbl && h == 1) head = 0;
            else {
                head = dbl;
                track = c - 1;
            }
        }
        drive = 0;
    }
    return {op, (uint8_t)(((chance(90) ? head & 1 : rnd(2)) << 2) | drive), track, head, sect, n, eot,
            (uint8_t)rnd(256), dtl};
}

static std::vector<uint8_t> random_command() {
    uint8_t flags = rnd(8) << 5;
    int pick = rnd(1000);
    if (pick < 200) return transfer_command(0x06 | flags);                         // READ
    if (pick < 330) return transfer_command(0x05 | (flags & 0xc0) | (chance(5) ? 0x20 : 0));  // WRITE
    if (pick < 350) return transfer_command(0x02 | (flags & 0x40));                // READ TRACK
    if (pick < 380) return transfer_command(0x16 | flags);                         // VERIFY
    if (pick < 420) {                                                              // SCAN
        static const uint8_t scans[] = {0x11, 0x19, 0x1d};
        return transfer_command(scans[rnd(3)] | flags);
    }
    if (pick < 430) return transfer_command(chance(50) ? 0x0c | flags : 0x09 | (flags & 0xc0));  // deleted data
    if (pick < 500) return {(uint8_t)(0x0a | (flags & 0x40)), (uint8_t)(rnd(8))};  // READ ID
    if (pick < 560) return {0x0f, (uint8_t)(chance(90) ? rnd(8) & 5 : rnd(256)), pick_track()};  // SEEK
    if (pick < 610) return {0x07, (uint8_t)(chance(90) ? 0 : rnd(256))};           // RECALIBRATE
    if (pick < 680) return {0x08};                                                 // SENSE INTERRUPT
    if (pick < 710) return {0x03, (uint8_t)rnd(256), (uint8_t)(chance(80) ? rnd(256) & 0xfe : rnd(256))};  // SPECIFY
    if (pick < 740) return {0x04, (uint8_t)rnd(8)};                                // SENSE DRIVE
    if (pick < 760) {                                                              // FORMAT TRACK
        uint8_t sc = chance(80) ? 18 : chance(50) ? 9 + rnd(30) : rnd(256);
        return {(uint8_t)(0x0d | (flags & 0x40)), (uint8_t)rnd(8), 2, sc, (uint8_t)rnd(256), 0xf6};
    }
    if (pick < 780) return {0x13, 0, (uint8_t)rnd(256), (uint8_t)rnd(256)};        // CONFIGURE
    if (pick < 800) return {0x10};                                                 // VERSION
    if (pick < 820) return {0x0e};                                                 // DUMPREG
    if (pick < 835) return {(uint8_t)(chance(50) ? 0x14 : 0x94)};                  // LOCK
    if (pick < 845) return {0x18};                                                 // PART ID
    if (pick < 855) return {0x12, (uint8_t)rnd(256)};                              // PERPENDICULAR
    if (pick < 865) return {0x17, (uint8_t)rnd(256), (uint8_t)rnd(256)};           // POWERDOWN
    if (pick < 875) return {0x33, (uint8_t)rnd(256)};                              // OPTION
    if (pick < 885) return {0x2e};                                                 // SAVE
    if (pick < 890) {                                                              // RESTORE
        std::vector<uint8_t> c = {0x4e};
        for (int i = 0; i < 17; i++) c.push_back(rnd(256));
        if (chance(80)) c[9] = 18;
        if (chance(80)) c[3] = rnd(80);
        return c;
    }
    if (pick < 900) {                                                              // DRIVE SPECIFICATION
        std::vector<uint8_t> c = {0x8e};
        for (int i = 0; i < 5; i++) c.push_back(rnd(256));
        if (chance(80)) c[5] |= 0x80;
        return c;
    }
    if (pick < 930) return {(uint8_t)(chance(50) ? 0x8f : 0xcf), (uint8_t)rnd(8), (uint8_t)rnd(chance(80) ? 10 : 256)};
    if (pick < 935) return {0xcd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};                    // FORMAT AND WRITE
    return {(uint8_t)rnd(256)};
}

static void send_command() {
    std::vector<uint8_t> c = random_command();
    n_commands[c[0]]++;
    // Mostly one byte at a time, sometimes paired with the DSR write a
    // 16-bit OUT to 3F4h makes, or broken off.
    size_t stop = chance(3) ? rnd(c.size()) + 1 : c.size();
    for (size_t i = 0; i < stop; i++) {
        if (!(fref_msr() & RQM) || (fref_msr() & DIO)) break;
        if (chance(3)) port(0x3f4, 2, true, (uint32_t)c[i] << 8 | (chance(70) ? 0 : rnd(4)));
        else outb(0x3f5, c[i]);
    }
}

// ---- Register traffic -------------------------------------------------------
static void controller_reset() {
    n_resets++;
    if (chance(70)) {
        uint8_t dor = fref_dor();
        outb(0x3f2, dor & ~0x04);
        if (chance(20)) inb(0x3f4);   // An MSR read leaves reset as well.
        outb(0x3f2, (dor | 0x04 | 0x08) & (chance(90) ? 0x3d : 0xff));
    } else {
        outb(0x3f4, chance(80) ? 0x80 : 0x40 | rnd(4));
    }
}

static void register_traffic() {
    int pick = rnd(100);
    if (pick < 30) {
        static const uint16_t regs[] = {0x3f0, 0x3f1, 0x3f2, 0x3f3, 0x3f4, 0x3f5, 0x3f6, 0x3f7};
        uint16_t a = regs[rnd(8)];
        int width = chance(85) ? 1 : chance(50) ? 2 : 4;
        if (a == 0x3f5 && width == 1 && !(fref_msr() & DIO)) a = 0x3f4;   // a data read is handled elsewhere
        port(a, width, false);
    } else if (pick < 50) {
        uint8_t v = (chance(90) ? 0x08 : 0) | (chance(95) ? 0x04 : 0) | (rnd(4) << 4) | (chance(90) ? 0 : 1) |
                    (chance(10) ? rnd(4) << 6 : 0);
        outb(0x3f2, v);
    } else if (pick < 60) {
        outb(0x3f4, chance(85) ? (chance(80) ? 0 : rnd(4)) : rnd(256));
    } else if (pick < 70) {
        outb(0x3f7, chance(80) ? 0 : rnd(256));
    } else if (pick < 75) {
        outb(0x3f3, chance(80) ? rnd(256) & ~4 : rnd(256));
    } else if (pick < 80) {
        // Wide writes across the controller's ports.
        port(0x3f0 + rnd(8), chance(50) ? 2 : 4, true, (uint32_t)rng() & 0xf3f3fbfb);
    } else {
        inb(0x3f4);
    }
}

// ---- One step of the random program ---------------------------------------
static void wait_timer() {
    n_timer++;
    for (long i = 0; t->dbg_timer; i++) {
        if (i > 100000) {
            FAIL("READ ID timer never fires");
            std::exit(1);
        }
        tick();
    }
    settle();
    fref_fire_timer();
    TRACE("%9llu READ ID timer", (unsigned long long)now);
    check_state();
}

static int timer_accesses = 0;

static void step() {
    uint8_t msr = fref_msr();
    int phase = fref_phase();
    if (dma_pending()) {
        if (chance(15)) {
            inb(chance(70) ? 0x3f4 : 0x3f7);
            return;
        }
        int len = fref_data_len(), count;
        int pick = rnd(100);
        if (pick < 45) count = len;
        else if (pick < 65) count = 512 * (1 + rnd(4));
        else if (pick < 85) count = 1 + rnd(1100);
        else count = len + rnd(1000);
        if (read_only && fref_data_dir() == DIR_WRITE && count > 1) count = std::max(count, 512);
        count = std::clamp(count, 1, MEMORY);
        run_dma(count);
        return;
    }
    if (fref_timer_pending()) {
        if (timer_accesses < 6 && chance(40)) {
            timer_accesses++;
            if (chance(80)) inb(chance(60) ? 0x3f4 : 0x3f7);
            else if (chance(50)) outb(0x3f7, rnd(4));
            else controller_reset();
        } else {
            timer_accesses = 0;
            wait_timer();
        }
        return;
    }
    if (chance(1)) {
        controller_reset();
        return;
    }
    if (chance(1) && chance(30)) {
        int pick = rnd(10);
        mount(pick < 6 ? sectors ? sectors : 2880 : pick < 8 ? 0 : 2880, pick == 9 ? !read_only : read_only);
        return;
    }
    if (phase == PH_RESULT) {
        n_results++;
        if (chance(85)) {
            for (int k = 1 + rnd(16); k > 0 && (fref_msr() & (RQM | DIO)) == (RQM | DIO); k--)
                if (chance(10)) port(0x3f4, 2, false);
                else inb(0x3f5);
        } else
            register_traffic();
        return;
    }
    if (phase == PH_EXECUTION && (msr & NONDMA) && (msr & RQM)) {
        long left = std::max(1L, (long)fref_data_len() - (long)fref_data_pos());
        long k = chance(30) ? std::min(left, 20000L) : 1 + rnd(std::min(left + 2, 1100L));
        bool reading = msr & DIO;
        for (; k > 0 && (fref_msr() & (RQM | NONDMA)) == (RQM | NONDMA); k--) {
            n_pio_bytes++;
            if (reading) inb(0x3f5);
            else outb(0x3f5, rnd(256));
        }
        check_images();
        return;
    }
    if (phase == PH_EXECUTION) {
        // Waiting for nothing: DRIVE SPECIFICATION without its last byte, or a
        // non-DMA write that QEMU ended without a result.
        n_stuck++;
        if (chance(30)) inb(0x3f4);
        else controller_reset();
        return;
    }
    if (fref_data_pos() > 0) {
        // In the middle of a command.
        if (chance(80)) outb(0x3f5, rnd(256));
        else register_traffic();
        return;
    }
    if (chance(55)) send_command();
    else register_traffic();
}

int main(int argc, char **argv) {
    if (argc < 2) {
        std::fprintf(stderr, "usage: %s SCENARIO [SEED] [STEPS]\n", argv[0]);
        return 2;
    }
    std::string scenario = argv[1];
    uint64_t seed = argc > 2 ? std::strtoull(argv[2], nullptr, 0) : 1;
    long steps = argc > 3 ? std::strtol(argv[3], nullptr, 0) : 4000;
    rng.seed(seed * 1000003 + std::hash<std::string>{}(scenario));

    uint32_t size = 2880;
    bool ro = false, start_empty = false;
    if (scenario == "144") size = 2880;
    else if (scenario == "ro") ro = true;
    else if (scenario == "720") size = 1440;
    else if (scenario == "ss") size = 720;
    else if (scenario == "288") size = 5760;
    else if (scenario == "odd") size = 3000;
    else if (scenario == "tiny") size = 100;
    else if (scenario == "empty") start_empty = true;
    else {
        std::fprintf(stderr, "unknown scenario %s\n", scenario.c_str());
        return 2;
    }

    t = new Vfdc;
    t->reset = 1;
    for (int i = 0; i < 4; i++) tick();
    t->reset = 0;
    fref_init();
    settle();
    check_state();
    if (!start_empty) mount(size, ro);

    // Start as a BIOS would most of the time: reset, SPECIFY, rate.
    if (chance(80)) {
        outb(0x3f2, 0x08);
        outb(0x3f2, 0x1c);
        for (int i = 0; i < 4; i++) {
            outb(0x3f5, 0x08);
            inb(0x3f5);
            inb(0x3f5);
        }
        outb(0x3f5, 0x03);
        outb(0x3f5, 0xaf);
        outb(0x3f5, 0x02);
        outb(0x3f7, size == 1440 || size == 720 ? 2 : size == 5760 ? 3 : 0);
    }

    for (long i = 0; i < steps && errors == 0; i++) {
        step_start = now;
        step();
        if (start_empty && i == steps / 4 && !inserted) mount(size, ro);
    }
    check_images();

    long commands = 0;
    for (long c : n_commands) commands += c;
    std::printf("%s seed %llu: %s after %ld steps, %llu clocks: %ld accesses (%ld wide), %ld commands, %ld results, "
                "%ld DMA transfers (%ld short, %ld bytes), %ld PIO bytes, %ld card reads, %ld card writes, "
                "%ld resets, %ld READ IDs, %ld stuck, %ld mounts\n",
                scenario.c_str(), (unsigned long long)seed, errors ? "FAILED" : "ok", steps,
                (unsigned long long)now, n_access, n_wide, commands, n_results, n_dma, n_short_dma, n_dma_bytes,
                n_pio_bytes, n_card_reads, n_card_writes, n_resets, n_timer, n_stuck, n_mounts);
    delete t;
    return errors ? 1 : 0;
}
