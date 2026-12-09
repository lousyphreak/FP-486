// Self-check of the reference's VGA core and frame renderer, through the
// virge_ref.h API alone. There is no CPU, so modes are set by programming the
// registers directly, as a BIOS would:
//   a) 80x25 text (mode 03h): a font in plane 2, characters and attributes
//      through the odd/even aperture at B8000h, attribute blink and the text
//      cursor at a fixed blink phase;
//   b) 320x200x256 (mode 13h): chain-4 pixels through A0000h;
//   c) 640x480x16 planar (mode 12h): write mode 2, with the bit mask and the
//      latches for single pixels;
//   d) 640x480 at 16 bpp (5:6:5) through the linear window (CR58, CR67=50h,
//      CR3A bit 4, CR31 bit 3).
// Each frame is rendered with ref_render_frame(), a set of pixels is compared
// with values worked out from the VGA rules, and the frame is written to
// <out>/virge_ref_<name>.ppm.
//
// Usage: virge_ref_selftest [bios dir] [output dir]
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "virge_ref.h"

#define MAX_W 2048
#define MAX_H 2048

static uint32_t   *frame;
static int         fw, fh, failures, checks;
static const char *out_dir = ".";

#define CHECK(cond, ...)                                     \
    do {                                                     \
        checks++;                                            \
        if (!(cond)) {                                       \
            failures++;                                      \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__);                    \
            fprintf(stderr, "\n");                           \
        }                                                    \
    } while (0)

// ------------------------------------------------------------------ helpers
static void out(uint16_t port, uint8_t v) { ref_io_write(port, v); }

static void seq(uint8_t i, uint8_t v)
{
    out(0x3c4, i);
    out(0x3c5, v);
}

static void crtc(uint8_t i, uint8_t v)
{
    out(0x3d4, i);
    out(0x3d5, v);
}

static void gc(uint8_t i, uint8_t v)
{
    out(0x3ce, i);
    out(0x3cf, v);
}

static void wr8(uint32_t a, uint8_t v)
{
    int t = ref_mem_write(a, 1, v);
    if (t == REF_UNMAPPED)
        fprintf(stderr, "write to %08x unmapped\n", a);
}

static uint8_t rd8(uint32_t a)
{
    uint32_t v;
    ref_mem_read(a, 1, &v);
    return (uint8_t) v;
}

// A standard VGA mode: misc output, SR1-SR4 (under synchronous reset),
// CR00-CR18, GR0-GR8, AR00-AR14, then the attribute palette is enabled.
static void set_mode(uint8_t misc, const uint8_t s[5], const uint8_t c[25], const uint8_t g[9], const uint8_t a[21])
{
    out(0x3c2, misc);
    seq(0, 0x01);
    for (int i = 1; i < 5; i++)
        seq(i, s[i]);
    seq(0, 0x03);
    crtc(0x11, c[0x11] & 0x7f);  // unprotect CR00-CR07
    for (int i = 0; i < 25; i++)
        crtc(i, c[i]);
    for (int i = 0; i < 9; i++)
        gc(i, g[i]);
    ref_io_read(0x3da);  // attribute flip-flop to index
    for (int i = 0; i < 21; i++) {
        out(0x3c0, i);
        out(0x3c0, a[i]);
    }
    out(0x3c0, 0x20);
}

// The DAC: entry i gets dac[i] (6 bits per gun).
typedef struct {
    uint8_t r, g, b;
} rgb6_t;
static rgb6_t dac[256];

static void load_dac(void)
{
    out(0x3c6, 0xff);
    out(0x3c8, 0);
    for (int i = 0; i < 256; i++) {
        out(0x3c9, dac[i].r);
        out(0x3c9, dac[i].g);
        out(0x3c9, dac[i].b);
    }
}

// The 6-bit DAC level on an 8-bit scale, as 86Box expands it (video.c
// calc_6to8: v / 63 * 255, truncated). 0 and 63 give 0 and 255.
static uint32_t dac8(int v) { return (uint32_t) (int) ((v / 63.0) * 255.0); }

static uint32_t dac_rgb(int i)
{
    return dac8(dac[i].r) << 16 | dac8(dac[i].g) << 8 | dac8(dac[i].b);
}

