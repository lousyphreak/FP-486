// sd_disk sharing the card between the BIOS engine (port 500h), the IDE
// drive and the floppy controller. The card is a sparse image here
// (sd_host_model.sv reaches it through DPI); BIOS, IDE and floppy commands
// run interleaved, word by word, and every sector any side reads must match
// the image as the bench has written it. At the end the card itself must hold
// exactly what the bench wrote. The floppy moves single sectors of FDD.IMG
// (slot 1) by DMA, which the bench serves. The bench is also the CD-ROM
// drive, reading slot 2 (the whole card, as the BIOS mounts it) where neither
// image lies, up to 32 sectors at a time, through both its data port and its
// audio output's port; the audio output must not take two turns running
// while the CD-ROM read waits.
//
// Usage: Vsd_ide_tb [SEED] [STEPS]
#include "Vsd_ide_tb.h"
#include "svdpi.h"
#include "verilated.h"

#include <array>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <unordered_map>
#include <vector>

static Vsd_ide_tb *t;
static uint64_t now;
static int errors;
static std::mt19937_64 rng;
static uint64_t rnd(uint64_t n) { return n ? rng() % n : 0; }
static bool chance(int percent) { return (int)rnd(100) < percent; }

static void fail(const char *format, ...) {
    errors++;
    if (errors > 10) return;
    std::printf("FAIL at clock %llu: ", (unsigned long long)now);
    va_list args;
    va_start(args, format);
    std::vprintf(format, args);
    va_end(args);
    std::printf("\n");
    if (errors == 10) std::exit(1);
}

// ---- The card ----------------------------------------------------------------
static const uint32_t CARD_SECTORS = 1u << 22;
static std::unordered_map<uint32_t, std::array<uint32_t, 128>> written;
static uint32_t pattern(uint32_t sector, uint32_t word) {
    uint64_t x = (uint64_t)sector << 8 | word;
    x ^= x >> 31;
    x *= 0x9e3779b97f4a7c15ull;
    return (uint32_t)(x ^ x >> 29);
}
static uint32_t card_word(uint32_t sector, uint32_t word) {
    auto found = written.find(sector);
    return found == written.end() ? pattern(sector, word) : found->second[word];
}
// What the bench wrote, through either side: reads are checked against this.
static std::unordered_map<uint32_t, std::array<uint32_t, 128>> expected;
static uint32_t expected_word(uint32_t sector, uint32_t word) {
    auto found = expected.find(sector);
    return found == expected.end() ? pattern(sector, word) : found->second[word];
}
static void expect(uint32_t sector, const uint32_t *data) {
    auto &e = expected[sector];
    for (int w = 0; w < 128; w++) e[w] = data[w];
}

static long n_transfers, n_injected, n_failures;
static bool transfer_fails;
static int fail_percent;
extern "C" {
unsigned card_sectors() { return CARD_SECTORS; }
unsigned card_read(unsigned sector, unsigned word) {
    if (sector >= CARD_SECTORS) fail("card read of sector %u", sector);
    return card_word(sector, word);
}
void card_write(unsigned sector, unsigned word, unsigned value) {
    if (sector >= CARD_SECTORS) fail("card write of sector %u", sector);
    auto found = written.find(sector);
    if (found == written.end()) {
        std::array<uint32_t, 128> data;
        for (unsigned w = 0; w < 128; w++) data[w] = pattern(sector, w);
        found = written.emplace(sector, data).first;
    }
    found->second[word] = value;
}
// Writes never fail here: which sectors of a failed write reached the card
// is not something the bench could predict.
unsigned card_start(unsigned, unsigned count, svBit write) {
    n_transfers++;
    if (count == 0 || count > 32) fail("card transfer of %u sectors", count);
    transfer_fails = !write && chance(fail_percent);
    if (transfer_fails) n_injected++;
    return chance(70) ? rnd(8) : rnd(400);
}
svBit card_gap() { return chance(20); }
unsigned card_finish(svBit) { return transfer_fails ? 0x11 : 0; }
}

