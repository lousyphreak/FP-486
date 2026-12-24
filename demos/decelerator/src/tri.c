/* Triangle set-up in integers: from three vertices to the card's edges and
 * gradients. */
#include "virge.h"

#define LENGTHS 65536
static s32 inverse[LENGTHS];

#ifdef __WATCOMC__
s32 MUL4(s32 a, s32 b);
#pragma aux MUL4 = "imul edx" "shrd eax,edx,4" parm [eax] [edx] value [eax] modify exact [eax edx];
s32 MUL10(s32 a, s32 b);
#pragma aux MUL10 = "imul edx" "shrd eax,edx,10" parm [eax] [edx] value [eax] modify exact [eax edx];
s32 MUL26(s32 a, s32 b);
#pragma aux MUL26 = "imul edx" "shrd eax,edx,26" parm [eax] [edx] value [eax] modify exact [eax edx];
#else
#define MUL4(a, b) ((s32)(((long long)(a) * (b)) >> 4))
#define MUL10(a, b) ((s32)(((long long)(a) * (b)) >> 10))
#define MUL26(a, b) ((s32)(((long long)(a) * (b)) >> 26))
#endif

/* The part of a triangle on the screen, for the statistics: exact, by clipping */
static u32 visible(const vtx *a, const vtx *b, const vtx *c)
{
    float p[2][9][2], area = 0;
    int n = 3, side, i, now = 0;
    p[0][0][0] = a->x; p[0][0][1] = a->y; p[0][1][0] = b->x; p[0][1][1] = b->y; p[0][2][0] = c->x; p[0][2][1] = c->y;
    for (side = 0; side < 4; side++) {
        float edge = side == 1 ? SW * 16 : side == 3 ? SH * 16 : 0, sign = side & 1 ? -1 : 1;
        float (*from)[2] = p[now], (*to)[2] = p[now ^ 1];
        int axis = side >> 1, m = 0;
        for (i = 0; i < n; i++) {
            float *q = from[i], *r = from[i + 1 == n ? 0 : i + 1];
            float d = (q[axis] - edge) * sign, e = (r[axis] - edge) * sign;
            if (d >= 0) { to[m][0] = q[0]; to[m][1] = q[1]; m++; }
            if ((d >= 0) != (e >= 0)) {
                d /= d - e;
                to[m][0] = q[0] + (r[0] - q[0]) * d; to[m][1] = q[1] + (r[1] - q[1]) * d; m++;
            }
        }
        if (!(n = m)) return 0;
        now ^= 1;
    }
    for (i = 0; i < n; i++) {
        float *q = p[now][i], *r = p[now][i + 1 == n ? 0 : i + 1];
        area += q[0] * r[1] - r[0] * q[1];
    }
    return (u32)((area < 0 ? -area : area) * (1 / 512.0f));
}
u32 tri_visible(const vtx *a, const vtx *b, const vtx *c, u32 area)
{
    if ((a->x | b->x | c->x | a->y | b->y | c->y) >= 0 && a->x <= SW * 16 && b->x <= SW * 16 && c->x <= SW * 16
        && a->y <= SH * 16 && b->y <= SH * 16 && c->y <= SH * 16) return area;
    /* The exact part costs more than the triangle: every 8th frame has to do. */
    if (stat_exact) stat_clipped += visible(a, b, c);
    return 0;
}

void setup_tables(void)
{
    int i;
    for (i = 0; i < LENGTHS; i++) inverse[i] = (1 << 30) / (i < 16 ? 16 : i);
}

void tri_uv(const vtx *a, const vtx *b, const vtx *c)
#define A_UV
#include "tri.inc"

void tri_rgba(const vtx *a, const vtx *b, const vtx *c)
#define A_RGB
#define A_ALPHA
#include "tri.inc"

void tri_world(const vtx *a, const vtx *b, const vtx *c)
#define A_UV
#define A_W
#define A_RGB
#define A_ALPHA
#include "tri.inc"

void tri_worldz(const vtx *a, const vtx *b, const vtx *c)
#define A_UV
#define A_W
#define A_RGB
#define A_ALPHA
#define A_Z
#include "tri.inc"

/* Copies of one object. The card keeps its registers from one triangle to the
 * next, so each triangle is set up once and then launched for every copy with
 * the edges' X, the first line and the first depth moved. */
#ifndef HOST
void copies_asm(const packet *p, const packet *end, const copy *c, const copy *last, volatile u32 *regs, int light);
#pragma aux copies_asm "*" parm caller [] modify exact [eax ecx edx];
#endif
void draw_copies(const packet *p, int count, const copy *c, int copies, int light)
{
    if (count <= 0 || copies <= 0) return;
#ifdef HOST
    {
        const packet *end = p + count;
        static const u8 same[17][2] = {{0, T_VX}, {1, T_UX}, {3, T_VY}, {4, T_UY}, {5, T_VS}, {6, T_US}, {7, T_ZX}, {8, T_ZY}, {10, T_X12},
            {12, T_X01}, {14, T_X02}, {17, T_GBX}, {19, T_GBY}, {21, T_GBS}, {18, T_ARX}, {20, T_ARY}, {22, T_ARS}};
        int i;
        for (; p < end; p++) {
            for (i = 0; i < (light ? 17 : 11); i++) TRI(same[i][1], p->r[same[i][0]]);
            for (i = 0; i < copies; i++) {
                TRI(T_XE12, p->r[11] + c[i].x); TRI(T_XE01, p->r[13] + c[i].x); TRI(T_XS, p->r[15] + c[i].x);
                TRI(T_ZS, p->r[9] + c[i].z); TRI(T_YS, p->r[16] + c[i].y); TRI(T_GO, p->r[2]);
            }
        }
    }
#else
    copies_asm(p, p + count, c, c + copies, mm3d, light);
#endif
    stat_tris += count * copies;
}