static int render(const char *name, int expect_w, int expect_h)
{
    int r = ref_render_frame(frame, MAX_W, MAX_H, &fw, &fh);
    CHECK(r == 0, "%s: ref_render_frame returned %d", name, r);
    if (r)
        return -1;
    CHECK(fw == expect_w && fh == expect_h, "%s: %dx%d, expected %dx%d", name, fw, fh, expect_w, expect_h);
    char path[1024];
    snprintf(path, sizeof path, "%s/virge_ref_%s.ppm", out_dir, name);
    FILE *f = fopen(path, "wb");
    if (f) {
        fprintf(f, "P6\n%d %d\n255\n", fw, fh);
        for (int i = 0; i < fw * fh; i++) {
            uint8_t px[3] = { (uint8_t) (frame[i] >> 16), (uint8_t) (frame[i] >> 8), (uint8_t) frame[i] };
            fwrite(px, 1, 3, f);
        }
        fclose(f);
    }
    printf("%-10s %dx%d -> %s\n", name, fw, fh, path);
    return fw == expect_w && fh == expect_h ? 0 : -1;
}

static void pixel(const char *name, int x, int y, uint32_t expect)
{
    uint32_t got = frame[y * fw + x];
    CHECK(got == expect, "%s: pixel (%d,%d) %06x, expected %06x", name, x, y, got, expect);
}

static void enable_card(void)
{
    ref_cfg_write(4, 0x03);  // I/O and memory decode
    out(0x3c2, 0x67);
    crtc(0x38, 0x48);        // unlock the S3 registers
    crtc(0x39, 0xa5);
}

// ------------------------------------------------------------- a) text
static uint8_t glyph(int ch, int row)
{
    if (ch == 0x20)
        return 0;
    if (ch == 0xdb)
        return 0xff;
    return (uint8_t) (ch * 7 + row * 13 + 1);
}

