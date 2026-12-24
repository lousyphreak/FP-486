/* Tests the ViRGE's command DMA on the board: a ring in DOS memory, filled by
 * a 486 with its caches on, must do what the same register writes do.
 *
 *   DMATEST [rounds]
 *
 * make dmatest (Open Watcom) */
#include <conio.h>
#include <i86.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;

static volatile u8 *mmio;
static u8 *vram;
u32 whole(u32 v);               /* the register gets the finished value only */
#pragma aux whole = "" parm [eax] value [eax] modify exact [];
#define REG(o) (*(volatile u32 *)(mmio + (o)))
#define WRITE(o, v) (REG(o) = whole(v))

/* The test stays in the graphics mode, where video memory is linear, and
 * prints at the end. */
static char report[8000];
static int report_length, errors;
#define SAY report_length += sprintf
#define OUT report + report_length

static void fail(const char *what, u32 at, u32 got, u32 want)
{
    if (errors++ < 12) SAY(OUT, "  FAIL %s at %x: %08x, expected %08x\n", what, at, got, want);
}

/* ---- The machine ---- */

static void timer_start(void) { outp(0x43, 0x34); outp(0x40, 0); outp(0x40, 0); }
static u32 counts(void)
{
    static u32 high; static u16 last;
    u16 now;
    _disable();
    outp(0x43, 0);
    now = inp(0x40); now |= inp(0x40) << 8;
    _enable();
    now = -now;
    if (now < last) high += 0x10000;
    last = now;
    return high + now;
}
static double microseconds(u32 from) { return (counts() - from) / 1.193182; }

static u32 crtc(int index) { outp(0x3d4, index); return inp(0x3d5); }
static void crtc_set(int index, int value) { outp(0x3d4, index); outp(0x3d5, value); }

static void *map(u32 address, u32 size)
{
    union REGS r;
    memset(&r, 0, sizeof r);
    r.w.ax = 0x0800;
    r.w.bx = address >> 16; r.w.cx = address & 0xffff;
    r.w.si = size >> 16; r.w.di = size & 0xffff;
    int386(0x31, &r, &r);
    return r.x.cflag & 1 ? 0 : (void *)((u32)r.w.bx << 16 | r.w.cx);
}

#pragma pack(push, 1)
typedef struct { u32 edi, esi, ebp, reserved, ebx, edx, ecx, eax; u16 flags, es, ds, fs, gs, ip, cs, sp, ss; } rm_regs;
#pragma pack(pop)
static void real_int(int number, rm_regs *rm)
{
    union REGS r;
    struct SREGS s;
    memset(&r, 0, sizeof r);
    segread(&s);
    s.es = s.ds;
    r.w.ax = 0x0300; r.w.bx = number; r.x.edi = (u32)rm;
    int386x(0x31, &r, &r, &s);
}
static u32 pci_device;
static u32 pci(int function, int offset, u32 value)
{
    rm_regs rm;
    memset(&rm, 0, sizeof rm);
    rm.eax = 0xb100 | function; rm.ebx = pci_device; rm.edi = offset; rm.ecx = value;
    real_int(0x1a, &rm);
    return rm.ecx;
}

/* Conventional memory: its linear and physical addresses are the same. */
static u8 *dos_memory(u32 size)
{
    union REGS r;
    memset(&r, 0, sizeof r);
    r.w.ax = 0x0100; r.w.bx = (size + 15) >> 4;
    int386(0x31, &r, &r);
    return r.x.cflag & 1 ? 0 : (u8 *)((u32)r.w.ax << 4);
}

static void text_mode(void)
{
    union REGS r;
    memset(&r, 0, sizeof r);
    r.w.ax = 3;
    int386(0x10, &r, &r);
}

/* ---- The engine ---- */

static int idle(void)
{
    u32 start = counts();
    while ((REG(0x8504) & 0x3f00) != 0x3000)
        if (counts() - start > 2 * 1193182) { fail("engine never idle", 0x8504, REG(0x8504), 0x3000); return 0; }
    return 1;
}

