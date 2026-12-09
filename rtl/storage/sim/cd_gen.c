// SPDX-License-Identifier: GPL-2.0-or-later
// The CD-ROM drive's differential test: a host that drives the 86Box
// reference (cd_86box.c, cd_ref.h) and a drive under test (cd_dut.h) with
// the same port accesses, bus master transfers and timer firings, and
// compares every value read, the interrupt line, the armed timers (and their
// periods where the drive tells them), host memory after DMA and, where the
// drive gives it, CD audio. The test bench also plays the BIOS's part: it
// lays the disc's files out on the card, writes them to a directory for the
// reference, and gives the drive the track list through 560h-567h as
// qmtech_sd.c does (with qmtech_cue.h).
//
// After a fixed smoke test, random actions (-n): PACKET commands with
// random fields, transfer modes and byte counts, by PIO (16/32-bit) or bus
// master DMA, hosts that give up in the middle of a block, ATA commands,
// software resets, register pokes, the slave, media changes by the BIOS and
// CD audio pulls.
//
// Accepted differences: READ CAPACITY's last block is the lead-out - 1 (86Box
// says lead-out + 149), and when CD audio play ends the drive plays the
// samples before the end that 86Box's sound thread drops with the rest of
// its last 1176-frame piece. Not tried, as 86Box is wrong there in ways the drive
// does not copy (each marked where the generator avoids it): reads of LBA -1
// (00:01:74, also reached by READ CD MSF, whose frame number 86Box reads as
// packed M:S:F), DMA of more than the reply of MECHANISM STATUS, GET EVENT
// STATUS NOTIFICATION or READ SUBCHANNEL (86Box reads past its buffer), odd
// READ DVD STRUCTURE lengths and lengths under 20, read counts in the
// millions (86Box's buffer size overflows), PRD pointers past the memory
// (86Box reduces them modulo its memory size) and media changes while the
// host has left a PIO transfer of more than 64 KiB unfinished.
//
// Usage: cd_fw_native [-s seed] [-n random-actions] [-x script] [-k] [-v]
//   -x  run a script instead (see run_script), -k  report differences and go
//   on, -v  more output (twice: every access)
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "cd_dut.h"
#include "cd_ref.h"
#include "../../../firmware/seabios/src/hw/qmtech_cue.h"

#define MEM_KIB  512
#define MEM_SIZE (MEM_KIB * 1024)
#define BMIBA    8 /* the secondary channel's registers */
#define BSY      0x80
#define DRQ      0x08
#define ERR      0x01
#define MIN(a, b) ((a) < (b) ? (a) : (b))

static const cd_dut_t *dut;
static uint8_t ref_mem[MEM_SIZE], dut_mem[MEM_SIZE];
static int verbose;
static uint64_t rng_state = 1;

static uint32_t rnd(uint32_t n)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return n ? (uint32_t) (rng_state % n) : (uint32_t) rng_state;
}
static int chance(int percent) { return (int) rnd(100) < percent; }

// ---- What happened, for a failure report ----

#define LOG_LINES 400
static char log_ring[LOG_LINES][160];
static unsigned log_next;
static long steps;
static char context[200];

static void note(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(log_ring[log_next % LOG_LINES], sizeof(log_ring[0]), fmt, ap);
    va_end(ap);
    if (verbose > 1)
        printf("    %s\n", log_ring[log_next % LOG_LINES]);
    log_next++;
}

static int keep_going; // -k: report differences and go on (for chasing one)

static void fail(const char *fmt, ...)
{
    va_list ap;
    if (keep_going) {
        printf("  DIFFERENCE (%s): ", context);
        va_start(ap, fmt);
        vprintf(fmt, ap);
        va_end(ap);
        printf("\n");
        return;
    }
    printf("\nMISMATCH (%s, step %ld): ", context, steps);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\nreference: status %02X error %02X command %02X phase %02X bytes %04X packet %02X sense %X/%02X/%02X "
           "UA %d media %d\nlast accesses:\n",
           ref_cd_status(), ref_cd_error(), ref_cd_command(), ref_cd_phase(), ref_cd_byte_count(),
           ref_cd_packet_status(), ref_cd_sense_key(), ref_cd_asc(), ref_cd_ascq(), ref_cd_unit_attention(),
           ref_cd_media_status());
    unsigned first = log_next > LOG_LINES ? log_next - LOG_LINES : 0;
    for (unsigned i = first; i < log_next; i++)
        printf("  %s\n", log_ring[i % LOG_LINES]);
    exit(1);
}

// ---- The two drives side by side ----

static unsigned ref_timers(void) { return (ref_cd_device_pending() ? 1 : 0) | (ref_cd_board_pending() ? 2 : 0); }

static void check_state(void)
{
    dut->settle();
    steps++;
    const int ri = ref_cd_irq(), di = dut->irq();
    if (ri != di)
        fail("IRQ: reference %d, drive %d", ri, di);
    const unsigned rt = ref_timers(), dt = dut->timers();
    if (rt != dt)
        fail("armed timers: reference %u, drive %u", rt, dt);
    if (dut->delay) {
        for (int t = 0; t < 2; t++) {
            if (!(rt >> t & 1))
                continue;
            const double   r = (t ? ref_cd_board_delay() : ref_cd_device_delay()) * 1000.0;
            const uint64_t d = dut->delay(t);
            if (r - (double) d > 5.0 || (double) d - r > 5.0) // ns integers against doubles
                fail("%s timer period: reference %.3f ns, drive %llu ns", t ? "board" : "device", r,
                     (unsigned long long) d);
        }
    }
}

static unsigned lanes(int lane, int size) { return ((1u << size) - 1) << lane; }

// The reference's value of a port read, in the lanes of the access (FFh in
// lanes nothing answers).
static uint32_t ref_read(uint16_t port, int size)
{
    const int lane = port & 3;
    uint32_t  v    = 0xffffffffu, x;
    if (port >= 0x170 && port <= 0x177) {
        x = size == 1 ? ref_cd_inb(port) : size == 2 ? ref_cd_inw(port) : ref_cd_inl(port);
        v = size == 4 ? x : (v & ~(((1u << (8 * size)) - 1) << (8 * lane))) | x << (8 * lane);
    } else if (port >= 0x374 && port <= 0x377) {
        for (int k = 0; k < size; k++)
            if (lane + k == 2)
                v = (v & ~0xff0000u) | (uint32_t) ref_cd_inb(0x376) << 16;
    }
    return v;
}

static void port_map(uint16_t port, int *region, int *addr)
{
    if (port >= 0x170 && port <= 0x177)
        *region = 0;
    else if (port >= 0x374 && port <= 0x377)
        *region = 1;
    else {
        fprintf(stderr, "bad port %03X\n", port);
        exit(2);
    }
    *addr = (port >> 2) & 1;
}

static int32_t leadout;
static uint32_t capacity_patch(int cmd, int pos, uint32_t *mask);
static int cap_xfer;

// A port read on both; returns the reference's value of the port (not
// shifted to lanes). With patch, the drive's value may differ where
// patch_mask says, and must equal patch there.
static uint32_t h_in2(uint16_t port, int size, uint32_t patch, uint32_t patch_mask)
{
    int region, addr;
    port_map(port, &region, &addr);
    const int      lane = port & 3;
    if (port == 0x170 && cap_xfer >= 0 && !patch_mask) {
        patch = capacity_patch(0x25, cap_xfer, &patch_mask);
        if (size == 2)
            patch_mask &= 0xffff;
    }
    if (port == 0x170 && cap_xfer >= 0 && (cap_xfer += size) >= 4)
        cap_xfer = -1;
    const uint32_t r    = ref_read(port, size);
    const uint32_t d    = dut->io(region, addr, lanes(lane, size), 0, 0);
    const uint32_t want = (r & ~(patch_mask << (8 * lane))) | (patch & patch_mask) << (8 * lane);
    note("in%c %03X -> %0*X", size == 1 ? 'b' : size == 2 ? 'w' : 'l', port, size * 2,
         (r >> (8 * lane)) & (size == 4 ? 0xffffffffu : (1u << (8 * size)) - 1));
    if (d != want)
        fail("read of %03X (%d bytes): reference %08X, drive %08X", port, size, want, d);
    check_state();
    return size == 4 ? want : (want >> (8 * lane)) & ((1u << (8 * size)) - 1);
}