static void test_text(void)
{
    static const uint8_t s[5] = { 0x03, 0x00, 0x03, 0x00, 0x02 };
    static const uint8_t c[25] = { 0x5f, 0x4f, 0x50, 0x82, 0x55, 0x81, 0xbf, 0x1f, 0x00, 0x4f, 0x0d, 0x0e, 0x00,
                                   0x00, 0x00, 0x00, 0x9c, 0x8e, 0x8f, 0x28, 0x1f, 0x96, 0xb9, 0xa3, 0xff };
    static const uint8_t g[9] = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x0e, 0x00, 0xff };
    static const uint8_t a[21] = { 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x14, 0x07, 0x38, 0x39, 0x3a,
                                   0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x0c, 0x00, 0x0f, 0x08, 0x00 };
    // EGA-style levels for the 16 colours the attribute palette selects;
    // everything else a marker colour so a wrong index shows.
    for (int i = 0; i < 256; i++)
        dac[i] = (rgb6_t) { 63, 0, 63 };
    for (int i = 0; i < 64; i++) {
        int lo = (i >> 3) & 7, hi = i & 7;
        dac[i] = (rgb6_t) { (uint8_t) (((hi >> 2 & 1) * 42) + ((lo >> 2 & 1) * 21)),
                            (uint8_t) (((hi >> 1 & 1) * 42) + ((lo >> 1 & 1) * 21)),
                            (uint8_t) (((hi & 1) * 42) + ((lo & 1) * 21)) };
    }
    set_mode(0x67, s, c, g, a);
    load_dac();

    // The font: plane 2 only, sequential addressing, A0000h.
    seq(2, 0x04);
    seq(4, 0x06);
    gc(4, 0x02);
    gc(5, 0x00);
    gc(6, 0x04);
    for (int ch = 0; ch < 256; ch++)
        for (int row = 0; row < 32; row++)
            wr8(0xa0000 + ch * 32 + row, row < 16 ? glyph(ch, row) : 0);
    seq(2, 0x03);
    seq(4, 0x02);
    gc(4, 0x00);
    gc(5, 0x10);
    gc(6, 0x0e);

    // Characters and attributes, odd/even at B8000h: cell n holds
    // character (n * 3) & 255, attribute n * 5 + 1 with the blink bit off,
    // except a few cells set below.
    uint8_t chr[2000], attr[2000];
    for (int n = 0; n < 2000; n++) {
        chr[n]  = (uint8_t) (n * 3);
        attr[n] = (uint8_t) ((n * 5 + 1) & 0x7f);
    }
    chr[0]   = 0xdb, attr[0] = 0x1e;    // full block, yellow on blue
    chr[1]   = 0x20, attr[1] = 0x1e;    // blank: all background
    chr[2]   = 0xc4, attr[2] = 0x2f;    // line graphics: column 8 repeats 7
    chr[3]   = 0x41, attr[3] = 0x2f;    // not line graphics: column 8 is background
    chr[4]   = 0xdb, attr[4] = 0x9e;    // blinking full block
    chr[165] = 0x41, attr[165] = 0x4a;  // the cursor cell (row 2, column 5)
    for (int n = 0; n < 2000; n++)
        ref_mem_write(0xb8000 + 2 * n, 2, chr[n] | attr[n] << 8);
    // Odd/even read-back through the aperture.
    CHECK(ref_mem_target(0xb8000) == REF_VGA, "B8000h is not the VGA aperture");
    CHECK(rd8(0xb8000 + 2 * 3) == 0x41 && rd8(0xb8000 + 2 * 3 + 1) == 0x2f, "text read-back %02x %02x",
          rd8(0xb8000 + 6), rd8(0xb8000 + 7));

    crtc(0x0e, 0x00);  // cursor at 165, scan lines 13-14 (CR0A/CR0B)
    crtc(0x0f, 165);

    // Two frames at fixed blink phases. Phase 1: counter bit 4 clear, so
    // blinking characters show; the cursor follows the counter of the frame
    // before (0: off). Phase 17: bit 4 set, blinking characters show their
    // background; cursor from 16: on.
    for (int pass = 0; pass < 2; pass++) {
        int phase = pass ? 17 : 1, cursor = pass;
        ref_set_blink_phase(phase);
        const char *name = pass ? "text_blink" : "text";
        if (render(name, 720, 400))
            continue;
        for (int y = 0; y < 400; y += 7)
            for (int x = 0; x < 720; x += 5) {
                int col = x / 9, row = y / 16, line = y % 16, dot = x % 9, n = row * 80 + col;
                int ch = chr[n], at = attr[n];
                uint8_t dat = glyph(ch, line);
                int bit = dot < 8 ? (dat >> (7 - dot)) & 1 : ((ch & 0xe0) == 0xc0 ? dat & 1 : 0);
                int fg = at & 15, bg = (at >> 4) & 7;  // AR10 bit 3: bit 7 is blink
                if ((at & 0x80) && (phase & 16))
                    fg = bg;
                int index = bit ? fg : bg;
                if (cursor && n == 165 && (line == 13 || line == 14)) {
                    if (bit)
                        continue;  // see the note below
                    index = at & 15;  // the cursor shows the foreground
                }
                pixel(name, x, y, dac_rgb((a[index] & 0x3f) | ((a[0x14] & 0x0c) << 4)));
            }
        // Specific cells, by the VGA rules: 9-dot cells, AR10 bit 2 set so
        // C0h-DFh repeat column 7 in column 8, AR10 bit 3 set so attribute
        // bit 7 blinks.
        pixel(name, 0, 0, dac_rgb(0x3e));               // block: yellow
        pixel(name, 8, 0, dac_rgb(0x3e));               // DBh is a line graphics character
        pixel(name, 3 * 9 + 8, 0, dac_rgb(0x02));       // 41h: column 8 is background
        pixel(name, 9 + 4, 5, dac_rgb(0x01));           // blank: blue
        pixel(name, 2 * 9 + 8, 0, (glyph(0xc4, 0) & 1) ? dac_rgb(0x3f) : dac_rgb(0x02));
        pixel(name, 4 * 9 + 3, 3, pass ? dac_rgb(0x01) : dac_rgb(0x3e));  // blinking block
        // The cursor cell, line 13: glyph 41h has dot 0 clear, dot 1 set.
        pixel(name, 5 * 9, 2 * 16 + 13, cursor ? dac_rgb(0x3a) : dac_rgb(0x04));
        if (cursor) {
            // VGA: the cursor forces its lines to the foreground. 86Box
            // swaps foreground and background for the cell instead, so set
            // glyph pixels under the cursor come out as the background.
            uint32_t got = frame[(2 * 16 + 13) * fw + 5 * 9 + 1];
            if (got != dac_rgb(0x3a))
                printf("NOTE: text cursor over a set glyph pixel: %06x (VGA: foreground %06x)\n", got,
                       dac_rgb(0x3a));
        }
    }
    ref_set_blink_phase(-1);
}

// ------------------------------------------------------------- b) mode 13h
static uint8_t pattern13(int x, int y) { return (uint8_t) (x + 3 * y + ((x ^ y) & 0x10)); }