// ---- The floppy's DMA channel ----------------------------------------------------
struct Dma {
    bool to_memory = false;
    int pos = 0, count = 0, holdoff = 0;
    uint8_t buffer[512];
} dma;

// ---- The CD-ROM drive's card ports ----------------------------------------------
// The drive's data port and its audio output both read slot 2.
struct Reader {
    const char *name;
    CData *req, *count, *accept, *done, *error, *buf_we;
    IData *lba, *buf_wdata;
    SData *buf_addr;
    bool active = false, accepted = false;
    uint32_t lba_r = 0, n = 0;
    uint32_t buffer[32 * 128];
    bool seen[32 * 128];
    long reads = 0, sectors = 0, failures = 0;
};
static Reader cd, audio;
static int audio_percent;  // how often an idle audio port starts a read; 100: at once
static uint32_t cd_from, cd_to;  // the sectors they may read
static long n_cd_mounts, n_audio_waits;

static void reader_clock(Reader &r) {
    if (!r.active) return;
    if (*r.accept) {
        if (r.accepted) fail("%s read accepted twice", r.name);
        r.accepted = true;
        *r.req = 0;
    }
    if (*r.buf_we) {
        if (!r.accepted) fail("%s buffer write before the accept", r.name);
        unsigned a = *r.buf_addr;
        if (a >= r.n * 128) fail("%s buffer write at %u of a %u-sector read", r.name, a, r.n);
        else {
            r.buffer[a] = *r.buf_wdata;
            r.seen[a] = true;
        }
    }
    if (*r.done) {
        if (!r.accepted) fail("%s read done before the accept", r.name);
        if (*r.error) {
            if (n_failures >= n_injected) fail("%s read failed with %02x, no card error left", r.name, *r.error);
            n_failures++;
            r.failures++;
        } else
            for (unsigned w = 0; w < r.n * 128; w++)
                if (!r.seen[w] || r.buffer[w] != expected_word(r.lba_r + w / 128, w % 128)) {
                    fail("%s read at %u: sector %u word %u %s %08x, expected %08x", r.name, r.lba_r,
                         r.lba_r + w / 128, w % 128, r.seen[w] ? "is" : "missing,", r.buffer[w],
                         expected_word(r.lba_r + w / 128, w % 128));
                    break;
                }
        r.active = false;
    }
}

// The CD-ROM read was waiting at the last audio accept, and no other drive
// has had a turn since.
static bool cd_waited;
static void cd_clock() {
    if (t->cd_mount) n_cd_mounts++;
    // The audio output never takes two turns running while a drive waits.
    if (audio.active && !audio.accepted && t->audio_accept) {
        const bool waiting = cd.active && !cd.accepted && !t->cd_accept;
        if (waiting) n_audio_waits++;
        if (waiting && cd_waited) fail("two audio reads ahead of a waiting CD-ROM read");
        cd_waited = waiting;
    }
    if (t->drive_accept || (cd.active && !cd.accepted && t->cd_accept)) cd_waited = false;
    reader_clock(cd);
    reader_clock(audio);
}
static void reader_start(Reader &r);
static void audio_clock() {
    // While CD audio plays, the audio output asks again as soon as a read ends.
    if (audio_percent == 100 && !audio.active) reader_start(audio);
}

static void reader_start(Reader &r) {
    r.n = chance(30) ? 1 + rnd(5) : 1 + rnd(32);
    r.lba_r = chance(20) ? cd_to - r.n : cd_from + rnd(cd_to - cd_from - r.n);
    std::memset(r.seen, 0, sizeof r.seen);
    r.active = true;
    r.accepted = false;
    *r.req = 1;
    *r.lba = r.lba_r;
    *r.count = r.n;
    r.reads++;
    r.sectors += r.n;
}

