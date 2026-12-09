/* Drives the 86Box CD-ROM reference (cd_86box.c) through its ports the way
 * a host driver would, on an ISO image and on a BIN/CUE image with audio
 * tracks that it writes to a temporary directory, printing what it sees.
 * Exits nonzero on anything it can check that is wrong.
 *
 * Timers: every ATAPI phase that 86Box schedules is a callback on the
 * drive's timer. The host loop below is: write the command (and the 12-byte
 * packet), then fire the device timer until the drive shows DRQ or stops
 * being busy, move the DRQ block, and repeat. */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "cd_ref.h"

#define BASE   0x170
#define DEVCTL 0x376
#define BSY    0x80
#define DRDY   0x40
#define DRQ    0x08
#define ERR    0x01

#define ISO_SECTORS   2000
#define DATA_SECTORS  1000 /* track 1 of the BIN/CUE */
#define AUDIO2_START  1000
#define AUDIO2_LEN    300
#define AUDIO3_START  1300
#define AUDIO3_LEN    200
#define BIN_SECTORS   (AUDIO3_START + AUDIO3_LEN)

static int failures;

static void fail(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    printf("  FAIL: ");
    vprintf(fmt, ap);
    printf("\n");
    va_end(ap);
    failures++;
}

/* ---- Images ---- */

static uint8_t data_byte(uint32_t lba, unsigned i)
{
    uint32_t x = (lba + 1) * 2654435761u ^ (i >> 2) * 40503u;
    x ^= x >> 15;
    x *= 2246822519u;
    return (uint8_t) (x >> ((i & 3) * 8));
}

static uint8_t audio_byte(uint32_t lba, unsigned i) { return (uint8_t) (data_byte(lba, i) ^ 0x5a); }

/* User data of a data sector: the pattern, with a minimal ISO 9660 primary
 * volume descriptor in sector 16 and a terminator in 17. */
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
        memcpy(b + 40, "FP486_CDREF", 11);
        for (int k = 0; k < 4; k++) {
            b[80 + k] = (uint8_t) (volume_sectors >> (8 * k));
            b[87 - k] = (uint8_t) (volume_sectors >> (8 * k));
        }
        b[120] = b[123] = 1;           /* volume set size */
        b[124] = b[127] = 1;           /* volume sequence number */
        b[128] = 0x00; b[129] = 0x08;  /* logical block size 2048 */
        b[130] = 0x08; b[131] = 0x00;
        b[881] = 1;                    /* file structure version */
    }
}

/* EDC and the P/Q ECC of a Mode 1 sector (ECMA-130 annex A/B). */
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

