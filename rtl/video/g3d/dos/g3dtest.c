/* Tests the G3D core on the board, from DOS (make g3dtest, Open Watcom).
 *
 *   G3DTEST [file]      replays G3DTEST.DAT (sim/g3d_record.cpp): scenes, random
 *                       state and benchmarks. The memory that the core leaves
 *                       has to be the model's. The report also goes to G3DTEST.TXT.
 *   G3DTEST /D [n]      n rings, textured, lit and in fog, until a key is pressed
 *   G3DTEST /B [n]      the same without waiting for the display: how fast it can go
 */
#include <conio.h>
#include <i86.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../lib/g3d.h"

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
#define VRAM 0xf800000u                 /* the ViRGE's memory as the core sees it */
#define MEMORY 0xe400000u

static volatile u32 *regs, *fifo, *aperture;
static char report[16000];
static int report_length, errors;
#define SAY report_length += sprintf
#define OUT report + report_length

/* ---- The machine ---- */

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
static int find(void)
{
    rm_regs rm;
    u32 bar0, bar1;
    memset(&rm, 0, sizeof rm);
    rm.eax = 0xb102; rm.ecx = 0x4733; rm.edx = 0x10ee;
    real_int(0x1a, &rm);
    if ((rm.flags & 1) || (rm.eax & 0xff00)) { puts("There is no G3D core on the PCI bus."); return 0; }
    pci_device = rm.ebx & 0xffff;
    bar0 = pci(10, 0x10, 0) & ~15u;
    bar1 = pci(10, 0x14, 0) & ~15u;
    if (!bar0 || !bar1) {               /* a BIOS that does not know it: behind the ViRGE's 64 MiB */
        pci(13, 0x10, 0xe4000000);
        pci(13, 0x14, 0xe6000000);
        bar0 = pci(10, 0x10, 0) & ~15u;
        bar1 = pci(10, 0x14, 0) & ~15u;
    }
    if (!bar0 || !bar1) { printf("It takes no addresses: %08x %08x\n", bar0, bar1); return 0; }
    pci(12, 4, (pci(9, 4, 0) & 0xffff) | 2);
    regs = map(bar0, 0x10000);
    aperture = map(bar1, 0x2000000);
    if (!regs || !aperture) { puts("Cannot map its memory."); return 0; }
    fifo = regs + 0x2000;
    if (regs[0] != 0x47334431) { printf("It does not answer: %08x at %08x\n", regs[0], bar0); return 0; }
    SAY(OUT, "G3D core at %08x and %08x\n", bar0, bar1);
    return 1;
}
static int mode(int number)
{
    rm_regs rm;
    memset(&rm, 0, sizeof rm);
    rm.eax = number < 0x100 ? number : 0x4f02; rm.ebx = number;
    real_int(0x10, &rm);
    return number < 0x100 || (rm.eax & 0xffff) == 0x4f;
}
static void show(int line)              /* and waits until the display has turned to it */
{
    rm_regs rm;
    memset(&rm, 0, sizeof rm);
    rm.eax = 0x4f07; rm.edx = line;
    real_int(0x10, &rm);
    while (inp(0x3da) & 8);
    while (!(inp(0x3da) & 8));
}
void move(volatile u32 *to, const u32 *from, u32 count);
#pragma aux move = "cld" "rep movsd" parm [edi] [esi] [ecx] modify [edi esi ecx];
void fill(volatile u32 *to, u32 value, u32 count);
#pragma aux fill = "cld" "rep stosd" parm [edi] [eax] [ecx] modify [edi ecx];
#define AT(address) (aperture + (((address) & 0x1ffffff) >> 2))

/* ---- The core ---- */

static int stuck;
static int idle(void)
{
    u32 start = regs[6];
    while (!(regs[1] >> 16 & 1))
        if (regs[6] - start > 300000000u) {
            if (!stuck) SAY(OUT, "  STUCK: units %04x, fence %08x, %u dwords free\n", regs[5], regs[2], regs[1] & 0xfff);
            stuck = 1;
            regs[1] = 1;
            return 0;
        }
    return 1;
}
static void commands(const u32 *p, u32 count)
{
    while (count) {
        u32 n = count < 512 ? count : 512, start = regs[6];
        while ((regs[1] & 0xfff) < n) if (regs[6] - start > 300000000u) { idle(); return; }
        move(fifo, p, n);
        p += n; count -= n;
    }
}