// ---- The bus -------------------------------------------------------------------
static void cd_clock();
static void tick() {
    t->fdc_dack = 0;
    t->fdc_terminal = 0;
    if (dma.holdoff > 0) dma.holdoff--;
    else if (t->fdc_dreq && dma.pos < dma.count && chance(50)) {
        t->fdc_dack = 1;
        t->fdc_terminal = dma.pos == dma.count - 1;
        t->fdc_dma_rdata = dma.buffer[dma.pos];
        if (dma.to_memory) dma.buffer[dma.pos] = t->fdc_dma_wdata;
        dma.pos++;
        dma.holdoff = 5;
    }
    t->clk = 1;
    t->eval();
    now++;
    cd_clock();
    audio_clock();
    t->clk = 0;
    t->eval();
}

enum Target { SD, IDE, IDE_CTRL, FDC };
static uint32_t bus(Target target, unsigned addr, unsigned sel, bool we, uint32_t wdata = 0) {
    t->sd_cyc = target == SD;
    t->ide_cyc = target == IDE;
    t->ide_ctrl_cyc = target == IDE_CTRL;
    t->fdc_cyc = target == FDC;
    t->stb = 1;
    t->we = we;
    t->addr = addr;
    t->sel = sel;
    t->wdata = wdata;
    tick();
    t->stb = 0;
    // The floppy controller answers once it is done with the card.
    for (long n = 0; !t->ack && target == FDC; n++) {
        if (n > 2000000) {
            fail("no acknowledge from the floppy controller");
            std::exit(1);
        }
        tick();
    }
    if (!t->ack) fail("no acknowledge");
    uint32_t value = t->rdata;
    t->sd_cyc = t->ide_cyc = t->ide_ctrl_cyc = t->fdc_cyc = 0;
    tick();
    return value;
}

// ---- The image slots -------------------------------------------------------------
static uint32_t base[2], count[2];

// ---- BIOS engine at 500h ---------------------------------------------------------
enum { CONTROL = 0, LBA = 1, COUNT = 2, DATA = 3 };
static uint32_t bios_control() { return bus(SD, CONTROL, 0xf, false); }
static uint32_t bios_settle() {
    for (long n = 0;; n++) {
        uint32_t c = bios_control();
        if (!(c & 2)) return c;
        if (n > 200000) {
            fail("the BIOS engine stays busy");
            std::exit(1);
        }
    }
}

// One BIOS command in steps: issue, then the data in chunks.
struct BiosOp {
    bool active = false, write = false;
    int slot = 0;
    uint32_t lba = 0, n = 0, word = 0;
    std::vector<uint32_t> data;
};
static BiosOp bios;

// ---- IDE drive -------------------------------------------------------------------
static uint8_t ide_status() { return bus(IDE_CTRL, 1, 4, false) >> 16; }
static uint8_t ide_settle() {
    for (long n = 0;; n++) {
        uint8_t s = ide_status();
        if (!(s & 0x80)) return s;
        if (n > 2000000) {
            fail("the drive stays busy");
            std::exit(1);
        }
    }
}

struct IdeOp {
    bool active = false, write = false;
    uint32_t lba = 0, n = 0, sector = 0, word = 0;
    std::vector<uint32_t> data;
};
static IdeOp ide;

// ---- Floppy controller ---------------------------------------------------------
// Ports by number: 3F0h-3F3h are 0-3, 3F4h-3F7h are 4-7.
static uint8_t fdc_in(int port) { return bus(FDC, port >> 2, 1u << (port & 3), false) >> (8 * (port & 3)); }
static void fdc_out(int port, uint8_t value) { bus(FDC, port >> 2, 1u << (port & 3), true, (uint32_t)value << (8 * (port & 3))); }

struct FdcOp {
    bool active = false, write = false;
    uint32_t lba = 0;
};
static FdcOp fdc;
static long n_fdc_reads, n_fdc_writes;