static void ecc_block(const uint8_t *src, uint32_t major_count, uint32_t minor_count, uint32_t major_mult,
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

static uint8_t bcd(int v) { return (uint8_t) (((v / 10) << 4) | (v % 10)); }

static void raw_data_sector(uint32_t lba, uint8_t *s)
{
    uint32_t f = lba + 150;
    memset(s, 0, 2352);
    memset(s + 1, 0xff, 10);
    s[12] = bcd(f / 75 / 60);
    s[13] = bcd(f / 75 % 60);
    s[14] = bcd(f % 75);
    s[15] = 1;
    user_data(lba, BIN_SECTORS, s + 16);
    uint32_t edc = 0;
    for (int i = 0; i < 2064; i++)
        edc = (edc >> 8) ^ edc_table[(edc ^ s[i]) & 0xff];
    for (int k = 0; k < 4; k++)
        s[2064 + k] = (uint8_t) (edc >> (8 * k));
    ecc_block(s + 12, 86, 24, 2, 86, s + 2076);
    ecc_block(s + 12, 52, 43, 86, 88, s + 2248);
}

static void raw_sector(uint32_t lba, uint8_t *s)
{
    if (lba < DATA_SECTORS)
        raw_data_sector(lba, s);
    else
        for (unsigned i = 0; i < 2352; i++)
            s[i] = audio_byte(lba, i);
}

static void msf_string(uint32_t lba, char *out)
{
    sprintf(out, "%02u:%02u:%02u", lba / 75 / 60, lba / 75 % 60, lba % 75);
}

static void write_images(const char *dir, char *iso, char *cue)
{
    uint8_t s[2352];
    char    bin[1024], a[16], b[16];
    FILE   *fp;

    sprintf(iso, "%s/TEST.ISO", dir);
    fp = fopen(iso, "wb");
    for (uint32_t lba = 0; lba < ISO_SECTORS; lba++) {
        user_data(lba, ISO_SECTORS, s);
        fwrite(s, 1, 2048, fp);
    }
    fclose(fp);

    sprintf(bin, "%s/X.BIN", dir);
    fp = fopen(bin, "wb");
    for (uint32_t lba = 0; lba < BIN_SECTORS; lba++) {
        raw_sector(lba, s);
        fwrite(s, 1, 2352, fp);
    }
    fclose(fp);

    sprintf(cue, "%s/X.CUE", dir);
    fp = fopen(cue, "w");
    msf_string(AUDIO2_START, a);
    msf_string(AUDIO3_START, b);
    fprintf(fp, "FILE \"X.BIN\" BINARY\r\n"
                "  TRACK 01 MODE1/2352\r\n"
                "    INDEX 01 00:00:00\r\n"
                "  TRACK 02 AUDIO\r\n"
                "    INDEX 01 %s\r\n"
                "  TRACK 03 AUDIO\r\n"
                "    INDEX 01 %s\r\n", a, b);
    fclose(fp);
}

/* ---- Host side ---- */

static int fired_total;
static int show_timers;

/* Fire the drive's timer until it asks for the host (DRQ) or is done. */
static int wait_drive(void)
{
    int fired = 0;
    while ((ref_cd_status() & BSY) && ref_cd_device_pending()) {
        if (show_timers)
            printf("    fire the device timer (%.1f us)\n", ref_cd_device_delay());
        ref_cd_fire_device();
        fired++;
        if (fired > 100000) {
            fail("drive stays busy");
            break;
        }
    }
    fired_total += fired;
    return fired;
}

static void select_master(void)
{
    ref_cd_outb(BASE + 6, 0xa0);
}

static void print_regs(const char *what)
{
    printf("  %-22s status %02X error %02X 172h %02X 173h %02X 174h %02X 175h %02X irq %d\n", what,
           ref_cd_status(), ref_cd_inb(BASE + 1), ref_cd_inb(BASE + 2), ref_cd_inb(BASE + 3),
           ref_cd_inb(BASE + 4), ref_cd_inb(BASE + 5), ref_cd_irq());
}

static void expect_signature(const char *what)
{
    uint8_t r[4] = { ref_cd_inb(BASE + 2), ref_cd_inb(BASE + 3), ref_cd_inb(BASE + 4), ref_cd_inb(BASE + 5) };
    print_regs(what);
    if (r[0] != 0x01 || r[1] != 0x01 || r[2] != 0x14 || r[3] != 0xeb)
        fail("%s: signature %02X %02X %02X %02X, not 01 01 14 EB", what, r[0], r[1], r[2], r[3]);
}

typedef struct {
    int     status;     /* final status */
    int     error;      /* final error */
    int     ireason;    /* final interrupt reason */
    int     len;        /* bytes moved */
    int     drq_blocks;
    int     fired;
} result_t;

/* PACKET by PIO: byte count limit bc; data in goes to buf (up to max). */
static result_t packet_pio(const uint8_t *cdb, uint16_t bc, uint8_t *buf, int max, int verbose)
{
    result_t r = { 0 };
    int      fired0 = fired_total;

    show_timers = verbose;
    select_master();
    ref_cd_outb(BASE + 1, 0x00); /* PIO */
    ref_cd_outb(BASE + 4, bc & 0xff);
    ref_cd_outb(BASE + 5, bc >> 8);
    ref_cd_outb(BASE + 7, 0xa0);
    wait_drive();
    int st = ref_cd_status(), ir = ref_cd_inb(BASE + 2);
    if ((st & (BSY | DRQ)) != DRQ || (ir & 3) != 1)
        fail("PACKET: no request for the command packet (status %02X, reason %02X)", st, ir);
    for (int i = 0; i < 12; i += 2)
        ref_cd_outw(BASE, cdb[i] | (cdb[i + 1] << 8));

    for (;;) {
        wait_drive();
        int irq = ref_cd_irq();
        st      = ref_cd_inb(BASE + 7); /* clears INTRQ */
        ir      = ref_cd_inb(BASE + 2);
        if (st & BSY) {
            fail("busy with nothing pending");
            break;
        }
        if (!(st & DRQ))
            break;
        int n = ref_cd_inb(BASE + 4) | (ref_cd_inb(BASE + 5) << 8);
        if (verbose)
            printf("    DRQ block %d: irq %d status %02X reason %02X byte count %04X (%d)\n", r.drq_blocks, irq, st,
                   ir, n, n);
        if ((ir & 3) != 2) {
            fail("DRQ with reason %02X", ir);
            break;
        }
        for (int i = 0; i < n; i += 2) {
            uint16_t w = ref_cd_inw(BASE);
            if (r.len + i < max)
                buf[r.len + i] = w & 0xff;
            if (r.len + i + 1 < max)
                buf[r.len + i + 1] = w >> 8;
        }
        r.len += n;
        r.drq_blocks++;
    }
    r.status  = st;
    r.error   = ref_cd_inb(BASE + 1);
    r.ireason = ir;
    r.fired   = fired_total - fired0;
    show_timers = 0;
    return r;
}

static int check_good(const char *what, result_t r)
{
    if ((r.status & (BSY | DRQ | ERR)) || r.ireason != 3) {
        fail("%s: status %02X error %02X reason %02X (sense %X/%02X/%02X)", what, r.status, r.error, r.ireason,
             ref_cd_sense_key(), ref_cd_asc(), ref_cd_ascq());
        return 0;
    }
    return 1;
}

static void dump(const uint8_t *b, int n)
{
    for (int i = 0; i < n; i++)
        printf("%s%02X", (i % 16) ? " " : (i ? "\n      " : "      "), b[i]);
    printf("\n");
}

static void ident_string(const uint16_t *w, int first, int words, char *out)
{
    for (int i = 0; i < words; i++) {
        out[2 * i]     = w[first + i] >> 8;
        out[2 * i + 1] = w[first + i] & 0xff;
    }
    out[2 * words] = 0;
}

static void identify(const char *firmware)
{
    uint16_t w[256];
    char     model[41], fw[9];

    select_master();
    ref_cd_outb(BASE + 7, 0xa1);
    int fired = wait_drive();
    int irq = ref_cd_irq(), st = ref_cd_inb(BASE + 7);
    printf("IDENTIFY PACKET DEVICE: %d timer firings, irq %d, status %02X, reason %02X\n", fired, irq, st,
           ref_cd_inb(BASE + 2));
    if ((st & (BSY | DRQ | ERR)) != DRQ) {
        fail("IDENTIFY PACKET DEVICE: status %02X", st);
        return;
    }
    for (int i = 0; i < 256; i++)
        w[i] = ref_cd_inw(BASE);
    ident_string(w, 27, 20, model);
    ident_string(w, 23, 4, fw);
    printf("  word 0 %04X  49 %04X  53 %04X  62 %04X  63 %04X  64 %04X  71 %04X  72 %04X\n", w[0], w[49], w[53],
           w[62], w[63], w[64], w[71], w[72]);
    printf("  word 80 %04X  81 %04X  88 %04X  93 %04X  126 %04X\n", w[80], w[81], w[88], w[93], w[126]);
    printf("  model \"%s\"  firmware \"%s\"\n", model, fw);
    print_regs("after the data");
    if ((w[0] & 0xff00) != 0x8500)
        fail("IDENTIFY word 0 %04X is not an ATAPI CD-ROM", w[0]);
    if (!(w[49] & 0x0100))
        fail("IDENTIFY word 49 %04X: no DMA", w[49]);
    if (strncmp(model, "86B_CD00 ", 9) != 0)
        fail("IDENTIFY model \"%s\"", model);
    if (firmware != NULL && strncmp(fw, firmware, strlen(firmware)) != 0)
        fail("IDENTIFY firmware \"%s\", expected \"%s\"", fw, firmware);
}

static void srst(void)
{
    ref_cd_outb(DEVCTL, 0x0c);
    ref_cd_outb(DEVCTL, 0x08);
    int fired = 0;
    while (ref_cd_board_pending()) {
        printf("  board timer pending, %.1f us\n", ref_cd_board_delay());
        ref_cd_fire_board();
        fired++;
    }
    printf("SRST: %d board timer firings\n", fired);
    expect_signature("after SRST");
}

static void cdb_set(uint8_t *cdb, int n, ...)
{
    va_list ap;
    memset(cdb, 0, 12);
    va_start(ap, n);
    for (int i = 0; i < n; i++)
        cdb[i] = (uint8_t) va_arg(ap, int);
    va_end(ap);
}

static void sense_check(const char *what, int key, int asc)
{
    uint8_t  cdb[12], b[18];
    result_t r;

    cdb_set(cdb, 5, 0x03, 0, 0, 0, 18);
    r = packet_pio(cdb, 18, b, sizeof(b), 0);
    printf("  REQUEST SENSE: %d bytes, key %X ASC %02X ASCQ %02X\n", r.len, b[2] & 15, b[12], b[13]);
    if (check_good("REQUEST SENSE", r) && ((b[2] & 15) != key || b[12] != asc))
        fail("%s: sense %X/%02X, expected %X/%02X", what, b[2] & 15, b[12], key, asc);
}

/* TEST UNIT READY; expect key 0 for good. */
static void tur(const char *what, int key, int asc)
{
    uint8_t  cdb[12];
    result_t r;

    cdb_set(cdb, 1, 0x00);
    r = packet_pio(cdb, 0, NULL, 0, 0);
    printf("TEST UNIT READY (%s): status %02X error %02X reason %02X, %d timer firings\n", what, r.status, r.error,
           r.ireason, r.fired);
    if (key < 0)
        return;
    if (key == 0) {
        check_good("TEST UNIT READY", r);
        return;
    }
    if (!(r.status & ERR) || (r.error >> 4) != key)
        fail("TEST UNIT READY (%s): error %02X, expected sense key %X", what, r.error, key);
    sense_check(what, key, asc);
}

static void inquiry(const char *vendor, const char *revision)
{
    uint8_t  cdb[12], b[96];
    result_t r;

    cdb_set(cdb, 5, 0x12, 0, 0, 0, 96);
    r = packet_pio(cdb, 0xfffe, b, sizeof(b), 0);
    printf("INQUIRY: %d bytes in %d DRQ blocks, %d timer firings, type %02X rmb %02X version %02X format %02X "
           "additional %d\n", r.len, r.drq_blocks, r.fired, b[0], b[1], b[2], b[3], b[4]);
    printf("  \"%.8s\" \"%.16s\" \"%.4s\"\n", b + 8, b + 16, b + 32);
    if (check_good("INQUIRY", r) && (b[0] & 0x1f) != 5)
        fail("INQUIRY: device type %02X", b[0]);
    if (strncmp((char *) b + 8, vendor, strlen(vendor)) != 0 || strncmp((char *) b + 32, revision, strlen(revision)) != 0)
        fail("INQUIRY: vendor/revision \"%.8s\"/\"%.4s\", expected \"%s\"/\"%s\"", b + 8, b + 32, vendor, revision);
}

static void read_capacity(uint32_t sectors)
{
    uint8_t  cdb[12], b[8];
    result_t r;

    cdb_set(cdb, 1, 0x25);
    r = packet_pio(cdb, 8, b, sizeof(b), 0);
    uint32_t last = (uint32_t) b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3];
    uint32_t bl   = (uint32_t) b[4] << 24 | b[5] << 16 | b[6] << 8 | b[7];
    /* 86Box v6.0 takes the lead-out's absolute frame (LBA + 150) minus one
     * as the capacity, so it reports 149 blocks more than the disc has
     * (fixed in 86Box after v6.0). */
    printf("READ CAPACITY: last LBA %u, block length %u (the disc's last LBA is %u)\n", last, bl, sectors - 1);
    if (check_good("READ CAPACITY", r) && (last != sectors - 1 + 149 || bl != 2048))
        fail("READ CAPACITY: %u/%u, expected 86Box v6.0's %u/2048", last, bl, sectors - 1 + 149);
}