static u32 table[256];
static u32 crc(u32 address, u32 count)
{
    volatile u32 *p = AT(address);
    u32 c = ~0u, v;
    int k;
    if (!table[1]) { u32 i; for (i = 0; i < 256; i++) { c = i; for (k = 0; k < 8; k++) c = c & 1 ? c >> 1 ^ 0xedb88320 : c >> 1; table[i] = c; } c = ~0u; }
    while (count--) {
        v = *p++;
        for (k = 0; k < 4; k++, v >>= 8) c = table[(c ^ v) & 255] ^ c >> 8;
    }
    return ~c;
}

/* ---- Replay ---- */

static FILE *in;
static u32 buffer[65536];
static u32 get(void) { u32 v = 0; fread(&v, 4, 1, in); return v; }

static void memory_test(void)
{
    u32 a, i, bad = 0, v = 1;
    for (a = MEMORY; a < 0xf7c0000; a += 0x1004) { *AT(a) = a * 0x9e3779b1u; }
    for (a = MEMORY; a < 0xf7c0000; a += 0x1004) if (*AT(a) != a * 0x9e3779b1u) bad++;
    for (i = 0; i < 4096; i++) { v = v * 1664525 + 1013904223; ((volatile u8 *)AT(MEMORY))[i] = v >> 24; }
    v = 1;
    for (i = 0; i < 4096; i++) { v = v * 1664525 + 1013904223; if (((volatile u8 *)AT(MEMORY))[i] != (v >> 24 & 255)) bad++; }
    SAY(OUT, "Memory through the aperture: %u errors\n", bad);
    errors += bad != 0;
}

static void replay(void)
{
    char name[17];
    u32 w, h, bpp, color, address, count, n, clocks, want, got, pixels, triangles, vertices;
    int part, bad = 0;
    name[16] = 0;
    fread(name, 16, 1, in);
    w = get(); h = get(); bpp = get(); color = get();
    while ((address = get()) != 0) {
        count = get();
        if (count >> 31) { fill(AT(address), 0, count & 0x7fffffff); continue; }
        for (; count; count -= n, address += 4 * n) {
            n = count < 65536 ? count : 65536;
            fread(buffer, 4, n, in);
            move(AT(address), buffer, n);
        }
    }
    clocks = 0;
    for (part = 0; part < 2; part++) {
        count = get();
        idle();
        n = count < 65536 ? count : 65536;
        fread(buffer, 4, n, in);        /* the measured part is in memory before the clock starts */
        clocks = regs[6];
        while (count) {
            if (!stuck) commands(buffer, n);
            count -= n;
            n = count < 65536 ? count : 65536;
            if (n) fread(buffer, 4, n, in);
        }
        if (!stuck && idle() && regs[2] != part + 1) { SAY(OUT, "  fence %08x\n", regs[2]); bad = 1; }
        clocks = regs[6] - clocks;
    }
    while ((address = get()) != 0) {
        count = get(); want = get();
        if (stuck) continue;
        got = crc(address, count);
        if (got != want) { SAY(OUT, "  %s at %08x: CRC %08x, should be %08x\n", address == color ? "colour" : "depth", address, got, want); bad = 1; }
    }
    pixels = get(); triangles = get(); vertices = get();
    SAY(OUT, "%-12s %-6s", name, bad || stuck ? "FAILED" : "ok");
    if (clocks > 20000) SAY(OUT, " %9u clocks %7.1f Mpix/s %6.2f Mtri/s %6.2f Mvert/s", clocks, pixels * 100.0 / clocks, triangles * 100.0 / clocks, vertices * 100.0 / clocks);
    SAY(OUT, "\n");
    errors += bad || stuck;
    if (stuck) { delay(10); stuck = !idle(); }
}

/* ---- Demonstration ---- */

#define PI 3.14159265f
static u32 stream[8192];
static void send(g3d_out *o) { commands(o->start, o->p - o->start); o->p = o->start; }
static u32 heap = 0xe600000;
static u32 allocate(u32 bytes) { u32 a = (heap + 255) & ~255u; heap = a + bytes; return a; }

