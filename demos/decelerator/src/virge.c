/* The card: finding and mapping it, the video mode, page flipping, fills. */
#include "virge.h"

u32 stat_tris, stat_pixels, stat_clipped;
int stat_exact;
int sprite_size;
u32 draw_base;
const char *virge_error = "";
static u32 dest_stride, tex_stride;
static int flip;                        /* the buffer being drawn */
static void fill(u32 base, int stride, int format, int x, int y, int w, int h, u32 color);

#ifdef HOST
void host_flip(u32 base);
int free_running;
static void frame_wait(void) { if (++flip == 3) flip = 0; }
int virge_init(void) { draw_base = 0; return 0; }
void virge_text(void) {}
void engine_idle(void) {}
#else
#include <conio.h>
#include <i86.h>
#include <string.h>
#include "music.h"

volatile u32 *mm3d;
volatile u8 *mmio;
u8 *vram;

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
    if (r.x.cflag & 1) return 0;
    return (void *)((u32)r.w.bx << 16 | r.w.cx);
}

/* BIOS calls that take registers only */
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
    r.w.ax = 0x0300;
    r.w.bx = number;
    r.x.edi = (u32)rm;
    int386x(0x31, &r, &r, &s);
}

/* Three buffers. The CPU never waits for the card: it hands a frame over with
 * a mark behind it, a fill that the card does once everything before it lies
 * in memory, and goes on with the next one. frame_poll() shows the frames
 * whose mark has arrived. The timer interrupt calls it 600 times a second. */
enum { FREE, HANDED_OVER, NEXT, SHOWN };        /* NEXT: at the coming retrace */
static volatile int buffer[3] = {SHOWN, FREE, FREE};
static volatile struct { int buffer, wait; } handed[4];
static volatile u32 handed_in, handed_out, retrace, shown_at, retrace_clock, pinned;
volatile u32 frames_shown, retraces_missed;
int free_running;
#define MARK (VRAM_SIZE - 16)
#define BLANKING 2000                   /* of the timer's clocks: 1.7 ms */

static u32 pci_device;
int bus_master(void)
{
    rm_regs rm;
    memset(&rm, 0, sizeof rm);
    rm.eax = 0xb109; rm.ebx = pci_device; rm.edi = 4;
    real_int(0x1a, &rm);
    if (rm.flags & 1) return 1;
    rm.eax = 0xb10c; rm.ebx = pci_device; rm.edi = 4; rm.ecx = rm.ecx & 0xffff | 4;
    real_int(0x1a, &rm);
    return rm.flags & 1;
}

int virge_init(void)
{
    rm_regs rm;
    u32 bar;
    memset(&rm, 0, sizeof rm);
    rm.eax = 0xb102; rm.ecx = 0x8a01; rm.edx = 0x5333;
    real_int(0x1a, &rm);
    if ((rm.flags & 1) || (rm.eax & 0xff00)) {
        virge_error = "No S3 ViRGE/DX or GX found on the PCI bus.";
        return 1;
    }
    rm.eax = 0xb10a; rm.edi = 0x10;             /* bus and device stay in BX */
    real_int(0x1a, &rm);
    pci_device = rm.ebx & 0xffff;
    bar = rm.ecx & 0xfc000000;
    mmio = map(bar + 0x1000000, 0x10000);
    vram = map(bar, VRAM_SIZE);
    if (!mmio || !vram) {
        virge_error = "Cannot map the card's memory.";
        return 1;
    }
    memset(&rm, 0, sizeof rm);
    rm.eax = 0x4f02; rm.ebx = 0x101;            /* for its timing: 640x480 */
    real_int(0x10, &rm);
    if ((rm.eax & 0xffff) != 0x004f) {
        virge_error = "The video BIOS refused VESA mode 101h.";
        return 1;
    }
    crtc_set(0x38, 0x48);
    crtc_set(0x39, 0xa5);
    crtc_set(0x40, crtc(0x40) | 1);
    crtc_set(0x53, crtc(0x53) | 0x08);          /* memory-mapped registers */
    crtc_set(0x58, crtc(0x58) | 0x13);          /* 4 MiB linear window */
    crtc_set(0x66, crtc(0x66) | 0x89);          /* engine on, PCI retry when full */
    mm3d = (volatile u32 *)(mmio + 0xb500);
    if (crtc(0x36) >> 5 != 0) {
        virge_text();
        virge_error = "The demo needs 4 MB of video memory.";
        return 1;
    }
    clear_color(0);
    fill(MARK, 16, 1, 0, 0, 1, 1, 0xffff);

    /* The primary stream shows 24 bits a pixel from any address. */
    while (inp(0x3da) & 8) ;
    while (!(inp(0x3da) & 8)) ;
    crtc_set(0x67, (crtc(0x67) & 0xf3) | 0x0c);
    MMIO(0x8180, 6u << 24);
    MMIO(0x8184, 0); MMIO(0x8190, 0); MMIO(0x8194, 0);
    MMIO(0x81a0, 1u << 24);                     /* primary on top, opaque */
    MMIO(0x81c0, 0); MMIO(0x81c4, 0);
    MMIO(0x81c8, SW * 3);
    MMIO(0x81cc, 0);
    MMIO(0x81dc, 0);
    MMIO(0x81ec, 0x00018800);                   /* the whole FIFO for the primary */
    MMIO(0x81f0, 1u << 16 | 1);
    MMIO(0x81f4, (u32)(SW - 1) << 16 | SH);
    MMIO(0x81f8, 0x07ff07ff);
    MMIO(0x81fc, 0x00010001);
    return 0;
}