typedef struct {
    int      tracks;
    uint8_t  ctrl[100];
    uint32_t start[100];
} toc_t;

static toc_t read_toc(int msf)
{
    uint8_t  cdb[12], b[804];
    result_t r;
    toc_t    t = { 0 };

    cdb_set(cdb, 9, 0x43, msf ? 2 : 0, 0, 0, 0, 0, 0, sizeof(b) >> 8, sizeof(b) & 0xff);
    r = packet_pio(cdb, 0xfffe, b, sizeof(b), 0);
    int len = (b[0] << 8 | b[1]) + 2;
    printf("READ TOC format 0 %s: %d bytes, %d timer firings, TOC length %d, tracks %d-%d\n", msf ? "MSF" : "LBA",
           r.len, r.fired, len, b[2], b[3]);
    check_good("READ TOC", r);
    for (int i = 4; i + 8 <= len && i + 8 <= r.len; i += 8) {
        uint8_t *d = b + i;
        if (msf) {
            printf("  track %02X  adr/ctl %02X  %02u:%02u:%02u\n", d[2], d[1], d[5], d[6], d[7]);
            t.start[t.tracks] = (d[5] * 60 + d[6]) * 75 + d[7] - 150;
        } else {
            t.start[t.tracks] = (uint32_t) d[4] << 24 | d[5] << 16 | d[6] << 8 | d[7];
            printf("  track %02X  adr/ctl %02X  LBA %u\n", d[2], d[1], t.start[t.tracks]);
        }
        t.ctrl[t.tracks++] = d[1];
    }
    return t;
}

