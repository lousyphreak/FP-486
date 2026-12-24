/* Objects that the card reads from memory. The command DMA takes register
 * writes from a ring of 64 KiB. Here the ring holds finished objects, and the
 * card goes round and round: for each copy the CPU only writes where on the
 * screen it goes. That moves the frame and Z buffers' addresses, which works
 * in steps of 8 pixels to the side and single lines up and down. */
#include "virge.h"

#define SEGMENT (RING_WORDS / RING_OBJECTS)
#define HEAD 14                         /* what comes before the triangles */
#define TRIANGLE 21
#define HEADER(first, count) ((0xb500u + 4 * (first)) << 14 | (count))
/* A block to no register skips what follows it. Its address counts up like any
 * other's, from 8000h, and must not reach A000h: that is after 2,048. So every
 * 96 triangles there is a joint, a header that skips nothing or up to the next. */
#define SKIP(count) (0x8000u << 14 | (count))
#define SPAN (96 * TRIANGLE + 1)
static u32 *ring;
static int used[RING_OBJECTS];          /* doublewords of each object */
static u32 at, seen;                    /* doublewords since the start: written, and read by the card */

#ifdef HOST
#include <stdlib.h>
static void publish(void)
{
    static u32 left, reg;
    for (; seen < at; seen++) {
        u32 v = ring[seen & RING_WORDS - 1];
        if (!left) { left = v & 0xffff; reg = v >> 14 & 0xfffc; }
        else { if (reg >= 0xa000) hw_write(reg, v); reg += 4; left--; }
    }
}
static void look(void) {}
int ring_init(void) { at = seen = 0; return !(ring = malloc(RING_WORDS * 4)); }
void ring_stop(void) {}
#else
#include <i86.h>
#include <string.h>
#include "music.h"
#define REG(o) (*(volatile u32 *)(mmio + (o)))
static void publish(void) { REG(0x8594) = whole(0x10000 | (at & RING_WORDS - 1) << 2); }
static void look(void) { seen += (REG(0x8598) >> 2) - seen & RING_WORDS - 1; }

/* Not 0 if there is no memory or the card does not read it */
int ring_init(void)
{
    union REGS r;
    u32 begin;
    memset(&r, 0, sizeof r);
    r.w.ax = 0x0100; r.w.bx = 0x2000;   /* 128 KiB, for 64 on a boundary */
    int386(0x31, &r, &r);
    if (r.x.cflag & 1) return 1;
    ring = (u32 *)(((u32)r.w.ax << 4) + 0xffff & ~0xffffu);
    if (bus_master()) return 1;
    REG(0x859c) = 0;
    REG(0x8590) = whole((u32)ring | 2);
    REG(0x8594) = 0; REG(0x8598) = 0; REG(0x859c) = 1;
    ring[0] = HEADER(T_BV, 1); ring[1] = 0;
    at = 2; seen = 0;
    publish();
    for (begin = counts(); seen != at; look()) if (counts() - begin > 5000) { ring_stop(); return 1; }
    at = seen = 0;
    REG(0x859c) = 0; REG(0x8594) = 0; REG(0x8598) = 0; REG(0x859c) = 1;
    return 0;
}
void ring_stop(void) { REG(0x859c) = 0; }
#endif

/* The object's next place in the ring, once the card has read what stands
 * there. ahead: 1 to go on to its end afterwards, because a full ring would
 * look like an empty one. */
static u32 *place(int object, int ahead)
{
    u32 from = (at & ~(RING_WORDS - 1)) + object * SEGMENT;
    if (from < at) from += RING_WORDS;
    from += SEGMENT + ahead - RING_WORDS;
    if ((s32)(from - seen) > 0) {
        publish();
        while ((s32)(from - seen) > 0) look();
    }
    return ring + object * SEGMENT;
}

/* Is there room for the next object without waiting? */
int ring_room(void)
{
    if ((s32)(at + SEGMENT + 1 - RING_WORDS - seen) > 0) look();
    return (s32)(at + SEGMENT + 1 - RING_WORDS - seen) <= 0;
}

/* From this doubleword of an object to its end */
static void skip(int object, int from)
{
    u32 *o = ring + object * SEGMENT;
    int joint = HEAD - 1 + SPAN;
    for (; from < SEGMENT; from = joint, joint += SPAN) {
        while (joint <= from) joint += SPAN;
        if (joint > SEGMENT) joint = SEGMENT;
        o[from] = SKIP(joint - from - 1);
    }
}

/* cmd and tex as for state() and texture(). Returns how many triangles fit. */
int ring_object(int object, const packet *p, int count, u32 cmd, u32 tex, int row_bytes)
{
    u32 *o = place(object, 0) + 1;
    int i;
    if (count > RING_TRIANGLES) count = RING_TRIANGLES;
    o[4] = (u32)(SW * 3) << 16 | row_bytes; o[5] = SW * 2; o[6] = tex;
    o[7] = HEADER(T_CMD, 1); o[8] = C_BASE | cmd;
    o[9] = HEADER(T_BV, 2); o[10] = o[11] = 0;
    o[12] = SKIP(0);
    o += HEAD - 1;
    for (i = 0; i < count; i++, o += TRIANGLE, p++) {
        const s32 *r = p->r;
        if (i && i % 96 == 0) *o++ = SKIP(0);
        o[0] = HEADER(T_VX, 8);
        o[1] = r[0]; o[2] = r[1]; o[3] = 0; o[4] = r[3]; o[5] = r[4]; o[6] = 0; o[7] = r[5]; o[8] = r[6];
        o[9] = HEADER(T_ZX, 11);
        o[10] = r[7]; o[11] = r[8]; o[12] = r[9]; o[13] = r[10]; o[14] = r[11]; o[15] = r[12]; o[16] = r[13];
        o[17] = r[14]; o[18] = r[15]; o[19] = r[16]; o[20] = r[2];
    }
    /* The last few may wait inside the DMA when it has read them all. Let
     * these be some that do not matter. */
    for (i = 0; i < 5; i++) { *o++ = HEADER(T_BV, 1); *o++ = 0; }
    used[object] = o - (ring + object * SEGMENT);
    skip(object, used[object]);
    return count;
}

/* Draws the object moved by 8 x pixels and y lines */
void ring_draw(int object, int x, int y)
{
    int here = (at & RING_WORDS - 1) / SEGMENT, l = -8 * x, r = SW - 1 - 8 * x, t = -y, b = SH - 1 - y;
    u32 *o;
    for (; here != object; here = here + 1 == RING_OBJECTS ? 0 : here + 1) {
        place(here, 1); skip(here, 0);
        at += SEGMENT;
    }
    o = place(object, 1);
    for (here = HEAD - 1 + SPAN; here < used[object]; here += SPAN) o[here] = SKIP(0);
    o[0] = HEADER(S_ZBASE - 11, 7);
    o[1] = Z_BASE + y * (SW * 2) + 16 * x & 0x3fffff;
    o[2] = draw_base + y * (SW * 3) + 24 * x & 0x3fffff;
    o[3] = (u32)(l < 0 ? 0 : l) << 16 | r;
    o[4] = (u32)(t < 0 ? 0 : t) << 16 | b;
    at += SEGMENT;
    publish();
}

/* Waits until the card has taken everything, so that direct writes come after it */
void ring_end(void)
{
    while (at != seen) look();
}