static volatile u32 *ring;
static u32 ring_words, ring_at, ring_reads;     /* in doublewords */
static int stuck;

static void ring_start(u8 *memory, int big)
{
    WRITE(0x859c, 0);
    ring = (volatile u32 *)memory;
    ring_words = big ? 0x4000 : 0x400;
    ring_at = 0;
    WRITE(0x8590, (u32)memory | (big ? 2 : 0));
    WRITE(0x8594, 0);
    WRITE(0x8598, 0);
    WRITE(0x859c, 1);
}
static void ring_go(void) { WRITE(0x8594, 0x10000 | ring_at << 2); }
static void ring_room(u32 words)
{
    u32 start = 0;
    /* The core only makes room by reading what it knows of. */
    if (((ring_reads - ring_at - 1) & (ring_words - 1)) < words) ring_go();
    while (((ring_reads - ring_at - 1) & (ring_words - 1)) < words && !stuck) {
        ring_reads = REG(0x8598) >> 2;
        if (!start) start = counts();
        else if (counts() - start > 2 * 1193182) { fail("ring stuck", ring_reads * 4, REG(0x8594), ring_at * 4); stuck = 1; }
    }
}
/* One tight loop, up to the ring's end and from its start. */
static void ring_copy(const u32 *data, u32 count)
{
    while (count) {
        volatile u32 *to = ring + ring_at;
        u32 n = ring_words - ring_at, i;
        if (n > count) n = count;
        for (i = 0; i < n; i++) to[i] = whole(data[i]);
        data += n; count -= n;
        ring_at = (ring_at + n) & (ring_words - 1);
    }
}

/* ---- Drawing: the same commands either way ---- */

static int by_ring;
static u32 *capture;                            /* blocks go here instead, without headers */
static u32 since_update, update_every = 1;
static void block(int image, u32 offset, const u32 *data, int count)
{
    int i;
    if (capture) { memcpy(capture, data, count * 4); capture += count; return; }
    if (!by_ring) {
        volatile u32 *to = (volatile u32 *)(mmio + (image ? 0 : offset));
        for (i = 0; i < count; i++) to[i] = data[i];
        return;
    }
    ring_room(count + 1);
    ring[ring_at] = whole((image ? 0x80000000 : 0) | (offset & 0xfffc) << 14 | count);
    ring_at = (ring_at + 1) & (ring_words - 1);
    ring_copy(data, count);
    if (++since_update >= update_every) { ring_go(); since_update = 0; }
}

static u32 seed;
static u32 rnd(u32 n) { seed = seed * 1664525 + 1013904223; return (seed >> 8) % n; }