static void mode_sense_2a(void)
{
    uint8_t  cdb[12], b[64];
    result_t r;

    cdb_set(cdb, 9, 0x5a, 0, 0x2a, 0, 0, 0, 0, 0, sizeof(b));
    r = packet_pio(cdb, 0xfffe, b, sizeof(b), 0);
    printf("MODE SENSE(10) page 2Ah: %d bytes (mode data length %d, medium type %02X)\n", r.len,
           (b[0] << 8 | b[1]) + 2, b[2]);
    if (check_good("MODE SENSE", r)) {
        dump(b, r.len < (int) sizeof(b) ? r.len : (int) sizeof(b));
        if ((b[8] & 0x3f) != 0x2a)
            fail("MODE SENSE: page %02X", b[8]);
    }
}

static void check_sectors(const char *what, const uint8_t *buf, uint32_t lba, int n, int iso)
{
    uint8_t want[2048];
    for (int s = 0; s < n; s++) {
        user_data(lba + s, iso ? ISO_SECTORS : BIN_SECTORS, want);
        if (memcmp(buf + s * 2048, want, 2048) != 0) {
            fail("%s: sector %u differs", what, lba + s);
            return;
        }
    }
    printf("  data of LBA %u-%u matches\n", lba, lba + n - 1);
}