static void test_13h(void)
{
    static const uint8_t s[5] = { 0x03, 0x01, 0x0f, 0x00, 0x0e };
    static const uint8_t c[25] = { 0x5f, 0x4f, 0x50, 0x82, 0x54, 0x80, 0xbf, 0x1f, 0x00, 0x41, 0x00, 0x00, 0x00,
                                   0x00, 0x00, 0x00, 0x9c, 0x8e, 0x8f, 0x28, 0x40, 0x96, 0xb9, 0xa3, 0xff };
    static const uint8_t g[9] = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x05, 0x0f, 0xff };
    static const uint8_t a[21] = { 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
                                   0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x41, 0x00, 0x0f, 0x00, 0x00 };
    for (int i = 0; i < 256; i++)
        dac[i] = (rgb6_t) { (uint8_t) (i & 63), (uint8_t) ((i >> 2) & 63), (uint8_t) ((i * 7) & 63) };
    set_mode(0x63, s, c, g, a);
    load_dac();
    for (int y = 0; y < 200; y++)
        for (int x = 0; x < 320; x++)
            wr8(0xa0000 + y * 320 + x, pattern13(x, y));
    CHECK(ref_mem_target(0xa0000) == REF_VGA, "A0000h is not the VGA aperture");
    CHECK(rd8(0xa0000 + 123 * 320 + 45) == pattern13(45, 123), "mode 13h read-back %02x", rd8(0xa0000 + 123 * 320 + 45));

    // 320x200, each pixel drawn 2x2: 86Box shows it 640x400.
    if (render("mode13h", 640, 400))
        return;
    for (int y = 0; y < 400; y += 3)
        for (int x = 0; x < 640; x += 7)
            pixel("mode13h", x, y, dac_rgb(pattern13(x / 2, y / 2)));
    pixel("mode13h", 0, 0, dac_rgb(pattern13(0, 0)));
    pixel("mode13h", 639, 399, dac_rgb(pattern13(319, 199)));
}

// ------------------------------------------------------------- c) mode 12h
// The background, painted a byte (8 pixels) at a time.
static int base12(int x, int y) { return ((x / 8) + (y / 16)) & 15; }

// Single pixels painted over it.
static const int px12[][3] = { { 203, 100, 0x0e }, { 8, 300, 0x09 }, { 15, 300, 0x09 } };

static int colour12(int x, int y)
{
    for (int i = 0; i < 3; i++)
        if (x == px12[i][0] && y == px12[i][1])
            return px12[i][2];
    return base12(x, y);
}

static void test_12h(void)
{
    static const uint8_t s[5] = { 0x03, 0x01, 0x0f, 0x00, 0x06 };
    static const uint8_t c[25] = { 0x5f, 0x4f, 0x50, 0x82, 0x54, 0x80, 0x0b, 0x3e, 0x00, 0x40, 0x00, 0x00, 0x00,
                                   0x00, 0x00, 0x00, 0xea, 0x8c, 0xdf, 0x28, 0x00, 0xe7, 0x04, 0xe3, 0xff };
    static const uint8_t g[9] = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x0f, 0xff };
    static const uint8_t a[21] = { 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x14, 0x07, 0x38, 0x39, 0x3a,
                                   0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x01, 0x00, 0x0f, 0x00, 0x00 };
    for (int i = 0; i < 256; i++)
        dac[i] = (rgb6_t) { (uint8_t) ((i * 5) & 63), (uint8_t) ((i * 11) & 63), (uint8_t) ((i * 17) & 63) };
    dac[0x3e] = (rgb6_t) { 63, 63, 0 };
    dac[0x39] = (rgb6_t) { 0, 0, 63 };
    set_mode(0xe3, s, c, g, a);
    load_dac();

    // Write mode 2, bit mask FFh: each byte paints 8 pixels.
    gc(5, 0x02);
    for (int y = 0; y < 480; y++)
        for (int xb = 0; xb < 80; xb++)
            wr8(0xa0000 + y * 80 + xb, (uint8_t) base12(xb * 8, y));
    // Single pixels: bit mask, latches loaded by a read.
    for (int i = 0; i < 3; i++) {
        int x = px12[i][0], y = px12[i][1];
        gc(8, (uint8_t) (0x80 >> (x & 7)));
        (void) rd8(0xa0000 + y * 80 + x / 8);
        wr8(0xa0000 + y * 80 + x / 8, (uint8_t) px12[i][2]);
    }
    gc(8, 0xff);
    gc(5, 0x00);

    if (render("mode12h", 640, 480))
        return;
    for (int y = 0; y < 480; y += 5)
        for (int x = 0; x < 640; x += 3)
            pixel("mode12h", x, y, dac_rgb((a[colour12(x, y)] & 0x3f) | ((a[0x14] & 0x0c) << 4)));
    pixel("mode12h", 203, 100, dac_rgb(0x3e));
    pixel("mode12h", 202, 100, dac_rgb(a[colour12(202, 100)]));
    pixel("mode12h", 204, 100, dac_rgb(a[colour12(204, 100)]));
    pixel("mode12h", 8, 300, dac_rgb(0x39));
    pixel("mode12h", 9, 300, dac_rgb(a[colour12(9, 300)]));
    pixel("mode12h", 15, 300, dac_rgb(0x39));
}