// Sector ranges must not overlap between a BIOS and an IDE command in flight:
// which data either side sees would depend on the card's order. An IDE read
// also covers its read-ahead.
static bool overlaps(uint32_t a, uint32_t an, uint32_t b, uint32_t bn) { return a < b + bn && b < a + an; }
static bool clashes(int slot, uint32_t lba, uint32_t n) {
    if (slot == 1) return fdc.active && overlaps(lba, n, fdc.lba, 1);
    if (!ide.active) return false;
    return overlaps(lba, n, ide.lba, ide.n + (ide.write ? 0 : 8));
}
static bool clashes_bios(uint32_t lba, uint32_t n) {
    if (!bios.active || bios.slot != 0) return false;
    return overlaps(lba, n + 8, bios.lba, bios.n);
}

// Addresses: mostly a small hot area, so that later commands meet what
// earlier ones cached or wrote.
static uint32_t pick_lba(int slot, uint32_t n) {
    uint32_t limit = count[slot] - n;
    if (chance(70)) return std::min<uint32_t>(rnd(160), limit);
    if (chance(30)) return limit - rnd(std::min<uint32_t>(limit, 4));
    return rnd(limit + 1);
}

// Recent commands, for re-reads that meet caches and for writes into them.
struct Range {
    int slot;
    uint32_t lba, n;
};
static Range recent_bios_read{1, 0, 1}, recent_ide_read{0, 0, 1}, recent_write{0, 0, 1};
static uint32_t inside(const Range &r, uint32_t n, uint32_t margin, int slot) {
    uint32_t lba = r.lba + rnd(r.n + margin);
    if (lba > count[slot] - n) lba = count[slot] - n;
    return lba;
}

static long n_bios_reads, n_bios_writes, n_ide_reads, n_ide_writes, n_words;

static void bios_issue(BiosOp op);
static void bios_start() {
    BiosOp op;
    op.write = chance(35);
    op.slot = chance(60) ? 0 : 1;
    op.n = op.write ? 1 : chance(50) ? 1 + rnd(4) : 1 + rnd(32);
    for (int tries = 0;; tries++) {
        op.lba = pick_lba(op.slot, op.n);
        // Into what the drive read and holds, or what the BIOS just cached.
        if (op.write && op.slot == 0 && chance(40)) op.lba = inside(recent_ide_read, 1, 8, 0);
        else if (!op.write && chance(40)) {
            op.slot = recent_bios_read.slot;
            op.lba = inside(recent_bios_read, 1, 0, op.slot);
            op.n = 1 + rnd(recent_bios_read.lba + recent_bios_read.n - op.lba);
        } else if (!op.write && chance(30)) {
            op.slot = recent_write.slot;
            op.lba = inside(recent_write, 1, 0, op.slot);
        }
        if (op.lba > count[op.slot] - op.n) op.lba = count[op.slot] - op.n;
        if (!clashes(op.slot, op.lba, op.n)) break;
        if (tries > 50) return;
    }
    bios_issue(op);
}

static void bios_issue(BiosOp op) {
    if (!op.write) recent_bios_read = {op.slot, op.lba, op.n};
    if (bios_control() & 2) fail("BIOS engine busy between commands");
    bus(SD, LBA, 0xf, true, op.lba);
    bus(SD, COUNT, 0xf, true, op.n);
    bus(SD, CONTROL, 0xf, true, (op.write ? 4 : 2) | op.slot << 3);
    uint32_t c = bios_settle();
    if (op.write) {
        if (!(c & 8) || (c >> 8 & 0xff)) fail("BIOS write not loading: control %08x", c);
        for (int w = 0; w < 128; w++) op.data.push_back((uint32_t)rng());
        n_bios_writes++;
    } else {
        if (c >> 8 & 0xff) {
            if (n_failures >= n_injected) fail("BIOS read failed with %02x, no card error left", c >> 8 & 0xff);
            n_failures++;
            return;
        }
        if (!(c & 4)) fail("BIOS read without data: control %08x", c);
        n_bios_reads++;
    }
    op.active = true;
    bios = op;
}