static void read10_pio(uint32_t lba, int n, uint16_t bc, int iso)
{
    uint8_t  cdb[12];
    uint8_t *buf = calloc(n, 2048);
    result_t r;

    cdb_set(cdb, 9, 0x28, 0, lba >> 24, lba >> 16, lba >> 8, lba, 0, n >> 8, n);
    printf("READ(10) LBA %u, %d sectors, PIO, byte count limit %04X:\n", lba, n, bc);
    r = packet_pio(cdb, bc, buf, n * 2048, 1);
    printf("  end: status %02X reason %02X, %d bytes in %d DRQ blocks, %d timer firings\n", r.status, r.ireason,
           r.len, r.drq_blocks, r.fired);
    if (check_good("READ(10)", r)) {
        if (r.len != n * 2048)
            fail("READ(10): %d bytes", r.len);
        else
            check_sectors("READ(10)", buf, lba, n, iso);
    }
    free(buf);
}

static uint8_t memory[256 * 1024];

static void read10_dma(uint32_t lba, int n, int iso)
{
    uint8_t  cdb[12];
    uint32_t prd = 0x1000, a1 = 0x10000, a2 = 0x20000;
    uint32_t l1 = 3 * 2048, l2 = (n - 3) * 2048;

    memset(memory, 0xcc, sizeof(memory));
    ref_cd_memory(memory, sizeof(memory) / 1024);
    /* Two PRD entries: 3 sectors, then the rest (EOT). */
    uint32_t e[4] = { a1, l1, a2, l2 | 0x80000000u };
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++)
            memory[prd + 4 * i + k] = (uint8_t) (e[i] >> (8 * k));
    for (int k = 0; k < 4; k++)
        ref_cd_bm_outb(8 + 4 + k, (uint8_t) (prd >> (8 * k)));
    ref_cd_bm_outb(8 + 2, 0x06); /* clear interrupt and error */

    printf("READ(10) LBA %u, %d sectors, bus master DMA (PRD %u + %u bytes):\n", lba, n, l1, l2);
    select_master();
    ref_cd_outb(BASE + 1, 0x01); /* DMA */
    ref_cd_outb(BASE + 4, 0x00);
    ref_cd_outb(BASE + 5, 0x00);
    ref_cd_outb(BASE + 7, 0xa0);
    wait_drive();
    cdb_set(cdb, 9, 0x28, 0, lba >> 24, lba >> 16, lba >> 8, lba, 0, n >> 8, n);
    for (int i = 0; i < 12; i += 2)
        ref_cd_outw(BASE, cdb[i] | (cdb[i + 1] << 8));
    printf("  after the packet: status %02X, timer pending %d (%.1f us)\n", ref_cd_status(),
           ref_cd_device_pending(), ref_cd_device_delay());
    ref_cd_bm_outb(8 + 0, 0x09); /* start, write to memory */

    int fired = 0;
    while (ref_cd_device_pending()) {
        double d = ref_cd_device_delay();
        ref_cd_fire_device();
        fired++;
        printf("    firing %d (%.1f us): status %02X bm status %02X irq %d\n", fired, d, ref_cd_status(),
               ref_cd_bm_inb(8 + 2), ref_cd_irq());
        if (fired > 1000) {
            fail("DMA does not finish");
            break;
        }
    }
    int bm = ref_cd_bm_inb(8 + 2), irq = ref_cd_irq();
    int st = ref_cd_inb(BASE + 7), ir = ref_cd_inb(BASE + 2);
    ref_cd_bm_outb(8 + 0, 0x00);
    ref_cd_bm_outb(8 + 2, 0x04);
    printf("  end: %d timer firings, bm status %02X, irq %d, status %02X, reason %02X, bm active now %d\n", fired,
           bm, irq, st, ir, ref_cd_bm_active());
    if ((st & (BSY | DRQ | ERR)) || ir != 3 || !(bm & 4) || (bm & 3) || !irq)
        fail("DMA end state");
    uint8_t *buf = malloc(n * 2048);
    memcpy(buf, memory + a1, l1);
    memcpy(buf + l1, memory + a2, l2);
    check_sectors("DMA READ(10)", buf, lba, n, iso);
    free(buf);
    if (memory[a1 + l1] != 0xcc || memory[a2 + l2] != 0xcc)
        fail("DMA wrote past the PRD regions");
}