static u32 texture(int size_log)        /* bricks, with all their levels */
{
    int l, x, y, size;
    u32 a = allocate(g3d_texture_bytes(G3D_RGB565, size_log, size_log, 0));
    u16 *flat = malloc(2 << 2 * size_log), *tiled = malloc(2 << 2 * size_log);
    for (l = 0; l <= g3d_max_level(size_log, size_log); l++) {
        size = 1 << size_log >> l;
        for (y = 0; y < size; y++) for (x = 0; x < size; x++) {
            int u = x << 8 >> size_log - l, v = y << 8 >> size_log - l, row = v >> 5, mortar;
            int n = 200 + (rand() & 31);
            u = u + (row & 1 ? 32 : 0) & 63;
            mortar = u < 4 || (v & 31) < 3;
            flat[y * size + x] = ((mortar ? 150 : 180) * n >> 11) << 11 | ((mortar ? 145 : 85) * n >> 10) << 5 | (mortar ? 135 : 60) * n >> 11;
        }
        g3d_tile_level(tiled, flat, G3D_RGB565, size, size);
        move(AT(a + g3d_level_offset(G3D_RGB565, size_log, size_log, l, 0)), (u32 *)tiled, size * size / 2);
    }
    free(flat); free(tiled);
    return a;
}

static void constants(g3d_out *o, const float *projection, float yaw, float pitch, float x, float y, float z)
{
    float cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch), m[16], c[8];
    float r[16];
    int i;
    r[0] = cy; r[1] = 0; r[2] = sy; r[3] = x;
    r[4] = sp * sy; r[5] = cp; r[6] = -sp * cy; r[7] = y;
    r[8] = -cp * sy; r[9] = sp; r[10] = cp * cy; r[11] = z;
    r[12] = r[13] = r[14] = 0; r[15] = 1;
    g3d_mul(m, projection, r);
    g3d_constants(o, 0, 4, m);
    for (i = 0; i < 3; i++) c[i] = -(r[i] * r[3] + r[4 + i] * r[7] + r[8 + i] * r[11]);
    c[3] = 24; c[4] = c[5] = .15f; c[6] = .2f; c[7] = 1;
    g3d_constants(o, 14, 2, c);
    /* The light comes from the same side whichever way the ring turns. */
    for (i = 0; i < 3; i++) m[i] = .45f * r[i] + .72f * r[4 + i] + .53f * r[8 + i];
    m[3] = 0; m[4] = m[5] = 1; m[6] = .9f; m[7] = 0; m[8] = m[9] = m[10] = m[11] = 0;
    m[12] = m[13] = m[14] = m[15] = 0;
    g3d_constants(o, 32, 4, m);
}