static void bios_step() {
    unsigned total = bios.n * 128;
    for (unsigned chunk = 1 + rnd(96); chunk > 0 && bios.word < total; chunk--, bios.word++) {
        uint32_t sector = base[bios.slot] + bios.lba + bios.word / 128;
        if (bios.write)
            bus(SD, DATA, 0xf, true, bios.data[bios.word]);
        else {
            uint32_t got = bus(SD, DATA, 0xf, false), want = expected_word(sector, bios.word % 128);
            if (got != want) {
                fail("BIOS read slot %d sector %u word %u: %08x, expected %08x", bios.slot, bios.lba + bios.word / 128,
                     bios.word % 128, got, want);
                bios.active = false;
                return;
            }
        }
        n_words++;
    }
    if (bios.word < total) return;
    if (bios.write) {
        expect(base[bios.slot] + bios.lba, bios.data.data());
        recent_write = {bios.slot, bios.lba, 1};
        uint32_t c = bios_settle();
        if (c >> 8 & 0xff) fail("BIOS write failed: control %08x", c);
    } else if (bios_control() & 4)
        fail("BIOS read has data left");
    bios.active = false;
}

// One sector of FDD.IMG (18 sectors, 2 heads) by DMA.
static void fdc_issue(bool write, uint32_t lba) {
    fdc.active = true;
    fdc.write = write;
    fdc.lba = lba;
    dma.to_memory = !write;
    dma.pos = 0;
    dma.count = 512;
    for (auto &b : dma.buffer) b = rng();
    uint8_t c = lba / 36, h = lba / 18 % 2, sect = lba % 18 + 1;
    const uint8_t command[] = {(uint8_t)(write ? 0x45 : 0x46), (uint8_t)(h << 2), c, h, sect, 2, sect, 0x1b, 0xff};
    for (uint8_t b : command) fdc_out(5, b);
    (write ? n_fdc_writes : n_fdc_reads)++;
}

static void fdc_start() {
    bool write = chance(40);
    for (int tries = 0; tries < 50; tries++) {
        uint32_t lba = chance(60) ? rnd(160) : rnd(count[1]);
        if (chance(30)) lba = inside(recent_bios_read.slot == 1 ? recent_bios_read : recent_write, 1, 0, 1);
        if (bios.active && bios.slot == 1 && overlaps(lba, 1, bios.lba, bios.n)) continue;
        if (write) recent_write = {1, lba, 1};
        fdc_issue(write, lba);
        return;
    }
}

static void fdc_step() {
    if ((fdc_in(4) & 0xc0) != 0xc0) {
        for (int i = rnd(300); i > 0; i--) tick();
        return;
    }
    uint8_t result[7];
    for (auto &b : result) b = fdc_in(5);
    if (result[0] & 0xc0) fail("floppy %s at %u: ST0 %02x ST1 %02x", fdc.write ? "write" : "read", fdc.lba, result[0],
                               result[1]);
    if (dma.pos != 512) fail("floppy %s at %u moved %d bytes", fdc.write ? "write" : "read", fdc.lba, dma.pos);
    uint32_t sector = base[1] + fdc.lba;
    uint32_t words[128];
    std::memcpy(words, dma.buffer, 512);
    if (fdc.write)
        expect(sector, words);
    else {
        bool zero = true, same = true;
        for (int w = 0; w < 128; w++) {
            zero &= words[w] == 0;
            same &= words[w] == expected_word(sector, w);
        }
        // A failed card read reads as zeros, as an image read past its end
        // does in QEMU.
        if (!same && zero && n_failures < n_injected) n_failures++;
        else if (!same) fail("floppy read of sector %u differs", fdc.lba);
    }
    fdc.active = false;
}