static uint32_t h_in(uint16_t port, int size) { return h_in2(port, size, 0, 0); }
static uint8_t  inb(uint16_t port) { return (uint8_t) h_in(port, 1); }

static void h_out(uint16_t port, int size, uint32_t val)
{
    int region, addr;
    port_map(port, &region, &addr);
    const int lane = port & 3;
    note("out%c %03X <- %0*X", size == 1 ? 'b' : size == 2 ? 'w' : 'l', port, size * 2, val);
    if (port <= 0x177 && port + size > 0x177)
        cap_xfer = -1; // a new command
    if (region == 0) {
        if (size == 1)
            ref_cd_outb(port, (uint8_t) val);
        else if (size == 2)
            ref_cd_outw(port, (uint16_t) val);
        else
            ref_cd_outl(port, val);
    } else {
        for (int k = 0; k < size; k++)
            if (lane + k >= 2)
                ref_cd_outb((uint16_t) (0x374 + lane + k), (uint8_t) (val >> (8 * k)));
    }
    dut->io(region, addr, lanes(lane, size), 1, size == 4 ? val : val << (8 * lane));
    check_state();
}

static void outb(uint16_t port, uint8_t v) { h_out(port, 1, v); }

// The bus master's registers (offsets 8-15), byte by byte on the reference.
static uint32_t bm_in(int off, int size)
{
    const int lane = off & 3;
    uint32_t  r    = 0xffffffffu;
    for (int k = 0; k < size; k++)
        r = (r & ~(0xffu << (8 * (lane + k)))) | (uint32_t) ref_cd_bm_inb(off + k) << (8 * (lane + k));
    const uint32_t d = dut->io(2, (off >> 2) & 1, lanes(lane, size), 0, 0);
    note("bm in %X (%d) -> %08X", off, size, r);
    if (d != r)
        fail("read of BMIBA+%X (%d bytes): reference %08X, drive %08X", off, size, r, d);
    check_state();
    return (r >> (8 * lane)) & (size == 4 ? 0xffffffffu : (1u << (8 * size)) - 1);
}

static void bm_out(int off, int size, uint32_t val)
{
    const int lane = off & 3;
    note("bm out %X (%d) <- %X", off, size, val);
    for (int k = 0; k < size; k++)
        ref_cd_bm_outb(off + k, (uint8_t) (val >> (8 * k)));
    dut->io(2, (off >> 2) & 1, lanes(lane, size), 1, size == 4 ? val : val << (8 * lane));
    check_state();
}

static uint32_t cfg_in(int addr)
{
    const uint32_t v = dut->io(3, addr, 15, 0, 0);
    check_state();
    return v;
}

static void cfg_out(int addr, uint32_t v)
{
    note("cfg out %X <- %X", 0x560 + addr * 4, v);
    dut->io(3, addr, 15, 1, v);
    check_state();
}

static void fire(unsigned mask)
{
    if ((ref_timers() & mask) != mask)
        fail("firing a timer that is not armed");
    note("fire %s", mask == 1 ? "device" : "board");
    if (mask & 2)
        ref_cd_fire_board();
    if (mask & 1)
        ref_cd_fire_device();
    dut->fire(mask);
    check_state();
}

static void compare_memory(void)
{
    if (memcmp(ref_mem, dut_mem, MEM_SIZE)) {
        uint32_t i = 0;
        while (ref_mem[i] == dut_mem[i])
            i++;
        fail("memory differs at %05X: reference %02X, drive %02X", i, ref_mem[i], dut_mem[i]);
    }
}

static void mem_write(uint32_t at, const void *src, uint32_t n)
{
    memcpy(ref_mem + at, src, n);
    memcpy(dut_mem + at, src, n);
}

static void mem_fill(uint32_t at, uint8_t v, uint32_t n)
{
    memset(ref_mem + at, v, n);
    memset(dut_mem + at, v, n);
}

static void compare_audio(int frames)
{
    static int16_t r[2 * 8192], d[2 * 8192];
    if (!dut->audio)
        return;
    note("audio %d frames", frames);
    const int rp = ref_cd_audio(r, frames), dp = dut->audio(d, frames);
    if (rp != dp)
        fail("audio: reference playing %d, drive %d", rp, dp);
    // ref_cd_audio pulls 1176 frames at a time and, as 86Box's sound thread,
    // drops the whole piece in which play ends; the drive plays its frames
    // up to the end. That piece is the first of the silent ones at the end.
    int skip_from = frames * 2, skip_to = frames * 2;
    if (!rp) {
        int last = -1;
        for (int i = 0; i < frames * 2; i++)
            if (r[i])
                last = i;
        skip_from = (last / 2 / 1176 + 1) * 1176 * 2;
        if (last < 0)
            skip_from = 0;
        skip_to = skip_from + 1176 * 2;
    }
    for (int i = 0; i < frames * 2; i++)
        if (r[i] != d[i] && (i < skip_from || i >= skip_to))
            fail("audio sample %d: reference %d, drive %d", i, r[i], d[i]);
    check_state();
}

// ---- Discs ----

static uint8_t  *card;
static uint32_t  card_sectors, card_used = 64;
static char      dir[256];
static struct cue_sheet sheet;

static uint8_t data_byte(uint32_t lba, unsigned i)
{
    uint32_t x = (lba + 1) * 2654435761u ^ (i >> 2) * 40503u;
    x ^= x >> 15;
    x *= 2246822519u;
    return (uint8_t) (x >> ((i & 3) * 8));
}

static void user_data(uint32_t lba, uint32_t volume_sectors, uint8_t *b)
{
    for (unsigned i = 0; i < 2048; i++)
        b[i] = data_byte(lba, i);
    if (lba == 16 || lba == 17) {
        memset(b, 0, 2048);
        b[0] = lba == 16 ? 1 : 255;
        memcpy(b + 1, "CD001", 5);
        b[6] = 1;
    }
    if (lba == 16) {
        memset(b + 8, ' ', 64);
        memcpy(b + 40, "FP486_CDGEN", 11);
        for (int k = 0; k < 4; k++) {
            b[80 + k] = (uint8_t) (volume_sectors >> (8 * k));
            b[87 - k] = (uint8_t) (volume_sectors >> (8 * k));
        }
        b[120] = b[123] = 1;
        b[124] = b[127] = 1;
        b[128] = 0x00; b[129] = 0x08;
        b[130] = 0x08; b[131] = 0x00;
        b[881] = 1;
    }
}

static uint32_t edc_table[256];
static uint8_t  ecc_f[256], ecc_b[256];

static void edc_ecc_init(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t e = i;
        for (int k = 0; k < 8; k++)
            e = (e >> 1) ^ ((e & 1) ? 0xd8018001u : 0);
        edc_table[i] = e;
        uint32_t j = (i << 1) ^ ((i & 0x80) ? 0x11d : 0);
        ecc_f[i]   = (uint8_t) j;
        ecc_b[i ^ (j & 0xff)] = (uint8_t) i;
    }
}

static void ecc_gen(const uint8_t *src, uint32_t major_count, uint32_t minor_count, uint32_t major_mult,
                    uint32_t minor_inc, uint8_t *dest)
{
    uint32_t size = major_count * minor_count;
    for (uint32_t major = 0; major < major_count; major++) {
        uint32_t index = (major >> 1) * major_mult + (major & 1);
        uint8_t  a = 0, b = 0;
        for (uint32_t minor = 0; minor < minor_count; minor++) {
            uint8_t t = src[index];
            index += minor_inc;
            if (index >= size)
                index -= size;
            a ^= t;
            b ^= t;
            a = ecc_f[a];
        }
        a                         = ecc_b[ecc_f[a] ^ b];
        dest[major]               = a;
        dest[major + major_count] = a ^ b;
    }
}

static uint8_t bcd(unsigned v) { return (uint8_t) (((v / 10) << 4) | (v % 10)); }