#define WIDTH 640
#define HEIGHT 400
static void rectangle(int x, int y, int w, int h, u32 color)
{
    u32 r[2];
    r[0] = color; block(0, 0xa4f4, r, 1);
    r[0] = (u32)(w - 1) << 16 | h; block(0, 0xa504, r, 1);
    r[0] = (u32)x << 16 | y; block(0, 0xa50c, r, 1);
    r[0] = 2u << 27 | 3u << 25 | 0xf0u << 17 | 1u << 8 | 1u << 5 | 1u << 2; block(0, 0xa500, r, 1);
}
static void image(int x, int y, int w, int h)
{
    static u32 data[256];
    u32 r[2];
    int i, n = (w + 1) / 2 * h;
    r[0] = (u32)(w - 1) << 16 | h; block(0, 0xa504, r, 1);
    r[0] = (u32)x << 16 | y; block(0, 0xa50c, r, 1);
    r[0] = 3u << 25 | 0xccu << 17 | 2u << 10 | 1u << 7 | 1u << 5 | 1u << 2; block(0, 0xa500, r, 1);
    for (i = 0; i < n; i++) data[i & 255] = (rnd(65536) << 16) ^ rnd(65536), (i & 255) == 255 || i == n - 1 ? block(1, 0, data, (i & 255) + 1) : (void)0;
}
/* A shaded parallelogram through the 3D unit, all registers at once. */
static void triangle(int x, int y, int w, int h)
{
    u32 r[32];
    memset(r, 0, sizeof r);
    r[0] = 0x80000000 | 3u << 24 | 1u << 2 | 1u << 1 | 1u;     /* Gouraud, no Z, 16 bpp, clip, autoexecute */
    r[15] = rnd(256) << 16 | rnd(256); r[16] = rnd(256);
    r[17] = rnd(200) << 16 | rnd(200); r[18] = rnd(200);
    r[19] = rnd(16384) << 16 | rnd(16384); r[20] = 0x7f800000 | rnd(16384);
    r[24] = (rnd(2048) - 1024) << 10; r[25] = (u32)(x + w) << 20;
    r[28] = r[24]; r[29] = (u32)x << 20;
    r[30] = y + h - 1; r[31] = 0x80000000 | h;
    block(0, 0xb500, r, 32);
}
static void set_up(u32 base)
{
    u32 r[8];
    r[0] = 0; block(0, 0xb500, r, 1);
    r[0] = base; r[1] = base; r[2] = WIDTH - 1; r[3] = HEIGHT - 1; r[4] = (WIDTH * 2) << 16 | WIDTH * 2; r[5] = r[6] = 0xffffffff;
    block(0, 0xa4d4, r, 7);
    block(0, 0xb4d4, r, 5);
}
static void picture(u32 base, u32 with_seed, int things)
{
    seed = with_seed;
    set_up(base);
    rectangle(0, 0, WIDTH, HEIGHT, rnd(65536) * 0x10001);
    while (things--) {
        int w = 2 + rnd(100), h = 1 + rnd(60), x = rnd(WIDTH - 220) + 60, y = rnd(HEIGHT - h);
        u32 r[1];
        switch (rnd(4)) {
        case 0: rectangle(x, y, w, h, rnd(65536) * 0x10001); break;
        case 1: image(x, y, w & ~1, 1 + rnd(12)); break;
        default: triangle(x, y, w, h); r[0] = 0; block(0, 0xb500, r, 1);
        }
    }
    if (by_ring) { ring_go(); since_update = 0; }
}

static void compare(u32 a, u32 b, u32 bytes)
{
    volatile u32 *p = (volatile u32 *)(vram + a), *q = (volatile u32 *)(vram + b);
    u32 i;
    for (i = 0; i < bytes / 4; i++) {
        u32 got = q[i], want = p[i];
        if (got != want) { fail("picture", i * 4, got, want); return; }
    }
}