/* READ CD of one sector, all bytes (2352). */
static void read_cd_raw(uint32_t lba, int type, const char *what)
{
    uint8_t  cdb[12], b[2352], want[2352];
    result_t r;

    cdb_set(cdb, 10, 0xbe, type << 2, lba >> 24, lba >> 16, lba >> 8, lba, 0, 0, 1, 0xf8);
    r = packet_pio(cdb, 0xfffe, b, sizeof(b), 1);
    printf("READ CD LBA %u (%s, 2352 bytes): %d bytes, status %02X reason %02X\n", lba, what, r.len, r.status,
           r.ireason);
    if (!check_good("READ CD", r))
        return;
    raw_sector(lba, want);
    if (r.len != 2352 || memcmp(b, want, 2352) != 0)
        fail("READ CD LBA %u: data differs", lba);
    else
        printf("  raw sector matches the image\n");
}

static void play_audio(void)
{
    uint8_t  cdb[12];
    result_t r;
    int16_t  pcm[588 * 2 * 3];
    uint8_t  want[2352];
    uint32_t lba = AUDIO3_START;

    cdb_set(cdb, 9, 0x45, 0, lba >> 24, lba >> 16, lba >> 8, lba, 0, 0, 3);
    r = packet_pio(cdb, 0, NULL, 0, 0);
    printf("PLAY AUDIO(10) LBA %u, 3 sectors: status %02X, media status %d\n", lba, r.status, ref_cd_media_status());
    if (!check_good("PLAY AUDIO", r))
        return;
    int playing = ref_cd_audio(pcm, 588 * 3);
    int bad     = -1;
    for (int s = 0; s < 3 && bad < 0; s++) {
        for (unsigned i = 0; i < 2352; i++)
            want[i] = audio_byte(lba + s, i);
        if (memcmp((uint8_t *) pcm + s * 2352, want, 2352) != 0)
            bad = s;
    }
    printf("  ref_cd_audio: returned %d, first samples %d %d %d %d\n", playing, pcm[0], pcm[1], pcm[2], pcm[3]);
    if (bad >= 0)
        fail("audio of sector %u differs from the image", lba + bad);
    else
        printf("  3 sectors of audio match the image\n");
    int more = ref_cd_audio(pcm, 588);
    printf("  after the end: returned %d, media status %d\n", more, ref_cd_media_status());
}