// A Mode 1 sector at disc LBA lba with valid EDC and ECC.
static void raw_mode1(uint32_t lba, uint32_t volume_sectors, uint8_t *s)
{
    uint32_t f = lba + 150;
    memset(s, 0, 2352);
    memset(s + 1, 0xff, 10);
    s[12] = bcd(f / 75 / 60);
    s[13] = bcd(f / 75 % 60);
    s[14] = bcd(f % 75);
    s[15] = 1;
    user_data(lba, volume_sectors, s + 16);
    uint32_t edc = 0;
    for (int i = 0; i < 2064; i++)
        edc = (edc >> 8) ^ edc_table[(edc ^ s[i]) & 0xff];
    for (int k = 0; k < 4; k++)
        s[2064 + k] = (uint8_t) (edc >> (8 * k));
    ecc_gen(s + 12, 86, 24, 2, 86, s + 2076);
    ecc_gen(s + 12, 52, 43, 86, 88, s + 2248);
}

static void audio_sector(uint32_t lba, uint8_t *s)
{
    for (unsigned i = 0; i < 2352; i++)
        s[i] = (uint8_t) (data_byte(lba, i) ^ 0x5a);
}

// A file on the card (at the next free sector) and in the directory.
static void add_file(const char *name, const uint8_t *data, uint32_t bytes)
{
    char  path[512];
    FILE *fp;
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    fp = fopen(path, "wb");
    if (!fp || fwrite(data, 1, bytes, fp) != bytes) {
        perror(path);
        exit(2);
    }
    fclose(fp);
    const uint32_t sectors = (bytes + 511) / 512;
    if (card_used + sectors > card_sectors) {
        fprintf(stderr, "card full\n");
        exit(2);
    }
    memcpy(card + (uint64_t) card_used * 512, data, bytes);
    memset(card + (uint64_t) card_used * 512 + bytes, 0xee, sectors * 512 - bytes);
    // The BIOS finds the file by name: remember where it is.
    for (int i = 0; i < CUE_MAX_FILES; i++)
        if (!sheet.file[i].name[0] || !strcmp(sheet.file[i].name, name)) {
            snprintf(sheet.file[i].name, CUE_NAME_LEN, "%s", name);
            sheet.file[i].bytes  = bytes;
            sheet.file[i].sector = card_used;
            break;
        }
    card_used += sectors + 1 + rnd(7);
}

static void write_text(const char *name, const char *text)
{
    char  path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *fp = fopen(path, "w");
    fputs(text, fp);
    fclose(fp);
}

// The BIOS's qmtech_cd_setup with this cue sheet, and 86Box's media menu
// with the same sheet.
static void mount_cue(const char *cue_name, const char *cue)
{
    struct cue_file files[CUE_MAX_FILES];
    char            path[512];

    snprintf(context, sizeof(context), "mount %s", cue_name);
    memcpy(files, sheet.file, sizeof(files));
    write_text(cue_name, cue);

    if (cfg_in(0) != 0x31304443)
        fail("no magic at 560h");
    cfg_out(0, 1); // BEGIN
    ref_cd_eject();
    check_state();

    const char *error = cue_parse(&sheet, cue, (unsigned) strlen(cue));
    for (int i = 0; !error && i < sheet.files; i++) {
        int k = 0;
        while (k < CUE_MAX_FILES && strcmp(files[k].name, sheet.file[i].name))
            k++;
        if (k == CUE_MAX_FILES) {
            fprintf(stderr, "%s: no file %s\n", cue_name, sheet.file[i].name);
            exit(2);
        }
        sheet.file[i].bytes  = files[k].bytes;
        sheet.file[i].sector = files[k].sector;
    }
    if (!error)
        error = cue_layout(&sheet);
    if (error) {
        fprintf(stderr, "%s: %s\n", cue_name, error);
        exit(2);
    }
    for (int t = 0; t < sheet.tracks; t++) {
        const struct cue_track *ct = &sheet.track[t];
        const struct cue_file  *f  = &sheet.file[ct->idx[ct->idx[0].type == CUE_INDEX_NORMAL ? 0 : 1].file];
        cfg_out(0, 2);
        cfg_out(1, ct->number | (ct->attr << 8) | (ct->mode << 16));
        cfg_out(1, ct->sector_size);
        cfg_out(1, (uint32_t) ct->index0);
        cfg_out(1, (uint32_t) ct->index1);
        cfg_out(1, (uint32_t) ct->data_lba);
        cfg_out(1, f->sector);
        cfg_out(1, ct->offset);
    }
    if (cfg_in(1) != (uint32_t) sheet.tracks)
        fail("564h: track count");
    cfg_out(0, 4);
    cfg_out(1, 0);
    cfg_out(0, 3);
    snprintf(path, sizeof(path), "%s/%s", dir, cue_name);
    if (ref_cd_insert(path))
        fail("86Box cannot load %s", path);
    cfg_out(1, (uint32_t) sheet.leadout);
    leadout = sheet.leadout;
    memcpy(sheet.file, files, sizeof(files));
    if (verbose)
        printf("  mounted %s: %d tracks, lead-out %d\n", cue_name, sheet.tracks, sheet.leadout);
}

#define ISO_SECTORS  2000
#define DATA_SECTORS 1000
#define AUDIO2_START 1000
#define AUDIO3_START 1300
#define BIN_SECTORS  1500
#define Y1_SECTORS   600
#define Y2_SECTORS   900

static void make_discs(void)
{
    uint8_t *b = malloc((size_t) BIN_SECTORS * 2352);
    for (uint32_t lba = 0; lba < ISO_SECTORS; lba++)
        user_data(lba, ISO_SECTORS, b + (size_t) lba * 2048);
    add_file("TEST.ISO", b, ISO_SECTORS * 2048);
    for (uint32_t lba = 0; lba < BIN_SECTORS; lba++) {
        if (lba < DATA_SECTORS)
            raw_mode1(lba, BIN_SECTORS, b + (size_t) lba * 2352);
        else
            audio_sector(lba, b + (size_t) lba * 2352);
    }
    add_file("X.BIN", b, BIN_SECTORS * 2352);
    for (uint32_t lba = 0; lba < Y1_SECTORS; lba++)
        user_data(lba, Y1_SECTORS, b + (size_t) lba * 2048);
    add_file("Y1.ISO", b, Y1_SECTORS * 2048);
    for (uint32_t i = 0; i < Y2_SECTORS; i++)
        audio_sector(5000 + i, b + (size_t) i * 2352);
    add_file("Y2.BIN", b, Y2_SECTORS * 2352);
    free(b);
}

static const char y_cue[] = "FILE \"Y1.ISO\" BINARY\r\n"
                            "  TRACK 01 MODE1/2048\r\n    INDEX 01 00:00:00\r\n"
                            "FILE \"Y2.BIN\" BINARY\r\n"
                            "  TRACK 02 AUDIO\r\n    INDEX 00 00:00:00\r\n    INDEX 01 00:02:00\r\n"
                            "  TRACK 03 AUDIO\r\n    PREGAP 00:01:00\r\n    INDEX 01 00:06:00\r\n"
                            "  TRACK 04 AUDIO\r\n    INDEX 00 00:09:00\r\n    INDEX 01 00:09:30\r\n";
static const char iso_cue[] = "FILE \"TEST.ISO\" BINARY\r\n  TRACK 01 MODE1/2048\r\n    INDEX 01 00:00:00\r\n";
static const char bin_cue[] = "FILE \"X.BIN\" BINARY\r\n"
                              "  TRACK 01 MODE1/2352\r\n    INDEX 01 00:00:00\r\n"
                              "  TRACK 02 AUDIO\r\n    INDEX 01 00:13:25\r\n"
                              "  TRACK 03 AUDIO\r\n    INDEX 01 00:17:25\r\n";

// ---- ATAPI commands ----

typedef struct {
    int status, error, ireason, len, blocks, aborted;
} result_t;

enum { XFER_PIO16, XFER_PIO32, XFER_PIO_MIX, XFER_DMA };

static uint8_t data[65536 * 4];

// Fires the device timer while the drive is busy and has one armed.
static void srst(void);
static int  fuzzing;         // random host behaviour inside a command
static int  stop_after = -1; // the host gives up after this many bytes