int main(int argc, char **argv)
{
    int rounds = argc > 1 ? atoi(argv[1]) : 20, round, i, pass, total = 0;
    rm_regs rm;
    u32 bar, command, t;
    u8 *memory, *base;
    static u32 values[48];

    memset(&rm, 0, sizeof rm);
    rm.eax = 0xb102; rm.ecx = 0x8a01; rm.edx = 0x5333;
    real_int(0x1a, &rm);
    if ((rm.flags & 1) || (rm.eax & 0xff00)) { puts("No ViRGE/DX."); return 1; }
    pci_device = rm.ebx & 0xffff;
    bar = pci(10, 0x10, 0) & 0xfc000000;
    command = pci(9, 4, 0) & 0xffff;
    mmio = map(bar + 0x1000000, 0x10000);
    vram = map(bar, 0x400000);
    memory = dos_memory(0x20000);
    if (!mmio || !vram || !memory) { puts("No memory."); return 1; }
    base = (u8 *)(((u32)memory + 0xffff) & ~0xffffu);
    timer_start();
    memset(&rm, 0, sizeof rm);
    rm.eax = 0x4f02; rm.ebx = 0x101;
    real_int(0x10, &rm);
    crtc_set(0x38, 0x48); crtc_set(0x39, 0xa5);
    crtc_set(0x40, crtc(0x40) | 1);
    crtc_set(0x53, crtc(0x53) | 0x08);
    crtc_set(0x58, crtc(0x58) | 0x13);
    crtc_set(0x66, crtc(0x66) | 0x89);
    idle();
    SAY(OUT, "ViRGE at %08x, PCI command %04x, ring at %05x\n", bar, command, (u32)base);

    /* Dirty lines of the ring in the L1, then registers through it. */
    SAY(OUT, "Registers, with the ring in the cache first\n");
    for (round = 0; round < rounds * 5 && !stuck; round++) {
        int big = round & 1;
        /* Each round moves the ring: only outside of the last one can the L1
         * hold modified lines. */
        u32 at = (u32)base + (big ? 0 : (round * 7 & 15) << 12);
        volatile u32 *words = (volatile u32 *)at;
        u32 sum = 0, first = rnd((big ? 0x4000 : 0x400) - 64);
        WRITE(0x859c, 0);
        pci(12, 4, command | 4);
        for (i = 0; i < 64; i++) sum += words[first + i];
        for (i = 0; i < 64; i++) words[first + i] = 0xdead0000 | i;
        for (i = 0; i < 48; i++) values[i] = rnd(65536) << 16 | rnd(65536);
        words[first] = 0xa100u << 14 | 48;
        for (i = 0; i < 48; i++) words[first + 1 + i] = values[i];
        WRITE(0x8590, at | (big ? 2 : 0));
        WRITE(0x8598, first << 2);
        WRITE(0x8594, (first + 49) << 2);
        WRITE(0x859c, 1);
        if (!idle()) break;
        for (i = 0; i < 48; i++) if (REG(0xa100 + 4 * i) != values[i]) fail("register", 0xa100 + 4 * i, REG(0xa100 + 4 * i), values[i]);
        if (REG(0x8598) != (first + 49) << 2) fail("read pointer", 0x8598, REG(0x8598), (first + 49) << 2);
    }
    SAY(OUT, "  %d errors\n", errors); total += errors; errors = 0;

    SAY(OUT, "Pictures against direct writes\n");
    for (round = 0; round < rounds && !stuck; round++) {
        u32 s = 1000 + round;
        by_ring = 0; picture(0x100000, s, 150);
        if (!idle()) break;
        ring_start(base, round & 1);
        ring_reads = 0;
        update_every = round % 5 * 7 + 1;
        by_ring = 1; picture(0x200000, s, 150);
        ring_room(ring_words - 1);
        if (!idle()) break;
        compare(0x100000, 0x200000, WIDTH * HEIGHT * 2);
    }
    SAY(OUT, "  %d errors\n", errors); total += errors; errors = 0;

    /* What it costs the CPU: triangles of 32 registers, set up beforehand.
     * First small ones, then bursts that the FIFO cannot hold. */
    if (!stuck) {
        static const char *names[3] = {"direct", "4 KiB ring", "64 KiB ring"};
        static const struct { int count, size; } bursts[] = {{2000, 3}, {2000, 48}, {120, 120}, {450, 120}, {2000, 120}};
        static u32 ready[64][32];
        int size;
        for (size = 0; size < 5; size++) {
            int count = bursts[size].count, edge = bursts[size].size;
            seed = 1;
            capture = ready[0];
            for (i = 0; i < 64; i++) triangle(100 + i * 4, i * 4, edge, edge);
            capture = 0;
            for (pass = 0; pass < 3; pass++) {
                double sent, done;
                by_ring = 0; set_up(0x100000); idle();
                by_ring = pass > 0;
                if (by_ring) { ring_start(base, pass == 2); ring_reads = 0; }
                update_every = pass == 1 ? 4 : 16;
                since_update = 0;
                t = counts();
                for (i = 0; i < count; i++) {
                    if (!(i & 63)) counts();    /* it wraps every 55 ms */
                    block(0, 0xb500, ready[i & 63], 32);
                }
                if (by_ring) ring_go();
                sent = microseconds(t);
                idle();
                done = microseconds(t);
                SAY(OUT, "%4d triangles %3dx%-3d %-11s sent in %6.0f us, done in %6.0f us\n", count, edge, edge, names[pass], sent, done);
            }
        }
    }
    WRITE(0x859c, 0);
    idle();
    pci(12, 4, command);
    text_mode();
    SAY(OUT, "%s: %d errors\n", total || stuck ? "FAILED" : "PASSED", total);
    fputs(report, stdout);
    return total != 0;
}