static void run(const char *name, const char *path, uint32_t sectors, int iso)
{
    printf("\n==== %s: %s ====\n", name, path);

    if (ref_cd_init(path) != 0)
        fail("86Box could not open %s", path);
    expect_signature("after power-on");
    tur("at power-on", -1, 0);

    printf("-- empty drive, then the medium inserted --\n");
    ref_cd_eject();
    srst();
    identify("3.50");
    tur("empty", 2, 0x3a);
    if (ref_cd_insert(path) != 0)
        fail("86Box could not open %s", path);
    tur("after insert", 6, 0x28);
    tur("again", 0, 0);

    inquiry("86Box", "3.50");
    read_capacity(sectors);
    toc_t t = read_toc(0);
    toc_t m = read_toc(1);
    int   want = iso ? 2 : 4; /* tracks plus the lead-out */
    if (t.tracks != want || m.tracks != want)
        fail("READ TOC: %d/%d entries, expected %d", t.tracks, m.tracks, want);
    else {
        for (int i = 0; i < t.tracks; i++)
            if (t.start[i] != m.start[i])
                fail("READ TOC: LBA %u and MSF %u disagree", t.start[i], m.start[i]);
        if (t.start[t.tracks - 1] != sectors)
            fail("READ TOC: lead-out at %u", t.start[t.tracks - 1]);
        if (!iso && (t.start[1] != AUDIO2_START || t.start[2] != AUDIO3_START || (t.ctrl[1] & 4) || !(t.ctrl[0] & 4)))
            fail("READ TOC: tracks are wrong");
    }
    mode_sense_2a();
    read10_pio(14, 3, 0x0800, iso);
    read10_pio(500, 3, 0xfffe, iso);
    read10_dma(700, 4, iso);
    if (!iso) {
        read_cd_raw(5, 2, "Mode 1 data");
        read_cd_raw(AUDIO2_START + 7, 1, "CD-DA");
        play_audio();
    }
}

int main(void)
{
    char tmpl[] = "/tmp/cd_ref_smoke.XXXXXX";
    char iso[1100], cue[1100], cmd[1200];

    const char *dir = mkdtemp(tmpl);
    if (dir == NULL) {
        perror("mkdtemp");
        return 2;
    }
    edc_ecc_init();
    write_images(dir, iso, cue);

    ref_cd_set_identity(NULL, NULL);
    run("ISO", iso, ISO_SECTORS, 1);
    run("BIN/CUE", cue, BIN_SECTORS, 0);

    printf("\n==== empty drive with another identity ====\n");
    if (ref_cd_init(NULL) != 0)
        fail("ref_cd_init(NULL)");
    ref_cd_set_identity("FP-486", "0.42");
    expect_signature("after power-on");
    identify("0.42");
    inquiry("FP-486", "0.42");
    tur("empty", 2, 0x3a);
    ref_cd_set_identity("86Box", "3.50");

    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", dir);
    if (system(cmd) != 0)
        fprintf(stderr, "could not remove %s\n", dir);

    printf("\n%s: %d failure%s\n", failures ? "FAILED" : "PASSED", failures, failures == 1 ? "" : "s");
    return failures ? 1 : 0;
}