static void run_drive(void)
{
    for (int n = 0; (ref_cd_status() & BSY) && ref_cd_device_pending(); n++) {
        if (n > 3000) {
            // Waiting for something that will not come (a DMA transfer the
            // bus master cannot do): the host times out and resets.
            if (!fuzzing)
                fail("drive stays busy");
            note("timeout: software reset");
            srst();
            return;
        }
        fire(1);
    }
}

// Where the host is in READ CAPACITY's data, which may be read across
// commands (a host that gave up on it, and reads it later): -1 when not in it.
static int cap_xfer = -1;

// The drive's data for READ CAPACITY: the last block is lead-out - 1.
static uint32_t capacity_patch(int cmd, int pos, uint32_t *mask)
{
    *mask = 0;
    if (cmd != 0x25 || pos >= 4)
        return 0;
    const uint32_t last = (uint32_t) leadout - 1;
    uint8_t        be[4] = { (uint8_t) (last >> 24), (uint8_t) (last >> 16), (uint8_t) (last >> 8), (uint8_t) last };
    uint32_t       v = 0;
    for (int k = 0; k < 4 && pos + k < 4; k++) {
        v |= (uint32_t) be[pos + k] << (8 * k);
        *mask |= 0xffu << (8 * k);
    }
    return v;
}

#define PRD_AT  0x1000
#define DATA_AT 0x10000


// Polls the status while the drive works, as drivers do, sometimes.
static void poll_busy(void)
{
    if (fuzzing && chance(15) && (ref_cd_status() & BSY))
        inb(chance(50) ? 0x376 : 0x177);
}

// A PACKET command; bc is the byte count limit. Data in lands in data[];
// data out comes from out (out_len bytes, zeros beyond).
static result_t packet_out(const uint8_t *cdb, int xfer, uint16_t bc, const uint8_t *out, int out_len)
{
    result_t r = { 0 };
    const int dma = xfer == XFER_DMA;
    static uint8_t zeros[65536];
    if (!out)
        out = zeros;

    note("PACKET %02X %02X %02X %02X %02X %02X %02X %02X %02X %02X %02X %02X %s bc %u", cdb[0], cdb[1], cdb[2], cdb[3],
         cdb[4], cdb[5], cdb[6], cdb[7], cdb[8], cdb[9], cdb[10], cdb[11], dma ? "DMA" : "PIO", bc);
    if (dma) {
        // A PRD table of random pieces over 128 KiB at DATA_AT.
        uint32_t prd[64], left = 0x20000, at = DATA_AT, n = 0;
        if (fuzzing && chance(10))
            left = 2 * (1 + rnd(0x8000));
        while (left) {
            uint32_t piece = left;
            if (chance(70) && n < 30)
                piece = 2 + 2 * rnd(MIN(left, 0x6000) / 2);
            if (piece > 0x10000)
                piece = 0x10000;
            left -= piece;
            prd[n * 2]     = at;
            prd[n * 2 + 1] = (piece & 0xffff) | (left ? 0 : 0x80000000u);
            at += piece;
            n++;
        }
        mem_write(PRD_AT, prd, n * 8);
        mem_fill(DATA_AT, 0xcc, 0x20000);
        mem_write(DATA_AT, out, out_len > 0 ? (uint32_t) out_len : 0);
        bm_out(BMIBA + 0, 1, 0x00);
        bm_out(BMIBA + 2, 1, 0x06);
        bm_out(BMIBA + 4, 4, PRD_AT);
    }
    outb(0x176, 0xa0);
    outb(0x171, dma ? 1 : 0);
    outb(0x174, bc & 0xff);
    outb(0x175, bc >> 8);
    outb(0x177, 0xa0);
    poll_busy();
    run_drive();
    const int st = ref_cd_status();
    if ((st & (BSY | DRQ)) != DRQ) {
        r.status = inb(0x177);
        r.error  = inb(0x171);
        return r;
    }
    // Whether the drive takes this as the command packet (and not, say, as
    // data of a command the host gave up on): only then is it READ
    // CAPACITY's data that comes.
    const int is_capacity = cdb[0] == 0x25 && (ref_cd_phase() & 3) == 1;
    if ((ref_cd_phase() & 3) == 1)
        cap_xfer = is_capacity && !dma ? 0 : -1;
    if (xfer == XFER_PIO32 || (xfer != XFER_PIO16 && chance(50))) {
        for (int i = 0; i < 12; i += 4)
            h_out(0x170, 4, cdb[i] | cdb[i + 1] << 8 | cdb[i + 2] << 16 | (uint32_t) cdb[i + 3] << 24);
    } else {
        for (int i = 0; i < 12; i += 2)
            h_out(0x170, 2, cdb[i] | cdb[i + 1] << 8);
    }
    if (dma) {
        poll_busy();
        bm_out(BMIBA + 0, 1, (out_len > 0) ? 0x01 : 0x09);
    }

    for (;;) {
        poll_busy();
        run_drive();
        r.status  = inb(0x177);
        r.ireason = inb(0x172);
        if (r.status & BSY)
            break; // waiting for something the host does not do here
        if (!(r.status & DRQ))
            break;
        const int n = inb(0x174) | inb(0x175) << 8;
        if (!n) { // not a packet command's block (an ATA command's): give up
            r.aborted = 1;
            return r;
        }
        // Sometimes the host gives up in the middle of a block.
        // (Not in READ CAPACITY's data, whose difference the bench follows
        // only within the command.)
        int stop = fuzzing && !is_capacity && chance(3) ? 2 * (int) rnd((uint32_t) n / 2 + 1) : -1;
        if (stop_after >= r.len && stop_after < r.len + n)
            stop = stop_after - r.len;
        for (int i = 0; i < n;) {
            if (i == stop) {
                note("host stops at %d of %d", i, n);
                r.len += i;
                r.aborted = 1;
                return r;
            }
            const int wide = (xfer == XFER_PIO32 || (xfer == XFER_PIO_MIX && chance(50))) && n - i >= 4;
            if (!(r.ireason & 2)) {
                uint32_t v = 0;
                for (int k = 0; k < (wide ? 4 : 2); k++)
                    v |= (uint32_t) (r.len + i + k < out_len ? out[r.len + i + k] : 0) << (8 * k);
                h_out(0x170, wide ? 4 : 2, v);
            } else {
                uint32_t       mask = 0, patch = 0;
                const uint32_t v   = h_in2(0x170, wide ? 4 : 2, patch, wide ? mask : mask & 0xffff);
                const uint32_t got = (v & ~mask) | (patch & mask);
                for (int k = 0; k < (wide ? 4 : 2); k++)
                    if (r.len + i + k < (int) sizeof(data))
                        data[r.len + i + k] = (uint8_t) (got >> (8 * k));
            }
            i += wide ? 4 : 2;
        }
        r.len += n;
        r.blocks++;
        if (r.blocks > 100000)
            fail("endless DRQ blocks");
    }
    if (!(ref_cd_status() & DRQ))
        cap_xfer = -1;
    r.error = inb(0x171);
    if (dma) {
        const int bs = bm_in(BMIBA + 2, 1);
        bm_out(BMIBA + 0, 1, 0x00);
        bm_out(BMIBA + 2, 1, bs & 0x06);
        if (is_capacity && memcmp(ref_mem + DATA_AT, dut_mem + DATA_AT, 4)) {
            uint32_t m;
            for (int k = 0; k < 4; k++)
                ref_mem[DATA_AT + k] = (uint8_t) (capacity_patch(0x25, k, &m));
        }
        compare_memory();
        memcpy(data, ref_mem + DATA_AT, 0x20000);
        r.len = -1;
    }
    return r;
}

static result_t packet(const uint8_t *cdb, int xfer, uint16_t bc) { return packet_out(cdb, xfer, bc, NULL, 0); }

static void cdb_set(uint8_t *cdb, int n, ...)
{
    va_list ap;
    memset(cdb, 0, 12);
    va_start(ap, n);
    for (int i = 0; i < n; i++)
        cdb[i] = (uint8_t) va_arg(ap, int);
    va_end(ap);
}

static void expect(int cond, const char *fmt, ...)
{
    if (cond)
        return;
    va_list ap;
    printf("\nCHECK FAILED (%s): ", context);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    exit(1);
}