static void fdc_setup() {
    fdc_out(2, 0x08);
    fdc_out(2, 0x0c);
    for (int i = 0; i < 4; i++) {
        fdc_out(5, 0x08);
        fdc_in(5);
        fdc_in(5);
    }
    const uint8_t specify[] = {0x03, 0xaf, 0x02};
    for (uint8_t b : specify) fdc_out(5, b);
    fdc_out(7, 0);
}

static void ide_command(uint32_t lba, uint32_t n, uint8_t cmd) {
    bus(IDE, 0, 0xc, true, (n & 0xff) << 16 | (lba & 0xff) << 24);
    bus(IDE, 1, 0xf, true, (lba >> 8 & 0xffff) | (0xe0 | (lba >> 24 & 0xf)) << 16 | (uint32_t)cmd << 24);
}

static void ide_issue(IdeOp op);
static void ide_start() {
    IdeOp op;
    op.write = chance(35);
    op.n = chance(40) ? 1 + rnd(4) : chance(70) ? 1 + rnd(40) : 1 + rnd(256);
    for (int tries = 0;; tries++) {
        op.lba = pick_lba(0, op.n);
        // Over what the BIOS cached, or re-reading what the drive holds or
        // what was just written.
        if (op.write && recent_bios_read.slot == 0 && chance(40)) {
            op.lba = inside(recent_bios_read, 1, 0, 0);
            op.n = 1 + rnd(4);
        } else if (!op.write && chance(30)) {
            op.lba = inside(recent_ide_read, 1, 8, 0);
            op.n = 1 + rnd(16);
        } else if (!op.write && recent_write.slot == 0 && chance(30)) {
            op.lba = inside(recent_write, 1, 0, 0);
            op.n = 1 + rnd(8);
        }
        if (op.lba > count[0] - op.n) op.lba = count[0] - op.n;
        if (!clashes_bios(op.lba, op.n)) break;
        if (tries > 50) return;
    }
    ide_issue(op);
}

static void ide_issue(IdeOp op) {
    if (op.write) recent_write = {0, op.lba, op.n};
    else recent_ide_read = {0, op.lba, op.n};
    if (ide_status() != 0x50 && !(ide_status() & 1)) fail("drive status %02x between commands", ide_status());
    ide_command(op.lba, op.n, op.write ? 0x30 : 0x20);
    op.active = true;
    (op.write ? n_ide_writes : n_ide_reads)++;
    ide = op;
}

// The drive raised an error: fine once per injected card error.
static void ide_error(uint8_t s) {
    uint8_t e = bus(IDE, 0, 2, false) >> 8;
    if (ide.write || e != 0x40 || n_failures >= n_injected)
        fail("IDE %s at %u: status %02x error %02x", ide.write ? "write" : "read", ide.lba + ide.sector, s, e);
    n_failures++;
    bus(IDE, 1, 8, false);
    ide.active = false;
}

static void ide_step() {
    if (ide.word == 0) {
        uint8_t s = ide_settle();
        if (s & 1) return ide_error(s);
        if (s != 0x58) {
            fail("IDE sector %u of %u: status %02x", ide.sector, ide.n, s);
            ide.active = false;
            return;
        }
        if (ide.write) {
            ide.data.clear();
            for (int w = 0; w < 128; w++) ide.data.push_back((uint32_t)rng());
        }
    }
    uint32_t sector = base[0] + ide.lba + ide.sector;
    for (unsigned chunk = 1 + rnd(96); chunk > 0 && ide.word < 128; chunk--, ide.word++) {
        if (ide.write)
            bus(IDE, 0, 0xf, true, ide.data[ide.word]);
        else {
            uint32_t got = bus(IDE, 0, 0xf, false), want = expected_word(sector, ide.word);
            if (got != want) {
                fail("IDE read sector %u word %u: %08x, expected %08x", ide.lba + ide.sector, ide.word, got, want);
                ide.active = false;
                return;
            }
        }
        n_words++;
    }
    if (ide.word < 128) return;
    if (ide.write) expect(sector, ide.data.data());
    ide.word = 0;
    if (++ide.sector < ide.n) return;
    uint8_t s = ide_settle();
    if (s & 1) return ide_error(s);
    if (s != 0x50) fail("IDE command end: status %02x", s);
    bus(IDE, 1, 8, false);
    ide.active = false;
}