void virge_text(void)
{
    union REGS r;
    engine_idle();
    crtc_set(0x38, 0x48);
    crtc_set(0x39, 0xa5);
    crtc_set(0x67, crtc(0x67) & 0xf3);
    memset(&r, 0, sizeof r);
    r.w.ax = 3;
    int386(0x10, &r, &r);
}

void engine_idle(void)
{
    while ((*(volatile u32 *)(mmio + 0x8504) & 0x3f00) != 0x3000) ;
}

static int next_buffer(void)            /* 3: none */
{
    int i;
    for (i = 0; i < 3 && buffer[i] != NEXT; i++) ;
    return i;
}
static void retraced(void)
{
    int i, n = next_buffer();
    *(volatile u32 *)(mmio + 0x8504) = 1;
    retrace++;
    retrace_clock = clock_now();
    if (n == 3) return;
    for (i = 0; i < 3; i++) if (buffer[i] == SHOWN) buffer[i] = FREE;
    buffer[n] = SHOWN;
    shown_at = retrace;
    frames_shown++;
}
void frame_poll(void)                   /* with interrupts off */
{
    volatile u32 *status = (volatile u32 *)(mmio + 0x8504);
    int n, late;
    if (*status & 1) retraced();
    if (handed_out == handed_in) return;
    n = next_buffer();
    late = (int)(retrace + 1 - shown_at) - handed[handed_out & 3].wait;
    if (!free_running && (n < 3 || late < 0)) return;
    /* The FPGA's card used to report the retrace when the blanking starts, but
     * to take the address when it ends, 1.4 ms later. A picture handed over in between is
     * seen at once, though it counts as waiting. The next one would replace
     * it, and its buffer would be drawn into while the monitor shows it. */
    if (free_running && (clock_now() - retrace_clock < BLANKING || (n < 3 && pinned == retrace))) return;
    if ((s16)(*(volatile u16 *)(vram + MARK) - (u16)handed_out) < 0) return;
    MMIO(0x81c0, handed[handed_out & 3].buffer * FB_BYTES);
    inp(0x3da);                         /* returns once the write has arrived */
    if (*status & 1) {
        /* A retrace came in between and may have taken either picture. So the
         * older one counts as shown, the new one as still to come. */
        retraced();
        late++;
        pinned = retrace;               /* no other may replace it before the next */
    } else if (n < 3) buffer[n] = FREE; /* replaced before it was seen */
    buffer[handed[handed_out & 3].buffer] = NEXT;
    handed_out++;
    if (!free_running && frames_shown) retraces_missed += late;
}
static void frame_wait(void)            /* for a buffer */
{
    for (;;) {
        _disable();
        frame_poll();
        _enable();
        for (flip = 0; flip < 3; flip++) if (buffer[flip] == FREE) return;
    }
}
#endif

void target_screen(void)
{
    draw_base = flip * FB_BYTES;
    dest_stride = SW * 3;
    SET3D(S_ZBASE, Z_BASE);
    SET3D(S_DEST, draw_base);
    SET3D(S_STRIDE, dest_stride << 16 | tex_stride);
    SET3D(S_ZSTRIDE, SW * 2);
    set_clip(0, 0, SW - 1, SH - 1);
}