static result_t cmd(const char *what, const uint8_t *cdb, int xfer, uint16_t bc)
{
    snprintf(context, sizeof(context), "%s", what);
    result_t r = packet(cdb, xfer, bc);
    if (verbose)
        printf("  %-34s status %02X error %02X reason %02X %d bytes, %d blocks\n", what, r.status, r.error, r.ireason,
               r.len, r.blocks);
    return r;
}

static int good(result_t r) { return !(r.status & (ERR | DRQ | BSY)); }

static void identify(void)
{
    snprintf(context, sizeof(context), "IDENTIFY PACKET DEVICE");
    outb(0x176, 0xa0);
    outb(0x177, 0xa1);
    run_drive();
    const int st = inb(0x177);
    expect((st & DRQ) != 0, "IDENTIFY PACKET: no DRQ (status %02X)", st);
    uint16_t w[256];
    for (int i = 0; i < 256; i++)
        w[i] = (uint16_t) h_in(0x170, 2);
    char model[41];
    for (int i = 0; i < 20; i++) {
        model[2 * i]     = (char) (w[27 + i] >> 8);
        model[2 * i + 1] = (char) w[27 + i];
    }
    model[40] = 0;
    if (verbose)
        printf("  IDENTIFY PACKET DEVICE: model \"%s\"\n", model);
    expect(!strncmp(model, "86B_CD00", 8), "model %s", model);
    inb(0x177);
}

static void smoke(void)
{
    uint8_t  cdb[12];
    result_t r;

    // Power on: the signature.
    snprintf(context, sizeof(context), "power on");
    for (int p = 0x171; p <= 0x177; p++)
        inb((uint16_t) p);
    inb(0x376);
    h_in(0x374, 4);
    h_in(0x170, 4);
    bm_in(BMIBA, 4);
    bm_in(BMIBA + 4, 4);

    mount_cue("TEST.CUE", iso_cue);
    identify();

    // The unit attention of the new disc, then ready.
    cdb_set(cdb, 0);
    r = cmd("TEST UNIT READY", cdb, XFER_PIO16, 0);
    expect(r.status & ERR, "no unit attention");
    cdb_set(cdb, 5, 0x03, 0, 0, 0, 18);
    r = cmd("REQUEST SENSE", cdb, XFER_PIO16, 18);
    expect(good(r) && data[2] == 6 && data[12] == 0x28, "sense %X/%02X", data[2], data[12]);
    cdb_set(cdb, 0);
    r = cmd("TEST UNIT READY", cdb, XFER_PIO16, 0);
    expect(good(r), "not ready");

    cdb_set(cdb, 5, 0x12, 0, 0, 0, 96);
    r = cmd("INQUIRY", cdb, XFER_PIO16, 96);
    expect(good(r) && !memcmp(data + 8, "FP-486  ", 8) && !memcmp(data + 16, "86B_CD00", 8), "inquiry");

    cdb_set(cdb, 1, 0x25);
    r = cmd("READ CAPACITY", cdb, XFER_PIO16, 8);
    expect(good(r) && (data[0] << 24 | data[1] << 16 | data[2] << 8 | data[3]) == ISO_SECTORS - 1, "capacity");
    r = cmd("READ CAPACITY (DMA)", cdb, XFER_DMA, 8);

    for (int msf = 0; msf < 2; msf++) {
        cdb_set(cdb, 9, 0x43, msf ? 2 : 0, 0, 0, 0, 0, 0, 0x03, 0x24);
        r = cmd(msf ? "READ TOC (MSF)" : "READ TOC", cdb, XFER_PIO16, 0xfffe);
        expect(good(r), "READ TOC");
    }
    cdb_set(cdb, 10, 0x43, 0, 0, 0, 0, 0, 0, 0x03, 0x24, 0x40);
    r = cmd("READ TOC (session)", cdb, XFER_PIO32, 0xfffe);
    cdb_set(cdb, 10, 0x43, 2, 2, 0, 0, 0, 0, 0x03, 0x24, 0x80);
    r = cmd("READ TOC (raw)", cdb, XFER_PIO_MIX, 0xfffe);

    static const struct {
        uint32_t lba;
        uint16_t count, bc;
        int      xfer;
    } reads[] = {
        { 16, 1, 0xfffe, XFER_PIO16 },  { 16, 2, 0xfffe, XFER_PIO32 }, { 100, 7, 0x1000, XFER_PIO16 },
        { 200, 12, 0x2000, XFER_PIO32 }, { 300, 5, 0x0802, XFER_PIO_MIX }, { 16, 1, 0xfffe, XFER_DMA },
        { 1000, 20, 0, XFER_DMA },       { 1990, 10, 0, XFER_DMA },     { 1995, 10, 0x8000, XFER_PIO16 },
        { 0, 40, 0xfffe, XFER_PIO32 },   { 1500, 64, 0, XFER_DMA },
    };
    for (unsigned i = 0; i < sizeof(reads) / sizeof(reads[0]); i++) {
        char what[64];
        snprintf(what, sizeof(what), "READ(10) %u+%u %s", reads[i].lba, reads[i].count,
                 reads[i].xfer == XFER_DMA ? "DMA" : reads[i].xfer == XFER_PIO16 ? "PIO16" :
                 reads[i].xfer == XFER_PIO32 ? "PIO32" : "PIO mixed");
        cdb_set(cdb, 9, 0x28, 0, reads[i].lba >> 24, reads[i].lba >> 16 & 0xff, reads[i].lba >> 8 & 0xff,
                reads[i].lba & 0xff, 0, reads[i].count >> 8, reads[i].count & 0xff);
        r = cmd(what, cdb, reads[i].xfer, reads[i].bc);
        if (reads[i].lba == 16 && good(r))
            expect(!memcmp(data + 1, "CD001", 5), "no volume descriptor");
    }

    // A read longer than the drive's 64K ring that the host gives up on
    // past 64K: 86Box keeps its buffer, and the word read of the next
    // command's odd-length reply takes the old byte after it.
    stop_after = 70000;
    cdb_set(cdb, 9, 0x28, 0, 0, 0, 0x01, 0x29, 0, 0, 0x38);
    r = cmd("READ(10) 297+56 PIO16, host stops", cdb, XFER_PIO16, 0x1000);
    stop_after = -1;
    srst();
    cdb_set(cdb, 9, 0x46, 0, 0, 0, 0, 0, 0, 0, 0x15);
    r = cmd("GET CONFIGURATION 21 bytes", cdb, XFER_PIO16, 0xfffe);
    expect(good(r), "GET CONFIGURATION");

    // The BIN/CUE with audio.
    mount_cue("X.CUE", bin_cue);
    cdb_set(cdb, 0);
    r = cmd("TEST UNIT READY", cdb, XFER_PIO16, 0);
    cdb_set(cdb, 0);
    r = cmd("TEST UNIT READY", cdb, XFER_PIO16, 0);
    cdb_set(cdb, 9, 0x43, 2, 0, 0, 0, 0, 0, 0x03, 0x24);
    r = cmd("READ TOC (MSF)", cdb, XFER_PIO16, 0xfffe);
    expect(good(r) && data[3] == 3, "three tracks");
    cdb_set(cdb, 10, 0xbe, 0, 0, 0, 0, 20, 0, 0, 2, 0xf8);
    r = cmd("READ CD 20+2 raw", cdb, XFER_PIO32, 0xfffe);
    expect(good(r) && r.len == 2 * 2352 && data[15] == 1, "raw sector");
    cdb_set(cdb, 10, 0xbe, 0, 0, 0, 0x03, 0xf0, 0, 0, 3, 0x10);
    r = cmd("READ CD audio 1008+3", cdb, XFER_DMA, 0);
    cdb_set(cdb, 10, 0x45, 0, 0, 0, AUDIO2_START >> 8, AUDIO2_START & 0xff, 0, 0, 200);
    r = cmd("PLAY AUDIO(10)", cdb, XFER_PIO16, 0);
    expect(good(r), "PLAY AUDIO");
    compare_audio(588 * 3);
    cdb_set(cdb, 10, 0x42, 2, 0x40, 1, 0, 0, 0, 0, 16);
    r = cmd("READ SUBCHANNEL", cdb, XFER_PIO16, 16);
    expect(good(r) && data[1] == 0x11, "audio status %02X", data[1]);
    compare_audio(588 * 2 + 100);
    cdb_set(cdb, 10, 0x42, 0, 0x40, 1, 0, 0, 0, 0, 16);
    r = cmd("READ SUBCHANNEL (LBA)", cdb, XFER_PIO32, 16);
}