// Each side's cache against the other side's writes, in the order the
// random mix rarely lines up: the BIOS caches sectors, the drive writes one,
// the BIOS reads it again; the drive reads (and reads ahead), the BIOS writes
// into that, the drive reads again.
static void run_bios(bool write, int slot, uint32_t lba, uint32_t n) {
    BiosOp op;
    op.write = write;
    op.slot = slot;
    op.lba = lba;
    op.n = n;
    bios_issue(op);
    while (bios.active) bios_step();
}
static void run_ide(bool write, uint32_t lba, uint32_t n) {
    IdeOp op;
    op.write = write;
    op.lba = lba;
    op.n = n;
    ide_issue(op);
    while (ide.active) ide_step();
}
static long n_directed;
static void directed() {
    n_directed++;
    uint32_t lba = rnd(count[0] - 64);
    if (chance(30)) {
        // A floppy write into what the BIOS engine cached from FDD.IMG.
        uint32_t f = rnd(count[1] - 32);
        run_bios(false, 1, f, 8 + rnd(25));
        fdc_issue(true, f + rnd(8));
        while (fdc.active) fdc_step();
        run_bios(false, 1, fdc.lba, 1);
    } else if (chance(50)) {
        run_bios(false, 0, lba, 8 + rnd(25));
        uint32_t x = lba + rnd(8);
        run_ide(true, x, 1);
        for (int i = rnd(2000); i > 0; i--) tick();
        run_bios(false, 0, x, 1);
    } else {
        run_ide(false, lba, 8 + rnd(25));
        for (int i = rnd(3000); i > 0; i--) tick();
        uint32_t x = lba + rnd(recent_ide_read.n + 8);
        run_bios(true, 0, x, 1);
        run_ide(false, x - rnd(std::min<uint32_t>(x, 4)), 1 + rnd(8));
    }
}

static void mount(int slot, uint32_t lba, uint32_t n) {
    bios_settle();
    bus(SD, LBA, 0xf, true, lba);
    bus(SD, COUNT, 0xf, true, n);
    bus(SD, CONTROL, 0xf, true, 3 | slot << 3);
    uint32_t c = bios_settle();
    if (slot == 3) {
        if (!(c >> 8 & 0xff)) fail("slot 3 mounted: control %08x", c);
        return;
    }
    if ((c >> 8 & 0xff) || !(c & 0x10)) fail("mount slot %d: control %08x", slot, c);
    if (slot < 2) {
        base[slot] = lba;
        count[slot] = n;
    }
}