static void demo(int rings, int wait)
{
    enum { NU = 32, NV = 20 };
    static float v[(NU + 1) * (NV + 1)][8];
    static u16 ix[NU * NV * 6];
    static const float fog[4] = {-1 / 45.f, 60 / 45.f, 0, 0};
    float projection[16];
    g3d_out o;
    g3d_ff f;
    u32 now, vertices, indices, tex, format = G3D_FMT_NORMAL | G3D_FMT_TEX0(2) | 8u << 16, start, frames = 0, t, busy = 0;
    int i, j, k = 0, n = 0, page = 0;
    double angle = 0, seconds = 0;

    o.start = o.p = stream; o.end = stream + 8192; o.flush = send; o.user = 0;
    for (j = 0; j <= NV; j++) for (i = 0; i <= NU; i++) {
        float a = i * 2 * PI / NU, b = j * 2 * PI / NV, *p = v[n++];
        p[3] = cos(a) * cos(b); p[4] = sin(b); p[5] = sin(a) * cos(b);
        p[0] = cos(a) * (1.4f + .6f * cos(b)); p[1] = .6f * sin(b); p[2] = sin(a) * (1.4f + .6f * cos(b));
        p[6] = i * 6.f / NU; p[7] = j * 2.f / NV;
    }
    for (n = 0; n < NU; n += 8) for (j = 0; j < NV; j++) for (i = n; i < n + 8; i++) {
        int a = j * (NU + 1) + i, d = a + NU + 1;
        ix[k++] = a; ix[k++] = d; ix[k++] = a + 1; ix[k++] = a + 1; ix[k++] = d; ix[k++] = d + 1;
    }
    vertices = allocate(sizeof v); move(AT(vertices), (u32 *)v, sizeof v / 4);
    indices = allocate(sizeof ix); move(AT(indices), (u32 *)ix, sizeof ix / 4);
    tex = texture(8);

    g3d_init(&o);
    memset(&f, 0, sizeof f);
    f.lights = 1; f.texture0 = 1; f.fog = 1;
    g3d_fixed_function(&o, &f, 0);
    g3d_reg(&o, G3D_VS_PC, 0);
    g3d_texture(&o, 0, tex, G3D_TEX_MODE(G3D_RGB565, 8, 8) | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(6), 0);
    g3d_combine(&o, G3D_TEX_MODULATE, 0, 0, 1);
    g3d_reg(&o, G3D_FOG, 0x203040);
    g3d_constants(&o, 8, 1, fog);
    g3d_reg(&o, G3D_CLEAR_COLOR, 0x21882188);
    g3d_reg(&o, G3D_CLEAR_Z, 0xffffff);
    g3d_reg(&o, G3D_BLEND, G3D_WRITE_ALL | G3D_DITHER);
    g3d_perspective(projection, 1.0f, 640.f / 480, .5f, 200.f);
    g3d_reg(&o, G3D_VTX_BASE, vertices);
    g3d_reg(&o, G3D_VTX_FORMAT, format);
    start = regs[6];
    while (!kbhit()) {
        page ^= 1;
        g3d_target(&o, VRAM + page * 640 * 480 * 2, 1280, 16, MEMORY, 640, 480);
        g3d_viewport(&o, 0, 0, 640, 480);
        g3d_reg(&o, G3D_RASTER, G3D_HIZ | G3D_CULL_CW);
        g3d_clear(&o, 1, 2, 0, 0, 640, 480);
        for (i = 0; i < rings; i++) {
            float a = angle * .5f + i * 2.4f, r = 2 + 1.1f * sqrt(i);
            constants(&o, projection, angle * (1 + (i & 3) * .3f) + i, angle * .7f + i * .5f, cos(a) * r * 1.2f, sin(a) * r, -9 - r * 1.3f);
            g3d_draw_indexed(&o, G3D_LIST, indices, k);
        }
        t = regs[6];
        g3d_fence(&o, frames);
        send(&o);
        if (!idle()) break;
        busy += regs[6] - t >> 10;
        if (wait) show(page * 480);
        frames++;
        angle += .03;
        now = regs[6];                  /* the counter wraps after 43 s */
        seconds += (now - start) / 1e8;
        start = now;
        if (seconds > (wait ? 15 : 5)) break;
    }
    if (kbhit()) getch();
    SAY(OUT, "%u frames in %.1f s: %.1f a second, %u triangles each, %.2f million a second\n", frames, seconds, frames / seconds, rings * NU * NV * 2,
        frames / seconds * rings * NU * NV * 2 / 1e6);
    SAY(OUT, "The core was still drawing for %.1f ms of a frame after the last command\n", frames ? busy * 1024 / 1e5 / frames : 0);
}

int main(int argc, char **argv)
{
    const char *name = "G3DTEST.DAT";
    int bench = argc > 1 && !stricmp(argv[1], "/B"), demonstrate = bench || (argc > 1 && !stricmp(argv[1], "/D")), rings = argc > 2 ? atoi(argv[2]) : 30;
    u32 i, count;
    FILE *text;
    if (argc > 1 && !demonstrate) name = argv[1];
    if (!find()) return 1;
    if (!demonstrate) {
        in = fopen(name, "rb");
        if (in) setvbuf(in, 0, _IOFBF, 32768);
        if (!in || get() != 0x52443347) { printf("%s is not a recording.\n", name); return 1; }
    }
    if (!mode(0x111)) { puts("The video BIOS refused mode 111h."); return 1; }
    regs[1] = 1;                        /* reset */
    delay(2);
    idle();
    if (demonstrate) demo(rings < 1 ? 1 : rings, !bench);
    else {
        memory_test();
        count = get();
        for (i = 0; i < count && !feof(in); i++) {
            replay();
            if (kbhit() && getch() == 27) { SAY(OUT, "Stopped.\n"); break; }
        }
        SAY(OUT, "%s: %d of %u tests failed\n", errors ? "FAILED" : "PASSED", errors, i);
    }
    mode(3);
    fputs(report, stdout);
    text = fopen("G3DTEST.TXT", "w");
    if (text) { fputs(report, text); fclose(text); }
    return errors != 0;
}