// ---- Random actions ----

static long op_count[256];
static int  disc; // 0 empty, 1 ISO, 2 BIN/CUE, 3 two files with pre-gaps

static void mount_random(void)
{
    const int d = (int) rnd(4);
    if (d == 0) {
        snprintf(context, sizeof(context), "eject by the BIOS");
        cfg_out(0, 1);
        ref_cd_eject();
        check_state();
    } else
        mount_cue(d == 1 ? "TEST.CUE" : d == 2 ? "X.CUE" : "Y.CUE", d == 1 ? iso_cue : d == 2 ? bin_cue : y_cue);
    disc = d;
}

// An LBA worth trying on the disc.
static uint32_t pick_lba(void)
{
    static const int32_t marks[] = { 0, 16, 150, 599, 600, 750, 999, 1000, 1050, 1299, 1300, 1499, 1500, 1995, 2000 };
    const int32_t        end     = leadout > 0 ? leadout : 2000;
    switch (rnd(8)) {
        case 0: return (uint32_t) (marks[rnd(sizeof(marks) / sizeof(marks[0]))] + (int32_t) rnd(5) - 2);
        case 1: return (uint32_t) (end + (int32_t) rnd(300) - 150);
        case 2: return rnd(0x100000);
        default: return rnd((uint32_t) end);
    }
}

// Reading LBA -1 (00:01:74): 86Box's image takes sector FFFFFFFFh as "the
// current position" and its read cache takes LBA -1 as "nothing cached",
// which the drive does not copy. Reads that would reach it are moved.
static void avoid_lba_minus_1(uint32_t *lba, uint32_t n)
{
    const int32_t l = (int32_t) *lba;
    if (l < 0 && l > -100000 && l + (int32_t) (n ? n : 1) > -1)
        *lba = (uint32_t) (n < 2 && chance(50) ? -2 : 0);
}

static void put_msf(uint8_t *p, uint32_t lba)
{
    uint32_t f = lba + 150;
    if (f == 149) // 00:01:74 is LBA -1, which the drive does not take as 86Box does
        f = 150;
    p[0] = (uint8_t) (f / 75 / 60);
    p[1] = (uint8_t) (f / 75 % 60);
    p[2] = (uint8_t) (f % 75);
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t) (v >> 24);
    p[1] = (uint8_t) (v >> 16);
    p[2] = (uint8_t) (v >> 8);
    p[3] = (uint8_t) v;
}

static uint16_t pick_bc(void)
{
    static const uint16_t bcs[] = { 0xfffe, 0xffff, 0x8000, 0x800, 0x930, 0x200, 0x10, 0x0, 0x1000, 0xf800 };
    if (chance(70))
        return bcs[rnd(sizeof(bcs) / sizeof(bcs[0]))];
    return (uint16_t) (chance(80) ? 2 * rnd(0x8000) : rnd(0x10000));
}

static uint16_t pick_alloc(int big)
{
    if (chance(20))
        return (uint16_t) rnd(32);
    return (uint16_t) (big ? rnd(0x10000) : rnd(256));
}