void target_texture(u32 base, int width, int height)
{
    draw_base = base;
    dest_stride = width * 2;
    SET3D(S_DEST, base);
    SET3D(S_STRIDE, dest_stride << 16 | tex_stride);
    set_clip(0, 0, width - 1, height - 1);
}

void set_clip(int l, int t, int r, int b)
{
    SET3D(S_CLIP_LR, (u32)l << 16 | r);
    SET3D(S_CLIP_TB, (u32)t << 16 | b);
}

void frame_begin(void)
{
    static int frame;
    frame_wait();
    stat_tris = stat_pixels = 0;
    stat_exact = show_stats && !(frame++ & 7);
    if (stat_exact) stat_clipped = 0;
    TRI(T_BU, 0); TRI(T_BV, 0);
    TRI(T_DX, 0); TRI(T_DY, 0); TRI(T_DS, 0);
    target_screen();
}

void state(u32 cmd)
{
    sprite_size = 0;
    TRI(T_CMD, C_BASE & ~(cmd & C_DEST16 ? 7u << 2 : 0) | cmd);
}

void texture(u32 base, int row_bytes)
{
    SET3D(S_TEX, base);
    if ((u32)row_bytes != tex_stride) {
        tex_stride = row_bytes;
        SET3D(S_STRIDE, dest_stride << 16 | tex_stride);
    }
}

/* 2D fills share the destination and stride registers with the 3D unit. */
static void fill(u32 base, int stride, int format, int x, int y, int w, int h, u32 color)
{
    MMIO(0xa4d8, base);
    MMIO(0xa4e4, (u32)stride << 16);
    MMIO(0xa4f4, color);
    MMIO(0xa504, (u32)(w - 1) << 16 | h);
    MMIO(0xa50c, (u32)x << 16 | y);
    MMIO(0xa500, 2u << 27 | 3u << 25 | 0xf0u << 17 | 1u << 8 | 1u << 5 | (u32)format << 2);
    SET3D(S_DEST, draw_base);
    SET3D(S_STRIDE, dest_stride << 16 | tex_stride);
}

void frame_end(int retraces)
{
#ifdef HOST
    host_flip(flip * FB_BYTES);
#else
    int slot = handed_in & 3;
    fill(MARK, 16, 1, 0, 0, 1, 1, handed_in & 0xffff);
    handed[slot].buffer = flip; handed[slot].wait = retraces;
    buffer[flip] = HANDED_OVER;
    handed_in++;
#endif
}

void clear_color(u32 rgb)
{
    if (dest_stride == SW * 3 || !dest_stride) fill(draw_base, SW * 3, 2, 0, 0, SW, SH, rgb);
    else fill(draw_base, dest_stride, 1, 0, 0, dest_stride >> 1, dest_stride >> 1, rgb);
}

void clear_z(void) { fill(Z_BASE, SW * 2, 1, 0, 0, SW, SH, 0xffff); }

void fill_rect(int x, int y, int w, int h, u32 rgb)
{
    fill(draw_base, SW * 3, 2, x, y, w, h, rgb);
}

void quad(int x, int y, int w, int h, s32 u, s32 v, s32 dudx, s32 dvdx, s32 dudy, s32 dvdy)
{
    sprite_size = 0;
    if (w <= 0 || h <= 0 || y + h <= 0 || y >= SH || x >= SW || x + w <= 0) return;
    if (y + h > SH) h = SH - y;
    if (y < 0) { u -= dudy * y; v -= dvdy * y; h += y; y = 0; }
    TRI(T_VX, dvdx); TRI(T_UX, dudx);
    TRI(T_VY, -dvdy); TRI(T_UY, -dudy);
    TRI(T_VS, v + dvdy * (h - 1)); TRI(T_US, u + dudy * (h - 1));
    TRI(T_X12, 0); TRI(T_XE12, (x + w) << 20);
    TRI(T_X02, 0); TRI(T_XS, x << 20);
    TRI(T_YS, y + h - 1);
    TRI(T_GO, 0x80000000 | h);
    stat_tris++;
    if (x < 0) { w += x; x = 0; }
    stat_pixels += (u32)(x + w > SW ? SW - x : w) * h;
}

void quad_color(int r, int g, int b, int a)
{
    TRI(T_GBX, 0); TRI(T_ARX, 0); TRI(T_GBY, 0); TRI(T_ARY, 0);
    TRI(T_GBS, PACK(g << 7, b << 7)); TRI(T_ARS, PACK(a << 7, r << 7));
}