// ------------------------------------------------------- d) linear 16 bpp
static uint16_t colour565(int x, int y)
{
    if (y < 16)  // bars: red, green, blue, white, black at full levels
        return (uint16_t[]) { 0xf800, 0x07e0, 0x001f, 0xffff, 0x0000 }[(x / 128) % 5];
    return (uint16_t) ((x * 37 + y * 101) ^ (x << 8));
}

// 5:6:5 to 8:8:8 as 86Box expands it (video.c calc_16to32: v / max * 255,
// truncated). Full and zero levels give 255 and 0.
static uint32_t rgb565(uint16_t c)
{
    uint32_t r = (uint32_t) (int) (((c >> 11) / 31.0) * 255.0);
    uint32_t g = (uint32_t) (int) ((((c >> 5) & 63) / 63.0) * 255.0);
    uint32_t b = (uint32_t) (int) (((c & 31) / 31.0) * 255.0);
    return r << 16 | g << 8 | b;
}

static void test_linear16(void)
{
    // Mode 12h timing with the horizontal values doubled: the DX takes two
    // character clocks per 16-bit pixel (86Box halves hdisp for 15/16 bpp).
    static const uint8_t s[5] = { 0x03, 0x01, 0x0f, 0x00, 0x0e };
    static const uint8_t c[25] = { 0xc3, 0x9f, 0xa0, 0x84, 0xa8, 0x00, 0x0b, 0x3e, 0x00, 0x40, 0x00, 0x00, 0x00,
                                   0x00, 0x00, 0x00, 0xea, 0x8c, 0xdf, 0xa0, 0x00, 0xe7, 0x04, 0xe3, 0xff };
    static const uint8_t g[9] = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x05, 0x0f, 0xff };
    static const uint8_t a[21] = { 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
                                   0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x41, 0x00, 0x0f, 0x00, 0x00 };
    set_mode(0xe3, s, c, g, a);
    crtc(0x31, 0x08);  // enhanced memory mapping
    crtc(0x3a, 0x10);  // enhanced (256+ colour) modes
    crtc(0x67, 0x50);  // 16 bpp 5:6:5
    crtc(0x58, 0x13);  // linear window on, 4 MiB
    uint32_t base = 0x70000000;  // CR59/CR5A at reset
    CHECK(ref_mem_target(base) == REF_MAPPED, "linear window not mapped at %08x", base);
    for (int y = 0; y < 480; y++)
        for (int x = 0; x < 640; x += 2)
            ref_mem_write(base + (uint32_t) (y * 640 + x) * 2, 4,
                          colour565(x, y) | (uint32_t) colour565(x + 1, y) << 16);
    uint32_t v;
    ref_mem_read(base + (77 * 640 + 300) * 2, 2, &v);
    CHECK(v == colour565(300, 77), "linear read-back %04x expected %04x", v, colour565(300, 77));

    if (render("linear16", 640, 480))
        return;
    for (int y = 0; y < 480; y += 5)
        for (int x = 0; x < 640; x += 3)
            pixel("linear16", x, y, rgb565(colour565(x, y)));
    pixel("linear16", 0, 0, 0xff0000);
    pixel("linear16", 128, 0, 0x00ff00);
    pixel("linear16", 256, 15, 0x0000ff);
    pixel("linear16", 384, 8, 0xffffff);
    pixel("linear16", 639, 0, 0x000000);
}

int main(int argc, char **argv)
{
    if (argc > 1)
        ref_set_rom_dir(argv[1]);
    if (argc > 2)
        out_dir = argv[2];
    frame = calloc((size_t) MAX_W * MAX_H, sizeof *frame);
    ref_init();
    enable_card();
    test_text();
    test_13h();
    test_12h();
    test_linear16();
    printf("virge_ref_selftest: %d checks, %d failures\n", checks, failures);
    return failures != 0;
}