int main(int argc, char **argv) {
    uint64_t seed = argc > 1 ? std::strtoull(argv[1], nullptr, 0) : 1;
    long steps = argc > 2 ? std::strtol(argv[2], nullptr, 0) : 4000;
    rng.seed(seed);
    fail_percent = seed % 2 ? 2 : 0;
    t = new Vsd_ide_tb;
    cd = Reader{"CD-ROM", &t->cd_req, &t->cd_count, &t->cd_accept, &t->cd_done, &t->cd_error, &t->cd_buf_we,
                &t->cd_lba, &t->cd_buf_wdata, &t->cd_buf_addr};
    audio = Reader{"audio", &t->audio_req, &t->audio_count, &t->audio_accept, &t->audio_done, &t->audio_error,
                   &t->audio_buf_we, &t->audio_lba, &t->audio_buf_wdata, &t->audio_buf_addr};
    t->reset = 1;
    for (int i = 0; i < 4; i++) tick();
    t->reset = 0;
    for (int i = 0; i < 4; i++) tick();

    mount(1, 1000 + rnd(1000), 2880);
    mount(0, base[1] + 2880 + rnd(5000), 1008 * (40 + rnd(10)) + rnd(500));
    mount(3, 0, 100);
    mount(2, 0, CARD_SECTORS);
    if (n_cd_mounts != 1 || t->cd_sectors != CARD_SECTORS)
        fail("slot 2: %ld mount pulses, %u sectors", n_cd_mounts, t->cd_sectors);
    cd_from = base[0] + count[0];
    cd_to = cd_from + 20000;
    // Some seeds play audio all the time, as during CD audio.
    audio_percent = seed % 3 ? 20 : 100;
    // The drive reads as absent (7Fh) until it has sized the image.
    for (long n = 0; ide_status() == 0x7f; n++)
        if (n > 100000) {
            fail("the drive stays absent");
            return 1;
        }
    ide_settle();
    // The drive's IDENTIFY sees the mounted image.
    ide_command(0, 1, 0xec);
    if (ide_settle() != 0x58) fail("IDENTIFY status %02x", ide_status());
    uint32_t identify[128];
    for (int w = 0; w < 128; w++) identify[w] = bus(IDE, 0, 0xf, false);
    if ((identify[0] >> 16) != count[0] / 1008) fail("IDENTIFY cylinders %u", identify[0] >> 16);
    fdc_setup();

    for (long step = 0; step < steps; step++) {
        if (step % 100 == 99) {
            while (bios.active) bios_step();
            while (ide.active) ide_step();
            while (fdc.active) fdc_step();
            directed();
        }
        if (!bios.active && chance(30)) bios_start();
        if (!ide.active && chance(40)) ide_start();
        if (!fdc.active && chance(30)) fdc_start();
        if (!cd.active && chance(40)) reader_start(cd);
        if (!audio.active && chance(audio_percent)) reader_start(audio);
        if (fdc.active && chance(30)) fdc_step();
        else if (bios.active && (!ide.active || chance(40))) bios_step();
        else if (ide.active) ide_step();
        else for (int i = rnd(200); i > 0; i--) tick();
    }
    while (bios.active) bios_step();
    while (ide.active) ide_step();
    while (fdc.active) fdc_step();
    audio_percent = 0;
    for (long n = 0; cd.active || audio.active; n++) {
        if (n > 2000000) {
            fail("the CD-ROM reads do not end");
            break;
        }
        tick();
    }
    for (int n = 0; n < 5000; n++) tick();
    for (auto &[sector, data] : expected)
        for (int w = 0; w < 128; w++)
            if (card_word(sector, w) != data[w]) {
                fail("card sector %u word %d: %08x, written %08x", sector, w, card_word(sector, w), data[w]);
                break;
            }
    for (auto &[sector, data] : written)
        if (!expected.count(sector)) fail("card sector %u written behind the bench's back", sector);

    std::printf("%s seed %llu: %ld steps, BIOS %ld reads %ld writes, IDE %ld reads %ld writes, floppy %ld reads %ld "
                "writes, %ld words, "
                "CD-ROM %ld reads (%ld sectors, %ld failed), audio %ld reads (%ld sectors, %ld failed, %ld ahead "
                "of the CD-ROM), "
                "%ld directed, %ld card transfers, %ld/%ld card errors seen, %llu clocks, %d errors\n",
                errors ? "FAILED" : "PASSED", (unsigned long long)seed, steps, n_bios_reads, n_bios_writes,
                n_ide_reads, n_ide_writes, n_fdc_reads, n_fdc_writes, n_words, cd.reads, cd.sectors, cd.failures,
                audio.reads, audio.sectors, audio.failures, n_audio_waits,
                n_directed, n_transfers, n_failures, n_injected, (unsigned long long)now,
                errors);
    delete t;
    return errors != 0;
}