// A random PACKET command. Returns the data out length (in out).
static int random_cdb(uint8_t *c, uint8_t *out)
{
    static const uint8_t ops[] = { 0x00, 0x03, 0x12, 0x25, 0x28, 0x28, 0x28, 0xa8, 0x08, 0x2b, 0xbe, 0xbe, 0xb9, 0x43,
                                   0x43, 0x42, 0x42, 0x44, 0x1a, 0x5a, 0x5a, 0x15, 0x55, 0x45, 0xa5, 0x47, 0x48, 0x49,
                                   0xa9, 0x4b, 0x4e, 0x1b, 0x1e, 0x46, 0x4a, 0x51, 0x52, 0xbd, 0xbb, 0xad, 0x01, 0xbc,
                                   0xb8, 0xd5, 0xba, 0x5c, 0xff, 0x2f };
    uint8_t op = ops[rnd(sizeof(ops))];
    uint32_t lba, n;
    int      out_len = 0;
    memset(c, 0, 12);
    c[0] = op;
    switch (op) {
        case 0x03: c[4] = (uint8_t) rnd(40); break;
        case 0x12:
            c[4] = (uint8_t) rnd(256);
            if (chance(10)) {
                c[1] = 1;
                c[2] = (uint8_t) (chance(50) ? rnd(256) : rnd(4) * 0x40);
            }
            break;
        case 0x28: case 0xa8: case 0x08: case 0x2b:
            lba = pick_lba();
            n   = chance(80) ? rnd(33) : rnd(81);
            avoid_lba_minus_1(&lba, n);
            if (op == 0x08) {
                c[1] = (uint8_t) ((lba >> 16) & 0x1f);
                c[2] = (uint8_t) (lba >> 8);
                c[3] = (uint8_t) lba;
                c[4] = (uint8_t) n;
            } else {
                put32(c + 2, lba);
                if (op == 0xa8)
                    put32(c + 6, n);
                else if (op == 0x28) {
                    c[7] = (uint8_t) (n >> 8);
                    c[8] = (uint8_t) n;
                }
            }
            break;
        case 0xbe: case 0xb9: case 0xb8: case 0xd5: {
            static const uint8_t flags[] = { 0x10, 0xf8, 0x78, 0x20, 0x40, 0x50, 0x80, 0x18, 0x30, 0xb8, 0x58, 0xf0 };
            lba = pick_lba();
            n   = chance(85) ? rnd(17) : rnd(40);
            avoid_lba_minus_1(&lba, n);
            c[1] = (uint8_t) (rnd(6) << 2);
            if (op == 0xbe || op == 0xb8) {
                put32(c + 2, lba);
                c[6] = 0;
                c[7] = (uint8_t) (n >> 8);
                c[8] = (uint8_t) n;
            } else {
                // 86Box reads the frame number of READ CD MSF as packed
                // M:S:F, so frames 149 and 330 are both "LBA -1" (see
                // avoid_lba_minus_1): ranges with them are moved.
                uint32_t fs = lba + 150, fe = lba + 150 + n;
                if (fs > 0xffff)
                    fs = fe = 0;
                if (fs <= 330 && fe >= 149) {
                    fs = 331 + rnd(100);
                    fe = fs + n;
                }
                put_msf(c + 3, fs - 150);
                put_msf(c + 6, fe - 150);
            }
            c[9]  = chance(80) ? flags[rnd(sizeof(flags))] : (uint8_t) (rnd(256) & 0xfe);
            if (chance(20))
                c[9] |= (uint8_t) (rnd(3) << 1);
            c[10] = chance(80) ? 0 : (uint8_t) rnd(5);
            if (op == 0xb8 || op == 0xd5)
                c[10] = 0;
            break;
        }
        case 0x43:
            c[1] = chance(50) ? 2 : 0;
            if (chance(70))
                c[2] = (uint8_t) rnd(3);
            else
                c[9] = (uint8_t) (rnd(3) << 6);
            c[6] = chance(60) ? 0 : chance(50) ? (uint8_t) rnd(6) : (uint8_t) (chance(50) ? 0xaa : rnd(256));
            n    = pick_alloc(1);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x42:
            c[1] = chance(50) ? 2 : 0;
            c[2] = chance(85) ? 0x40 : 0;
            c[3] = chance(70) ? 1 : (uint8_t) rnd(4);
            c[6] = (uint8_t) rnd(5);
            n    = pick_alloc(0);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x44:
            c[1] = chance(50) ? 2 : 0;
            lba  = pick_lba();
            avoid_lba_minus_1(&lba, 1);
            put32(c + 2, lba);
            n    = pick_alloc(0);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x1a: case 0x5a: {
            static const uint8_t pages[] = { 0x01, 0x0d, 0x0e, 0x2a, 0x3f, 0x3f, 0x01, 0x0e };
            c[1] = chance(20) ? 8 : 0;
            c[2] = (uint8_t) ((rnd(4) << 6) | (chance(90) ? pages[rnd(sizeof(pages))] : rnd(64)));
            n    = pick_alloc(op == 0x5a);
            if (op == 0x1a)
                c[4] = (uint8_t) n;
            else {
                c[7] = (uint8_t) (n >> 8);
                c[8] = (uint8_t) n;
            }
            break;
        }
        case 0x15: case 0x55: {
            // A parameter list with one page: CD audio control (0Eh), or
            // error recovery (01h) or the CD parameters page (0Dh).
            const int hdr  = op == 0x55 ? 8 : 4;
            static const uint8_t pages[] = { 0x0e, 0x0e, 0x01, 0x0d };
            const uint8_t page = pages[rnd(4)];
            const int plen = page == 0x0e ? 14 : page == 0x01 ? 6 : 6;
            memset(out, 0, 64);
            out[hdr]     = page;
            out[hdr + 1] = (uint8_t) plen;
            for (int i = 2; i < plen + 2; i++)
                out[hdr + i] = (uint8_t) rnd(256);
            if (page == 0x0e && chance(70)) {
                out[hdr + 8]  = 1;
                out[hdr + 9]  = (uint8_t) (chance(50) ? 0xff : rnd(256));
                out[hdr + 10] = 2;
                out[hdr + 11] = (uint8_t) (chance(50) ? 0xff : rnd(256));
            }
            out_len = hdr + 2 + plen;
            c[1]    = 0x10;
            if (op == 0x15)
                c[4] = (uint8_t) out_len;
            else
                c[8] = (uint8_t) out_len;
            break;
        }
        case 0x45: case 0xa5: case 0x47: {
            lba = chance(70) ? 1000 + rnd(500) : pick_lba();
            n   = chance(80) ? rnd(300) : rnd(3000);
            if (op == 0x47) {
                put_msf(c + 3, lba);
                put_msf(c + 6, lba + n);
                if (chance(10))
                    c[3] = c[4] = c[5] = 0xff;
            } else {
                put32(c + 2, chance(10) ? 0xffffffffu : lba);
                if (op == 0x45) {
                    c[7] = (uint8_t) (n >> 8);
                    c[8] = (uint8_t) n;
                } else
                    put32(c + 6, n);
            }
            break;
        }
        case 0x48:
            c[4] = (uint8_t) rnd(5);
            c[5] = (uint8_t) rnd(3);
            c[7] = (uint8_t) rnd(5);
            c[8] = (uint8_t) rnd(3);
            break;
        case 0x49: case 0xa9:
            put32(c + 2, rnd(400));
            c[6] = (uint8_t) rnd(5);
            if (op == 0x49)
                c[8] = (uint8_t) rnd(100);
            else
                c[9] = (uint8_t) rnd(100);
            break;
        case 0x4b: c[8] = (uint8_t) rnd(2); break;
        case 0x1b: c[4] = chance(60) ? (uint8_t) rnd(4) : 1; break;
        case 0x1e: c[4] = (uint8_t) rnd(2); break;
        case 0x46:
            c[1] = (uint8_t) rnd(3);
            c[3] = chance(70) ? 0 : (uint8_t) rnd(0x110);
            n    = pick_alloc(1);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x4a:
            c[1] = chance(90) ? 1 : 0;
            c[4] = chance(80) ? 0x10 : (uint8_t) rnd(256);
            n    = pick_alloc(0);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x51:
            n    = pick_alloc(0);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0x52:
            c[1] = (uint8_t) rnd(3);
            put32(c + 2, chance(50) ? rnd(5) : pick_lba());
            n    = pick_alloc(0);
            c[7] = (uint8_t) (n >> 8);
            c[8] = (uint8_t) n;
            break;
        case 0xbd:
            n    = pick_alloc(0);
            c[8] = (uint8_t) (n >> 8);
            c[9] = (uint8_t) n;
            break;
        case 0xbb:
            c[2] = (uint8_t) rnd(256);
            c[3] = (uint8_t) rnd(256);
            break;
        case 0xad:
            // Allocation lengths under 20 overrun 86Box's buffer: not tried.
            c[7] = chance(80) ? (uint8_t) rnd(5) : 0xff;
            c[1] = 0;
            n    = 20 + 2 * rnd(1024); // even: 86Box reads one byte past an odd buffer
            c[8] = (uint8_t) (n >> 8);
            c[9] = (uint8_t) n;
            break;
        case 0xba: case 0xbc:
            put32(c + 2, pick_lba());
            put32(c + 6, rnd(2000));
            c[9] = (uint8_t) (rnd(3) << 6);
            break;
        default:
            for (int i = 1; i < 12; i++)
                c[i] = chance(50) ? 0 : (uint8_t) rnd(256);
            break;
    }
    if (chance(2)) { // a stray bit somewhere
        const int at = 1 + (int) rnd(11);
        // But not in the length of a read: 86Box's buffer size overflows
        // (and it crashes) for counts in the millions.
        const int length = ((op == 0xa8 && at >= 6 && at <= 7) || ((op == 0xbe || op == 0xb8) && at == 6) ||
                            ((op == 0xb9 || op == 0xd5) && at >= 3 && at <= 8));
        if (!length)
            c[at] ^= (uint8_t) (1u << rnd(8));
    }
    return out_len;
}

// PIO transfers of more than 64 KiB: kept within 64 KiB of the commands
// that fill the ring as they go (the drive only keeps 64 KiB ahead).
static void random_packet(void)
{
    uint8_t  c[12], out[64];
    const int out_len = random_cdb(c, out);
    int xfer = (int) rnd(4);
    uint16_t bc = pick_bc();
    op_count[c[0]]++;
    snprintf(context, sizeof(context), "command %02X", c[0]);
    if (out_len && xfer == XFER_DMA && chance(50))
        xfer = XFER_PIO16;
    // By DMA, 86Box moves the allocation length from a buffer that may be
    // smaller (MECHANISM STATUS 8 bytes, GET EVENT STATUS NOTIFICATION 12,
    // READ SUBCHANNEL 128): it reads past its heap buffer. Not tried.
    if (xfer == XFER_DMA) {
        const int at = c[0] == 0xbd ? 8 : (c[0] == 0x4a || c[0] == 0x42) ? 7 : -1;
        const int max = c[0] == 0xbd ? 8 : c[0] == 0x4a ? 12 : 128;
        if (at >= 0 && (c[at] << 8 | c[at + 1]) > max) {
            c[at]     = 0;
            c[at + 1] = (uint8_t) rnd((uint32_t) max + 1);
        }
        if (c[0] == 0xbd)
            c[7] = 0;
    }
    result_t r = packet_out(c, xfer, bc, out, out_len);
    if (verbose)
        printf("  %02X %s: status %02X error %02X len %d%s\n", c[0], xfer == XFER_DMA ? "DMA" : "PIO", r.status, r.error,
               r.len, r.aborted ? " (aborted)" : "");
    if (c[0] == 0x1b && (c[4] & 3) == 2 && !(r.status & ERR))
        ; // ejected: the disc stays known for a load
}

static void random_ata(void)
{
    static const uint8_t cmds[] = { 0xa1, 0xa1, 0xec, 0x08, 0x08, 0xef, 0xe5, 0x00, 0x90, 0xe0, 0xe1, 0x91, 0x20,
                                    0x30, 0xc8, 0xca, 0xe7, 0xda, 0xa2, 0x10, 0x70, 0xf8 };
    const uint8_t cmd = cmds[rnd(sizeof(cmds))];
    snprintf(context, sizeof(context), "ATA command %02X", cmd);
    if (cmd == 0xef) {
        outb(0x171, chance(70) ? 0x03 : (uint8_t) rnd(256));
        outb(0x172, chance(70) ? (uint8_t) ((rnd(3) << 3) | rnd(8)) : (uint8_t) rnd(256));
    }
    outb(0x177, cmd);
    for (int blocks = 0; blocks < 4; blocks++) {
        poll_busy();
        run_drive();
        while (ref_cd_board_pending())
            fire(2);
        const int st = inb(0x177);
        if (!(st & DRQ) || (st & BSY))
            break;
        // A block of data in (IDENTIFY): the host reads part or all of it.
        const int words = chance(90) ? 256 : (int) rnd(256);
        for (int i = 0; i < words; i++)
            h_in(0x170, chance(20) ? 4 : 2);
        if (words < 256)
            break;
    }
    inb(0x171);
}

static void srst(void)
{
    outb(0x376, 0x04);
    outb(0x376, 0x00);
    while (ref_timers()) {
        if (ref_cd_board_pending())
            fire(2);
        else
            fire(1);
    }
}

static void random_register(void)
{
    snprintf(context, sizeof(context), "registers");
    switch (rnd(10)) {
        case 0: // software reset
            outb(0x376, (uint8_t) (0x04 | (rnd(2) << 1)));
            if (chance(50))
                inb(0x376);
            outb(0x376, (uint8_t) (rnd(2) << 1));
            while (ref_timers() && chance(90)) {
                if (ref_cd_board_pending())
                    fire(2);
                else
                    fire(1);
            }
            break;
        case 1: outb(0x376, (uint8_t) (chance(80) ? rnd(2) << 1 : rnd(256))); break;
        case 2: // the slave (the master's shadow)
            outb(0x176, 0xb0);
            for (int p = 0x171; p <= 0x177; p++)
                if (chance(50))
                    inb((uint16_t) p);
            if (chance(30)) {
                outb(0x177, chance(50) ? 0xa1 : 0xa0);
                if (ref_timers() & 1)
                    run_drive();
                inb(0x177);
            }
            outb(0x176, chance(90) ? 0xa0 : (uint8_t) rnd(256));
            break;
        case 3: {
            const uint16_t port = (uint16_t) (0x171 + rnd(6));
            outb(port, (uint8_t) rnd(256));
            break;
        }
        case 4: {
            const uint16_t port = (uint16_t) (0x170 + rnd(8));
            const int      size = port & 1 ? 1 : (port & 2) ? (chance(50) ? 2 : 1) : (int) (1u << rnd(3));
            h_in(port, size);
            break;
        }
        case 5: h_in((uint16_t) (0x374 + rnd(4)), 1); break;
        case 6: h_in(0x374, 4); break;
        case 7: { // the bus master's registers
            const int off = BMIBA + (int) rnd(8);
            if (chance(50))
                bm_in(off, 1);
            else if (off != BMIBA) {
                // 86Box keeps the PRD pointer within its memory (ptr %=
                // memory size), the drive does not know the size: values
                // past the bench's memory are not tried.
                uint8_t v = (uint8_t) rnd(256);
                if (off == BMIBA + 6)
                    v &= (MEM_SIZE >> 16) - 1;
                else if (off == BMIBA + 7)
                    v = 0;
                bm_out(off, 1, v);
            }
            break;
        }
        case 8: h_out((uint16_t) (0x170 + 4 * rnd(2)), 4, rnd(0xffffffffu)); break;
        default: inb(0x177); break;
    }
}

static void fuzz(long actions)
{
    fuzzing = 1;
    for (long a = 0; a < actions; a++) {
        if (verbose > 1)
            printf("action %ld\n", a);
        // What is still running: usually let it finish first.
        while (ref_timers() && chance(80)) {
            if (ref_cd_board_pending())
                fire(2);
            else
                fire(1);
        }
        const int what = (int) rnd(100);
        if (what < 2) {
            // Not while a PIO transfer the host gave up on is pending: 86Box
            // has all of it in its buffer, the drive only 64 KiB ahead of
            // the host (the rest would come from the new disc).
            if (!(ref_cd_status() & DRQ))
                mount_random();
        }
        else if (what < 70)
            random_packet();
        else if (what < 78)
            random_ata();
        else if (what < 93)
            random_register();
        else if (dut->audio) {
            snprintf(context, sizeof(context), "audio");
            compare_audio(1 + (int) rnd(chance(50) ? 600 : 8000));
        }
        if (ref_cd_selected())
            outb(0x176, 0xa0);
    }
    fuzzing = 0;
}

// A script for chasing a difference: commands separated by ';', each
// "m<disc>" (mount 0-3 as in the random actions), "d<hex bytes>" (a PACKET
// command by DMA), "p<hex bytes>" (by PIO), "a<frames>" (audio pull).
static void run_script(const char *script)
{
    verbose = verbose ? verbose : 1;
    fuzzing = 0;
    for (const char *s = script; *s;) {
        const char kind = *s++;
        uint8_t    c[12] = { 0 };
        int        n     = 0;
        if (kind == 'm') {
            const int d = (int) strtol(s, NULL, 0);
            if (d == 0) {
                cfg_out(0, 1);
                ref_cd_eject();
                check_state();
            } else
                mount_cue(d == 1 ? "TEST.CUE" : d == 2 ? "X.CUE" : "Y.CUE", d == 1 ? iso_cue : d == 2 ? bin_cue : y_cue);
        } else if (kind == 'a')
            compare_audio((int) strtol(s, NULL, 0));
        else if (kind == 'p' || kind == 'd') {
            const char *t = s;
            while (*t && *t != ';' && n < 12) {
                while (*t == ' ')
                    t++;
                if (!*t || *t == ';')
                    break;
                c[n++] = (uint8_t) strtoul(t, (char **) &t, 16);
            }
            cmd(kind == 'd' ? "script (DMA)" : "script (PIO)", c, kind == 'd' ? XFER_DMA : XFER_PIO16, 0xfffe);
            printf("    data:");
            for (int i = 0; i < 24; i++)
                printf(" %02X", data[i]);
            printf("\n");
        }
        while (*s && *s != ';')
            s++;
        if (*s == ';')
            s++;
    }
}

int main(int argc, char **argv)
{
    uint64_t seed = 1;
    long     actions = 0;
    const char *script = NULL;
    int      opt;

    while ((opt = getopt(argc, argv, "s:n:x:kv")) != -1) {
        if (opt == 's')
            seed = strtoull(optarg, NULL, 0);
        else if (opt == 'n')
            actions = strtol(optarg, NULL, 0);
        else if (opt == 'x')
            script = optarg;
        else if (opt == 'k')
            keep_going = 1;
        else if (opt == 'v')
            verbose++;
        else {
            fprintf(stderr, "usage: %s [-s seed] [-n random-actions] [-x script] [-v]\n", argv[0]);
            return 2;
        }
    }
    rng_state = seed * 0x9e3779b97f4a7c15ull + 7;
    dut       = &cd_native_dut;

    snprintf(dir, sizeof(dir), "%s/cdgen.XXXXXX", getenv("TMPDIR") ? getenv("TMPDIR") : "/tmp");
    if (!mkdtemp(dir)) {
        perror(dir);
        return 2;
    }
    edc_ecc_init();
    card_sectors = 32768;
    card         = calloc(card_sectors, 512);
    make_discs();

    ref_cd_set_identity("FP-486", "1.00");
    ref_cd_init(NULL);
    ref_cd_memory(ref_mem, MEM_KIB);
    dut->init(seed, dut_mem, MEM_KIB);
    dut->card(card, card_sectors);
    dut->mount();
    check_state();

    if (script) {
        run_script(script);
        printf("%s: script passed, %ld steps\n", dut->name, steps);
        return 0;
    }
    smoke();

    char stats[256];
    dut->stats(stats, sizeof(stats));
    printf("%s: smoke passed, %ld steps (%s)\n", dut->name, steps, stats);

    if (actions > 0) {
        fuzz(actions);
        dut->stats(stats, sizeof(stats));
        printf("%s: seed %llu, %ld random actions passed, %ld steps (%s)\n", dut->name, (unsigned long long) seed,
               actions, steps, stats);
        printf("%s: commands", dut->name);
        for (int op = 0; op < 256; op++)
            if (op_count[op])
                printf(" %02X:%ld", op, op_count[op]);
        printf("\n");
    }

    char cmdline[600];
    snprintf(cmdline, sizeof(cmdline), "rm -rf '%s'", dir);
    if (system(cmdline))
        ;
    return 0;
}
