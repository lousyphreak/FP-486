#include "mesh.h"
#include <stdlib.h>

/* On the 486 a product takes about 11 clocks and one more for each bit of
 * the second factor, so the short number goes there. */
#ifdef __WATCOMC__
s32 MUL(s32 a, s32 small);
#pragma aux MUL = "imul eax,edx" parm [eax] [edx] value [eax] modify exact [eax];
s32 MULH(s32 a, s32 small);             /* >> 16 */
#pragma aux MULH = "imul eax,edx" "sar eax,16" parm [eax] [edx] value [eax] modify exact [eax];
#else
#define MUL(a, b) ((s32)((s32)(a) * (s32)(b)))
#define MULH(a, b) (((s32)((s32)(a) * (s32)(b))) >> 16)
#endif

#define LINES 4096
#define WIDTHS 16384
static s32 per_line[LINES];             /* 2^16 / n */
static s32 line_rest[LINES];            /* and its next 16 bits, for wide triangles */
static s32 per_width[WIDTHS];           /* 2^20 / n, n in 1/16 pixel and at least a pixel */
#define DEPTHS 4096
static s32 per_depth[DEPTHS];           /* 2^15 / d, d in 1/256 */
point mesh_point[MESH_MAX], mesh_twin[MESH_MAX];

typedef struct { s32 x, y, z, spare; } place;
static place turned[3][256];
static u32 turned_normal[3][256];

void mesh_tables(void)
{
    int i;
    for (i = 1; i < LINES; i++) { per_line[i] = 65536 / i; line_rest[i] = ((65536 % i) << 16) / i; }
    for (i = 0; i < WIDTHS; i++) per_width[i] = (1 << 20) / (i < 16 ? 16 : i);
    for (i = 0; i < DEPTHS; i++) per_depth[i] = (32768 * 256) / (i < 128 ? 128 : i);
}

/* ------------------------------------------------------------- vertices */
static int find_levels(levels *l, const vert *v, int count, int axis, int even)
{
    int i, j;
    if (!(l->at = malloc(256 * sizeof(float)))) return 1;
    l->even = even;
    if (even) {
        float lo = 1e9f, hi = -1e9f;
        for (i = 0; i < count; i++) {
            float x = (&v[i].x)[axis];
            if (x < lo) lo = x;
            if (x > hi) hi = x;
        }
        l->count = 256;
        for (i = 0; i < 256; i++) l->at[i] = lo + (hi - lo) * i / 255;
        return 0;
    }
    l->count = 0;
    for (i = 0; i < count; i++) {
        float x = (&v[i].x)[axis];
        for (j = 0; j < l->count && fabs(l->at[j] - x) > .004f; j++) ;
        if (j == l->count) {
            if (j == 256) return 1;
            l->at[l->count++] = x;
        }
    }
    return 0;
}
static int nearest(const levels *l, float x)
{
    int i, best = 0;
    if (l->even) {
        i = F2I((x - l->at[0]) * 255 / (l->at[255] - l->at[0]));
        return i < 0 ? 0 : i > 255 ? 255 : i;
    }
    for (i = 1; i < l->count; i++) if (fabs(l->at[i] - x) < fabs(l->at[best] - x)) best = i;
    return best;
}
int mesh_make(mesh *m, const vert *v, int vertices, int triangles, int parts, const int (*range)[2], int even)
{
    int p, i, k;
    m->vertices = vertices; m->triangles = triangles; m->parts = parts;
    m->index = malloc(vertices * sizeof *m->index);
    m->part = malloc(parts * sizeof *m->part);
    if (!m->index || !m->part || vertices > MESH_MAX) return 1;
    for (p = 0; p < parts; p++) {
        mesh_part *q = &m->part[p];
        q->first = range[p][0]; q->count = range[p][1];
        for (k = 0; k < 6; k++) {
            levels *l = k < 3 ? &q->place[k] : &q->normal[k - 3];
            if (find_levels(l, v + q->first, q->count, k, even)) return 1;
            for (i = 0; i < q->count; i++)
                m->index[q->first + i][k] = (u16)(nearest(l, (&v[q->first + i].x)[k]) * (k < 3 ? sizeof(place) : 4));
        }
    }
    return 0;
}

void mesh_transform(const mesh *m, int part, mat3 r, float px, float py, float pz, float scale, int twin, float twin_py)
{
    const mesh_part *p = &m->part[part];
    const u16 *q = m->index[p->first];
    point *o = &mesh_point[p->first], *end = o + p->count, *o2 = &mesh_twin[p->first];
    s32 z0 = F2I(pz * 65536), y0, y2;
    u32 middle = 0x80008000u;
    float sx = 2 * 16 * FOCAL * scale, sz = 65536 * scale, sn = .40f * 65536;
    int axis, i;
    y0 = F2I(py * (2 * 16 * FOCAL)); y2 = F2I(twin_py * (2 * 16 * FOCAL));
    /* What each place adds along the three axes of the view */
    for (axis = 0; axis < 3; axis++) {
        const levels *l = &p->place[axis];
        place *t = turned[axis];
        u32 *n = turned_normal[axis];
        float a = r[0][axis] * sx, b = r[1][axis] * sx, c = r[2][axis] * sz;
        s32 off = axis == 0 ? F2I(px * (2 * 16 * FOCAL)) : 0;
        if (l->even) {
            float lo = l->at[0], step = (l->at[255] - lo) / 255;
            s32 x = F2I(lo * a * 256) + (off << 8) + 128, dx = F2I(step * a * 256), y = F2I(lo * b * 256) + 128, dy = F2I(step * b * 256);
            s32 z = F2I(lo * c * 256) + 128, dz = F2I(step * c * 256);
            for (i = 0; i < 256; i++) {
                t[i].x = x >> 8; t[i].y = y >> 8; t[i].z = z >> 8;
                x += dx; y += dy; z += dz;
            }
        } else
            for (i = 0; i < l->count; i++) {
                float at = l->at[i];
                t[i].x = F2I(at * a) + off; t[i].y = F2I(at * b); t[i].z = F2I(at * c);
            }
        l = &p->normal[axis];
        a = r[0][axis] * sn; b = -r[1][axis] * sn;
        if (l->even) {
            float lo = l->at[0], step = (l->at[255] - lo) / 255;
            s32 u = F2I(lo * a * 256), du = F2I(step * a * 256), v = F2I(lo * b * 256), dv = F2I(step * b * 256);
            for (i = 0; i < 256; i++) { n[i] = ((u32)(u >> 8) << 16) + (u32)(v >> 8); u += du; v += dv; }
        } else
            for (i = 0; i < l->count; i++) n[i] = ((u32)F2I(l->at[i] * a) << 16) + (u32)F2I(l->at[i] * b);
    }
#define AT(axis) ((const place *)((const u8 *)turned[axis] + q[axis]))
#define NORMAL(axis) (*(const u32 *)((const u8 *)turned_normal[axis] + q[3 + (axis)]))
    for (; o < end; o++, q += 6) {
        const place *a = AT(0), *b = AT(1), *c = AT(2);
        s32 x = a->x + b->x + c->x, y = a->y + b->y + c->y, d = (a->z + b->z + c->z + z0) >> 8, w;
        u32 uv = NORMAL(0) + NORMAL(1) + NORMAL(2);
        if ((u32)d >= DEPTHS) d = d < 0 ? 0 : DEPTHS - 1;
        if (!((u32)(o - mesh_point) & 31) && mesh_meanwhile) mesh_meanwhile();
        w = per_depth[d];
        x = MULH(x, w);
        o->x = x + 5120;
        o->z = 65535 - w;
        if (twin == TWIN_NONE) {
            y = -MULH(y + y0, w);
            o->row = (y + 3848) >> 4;
            o->uv = uv + middle + ((u32)x << 16) + y;
        } else if (twin == TWIN_MIRROR) {
            s32 below = -MULH(y2 - y, w);
            y = -MULH(y + y0, w);
            o->row = (y + 3848) >> 4;
            uv += (u32)x << 16;
            o->uv = uv + middle + y;
            o2->x = x + 5120; o2->z = 65535 - w;
            o2->row = (below + 3848) >> 4;
            o2->uv = uv - 2 * (s16)uv + middle + below;
            o2++;
        } else {
            y = -MULH(y + y0, w);
            o->row = (y + 3848) >> 4;
            o2->uv = o->uv = uv + middle + ((u32)x << 16) + y;
            /* 256 x 256 instead of 640 x 480 */
            o2->x = MULH(x << 8, 103) + 2048;
            o2->row = (MULH(y << 8, 137) + 2056) >> 4;
            o2++;
        }
    }
}

/* ------------------------------------------------------------ triangles */
/* How much a value changes from line to line along the edge from bottom to
 * top (ALONG, 16 more bits) and from pixel to pixel (ACROSS, 4 more) */
#define SLOPES(A, B, C, ALONG, ACROSS) \
    ALONG = MUL(to_line, (C) - (A)); \
    ACROSS = MUL(to_width, (B) - (A) - MULH(ALONG, h01));

#define SORTED(P) \
    if (a->P < b->P) { t = a; a = b; b = t; turn = ~turn; } \
    if (b->P < c->P) { \
        t = b; b = c; c = t; turn = ~turn; \
        if (a->P < b->P) { t = a; a = b; b = t; turn = ~turn; } \
    }

/* The middle vertex' distance from the long edge, D, tells which side faces
 * us. Leaves with NEXT if that is the back or there is nothing to draw. */
#define EDGES(NEXT) \
    h02 = a->row - c->row; \
    if (h02 <= 0 || a->row <= 0 || c->row >= SH || h02 >= LINES) NEXT; \
    h01 = a->row - b->row; h12 = h02 - h01; \
    ax = a->x; bx = b->x; \
    to_line = per_line[h02]; \
    s02 = MUL(to_line, c->x - ax); \
    d = bx - ax - MULH(s02, h01); \
    if ((d ^ turn) >= 0 || !d) NEXT; \
    if ((ax & bx & c->x) < 0 || (ax >= SW * 16 && bx >= SW * 16 && c->x >= SW * 16)) NEXT; \
    go = (u32)h01 << 16 | h12; \
    if (d < 0) d = -d; else go |= 0x80000000u; \
    if (d >= WIDTHS) d = WIDTHS - 1; \
    to_width = per_width[d];

#ifdef HOST
#define OUT(i, v) TRI(i, v)
#else
#define OUT(i, v) (out[i] = whole((u32)(v)))
#endif

void mesh_draw(const mesh *m, const point *p, int flags)
{
    const u16 *i = m->t[0], *end = m->t[m->triangles];
    int turn0 = flags & DRAW_FLIPPED ? -1 : 0, drawn = 0;
    u32 pixels = 0;
#ifndef HOST
    volatile u32 *out = mm3d;
#endif
    for (; i < end; i += 3) {
        const point *a = &p[i[0]], *b = &p[i[1]], *c = &p[i[2]], *t;
        s32 turn = turn0, h02, h01, h12, to_line, to_width, s02, d, ax, bx, s, along, across, v0, v1;
        u32 go;
        SORTED(row)
        EDGES(continue)
        v0 = a->uv >> 16 & 0xffff; v1 = b->uv >> 16 & 0xffff;
        SLOPES(v0, v1, (s32)(c->uv >> 16 & 0xffff), along, across)
        OUT(T_UX, across >> 5); OUT(T_UY, along >> 5); OUT(T_US, (v0 << 11) + (along >> 5));
        v0 = a->uv & 0xffff; v1 = b->uv & 0xffff;
        SLOPES(v0, v1, (s32)(c->uv & 0xffff), along, across)
        OUT(T_VX, across >> 5); OUT(T_VY, along >> 5); OUT(T_VS, (v0 << 11) + (along >> 5));
        if (flags & DRAW_Z) {
            v0 = a->z;
            SLOPES(v0, b->z, c->z, along, across)
            OUT(T_ZX, across >> 1); OUT(T_ZY, along >> 1); OUT(T_ZS, (v0 << 15) + (along >> 1));
        }
        s = 0;
        if (h12) s = MUL(per_line[h12], c->x - bx);
        OUT(T_X12, s); OUT(T_XE12, (bx << 16) + s);
        s = 0;
        if (h01) s = MUL(per_line[h01], bx - ax);
        OUT(T_X01, s); OUT(T_XE01, (ax << 16) + s);
        OUT(T_X02, s02); OUT(T_XS, (ax << 16) + s02); OUT(T_YS, a->row - 1);
        OUT(T_GO, go);
        drawn++;
        pixels += MUL(d, h02);
    }
    stat_tris += drawn;
    stat_pixels += pixels >> 5;
}

void (*mesh_meanwhile)(void);
int mesh_pack(const mesh *m, const point *p, packet *o, int most, u32 *area)
{
    int turns = 0;
    const u16 *i = m->t[0], *end = m->t[m->triangles];
    packet *first = o;
    u32 pixels = 0;
    for (; i < end && most; i += 3) {
        const point *a = &p[i[0]], *b = &p[i[1]], *c = &p[i[2]], *t;
        s32 turn = 0, h02, h01, h12, to_line, to_width, s02, d, ax, bx, s, along, across, v0, v1;
        u32 go;
        if (!(++turns & 15) && mesh_meanwhile) mesh_meanwhile();
        SORTED(row)
        EDGES(continue)
        v0 = a->uv >> 16 & 0xffff; v1 = b->uv >> 16 & 0xffff;
        SLOPES(v0, v1, (s32)(c->uv >> 16 & 0xffff), along, across)
        o->r[1] = across >> 5; o->r[4] = along >> 5; o->r[6] = (v0 << 11) + (along >> 5);
        v0 = a->uv & 0xffff; v1 = b->uv & 0xffff;
        SLOPES(v0, v1, (s32)(c->uv & 0xffff), along, across)
        o->r[0] = across >> 5; o->r[3] = along >> 5; o->r[5] = (v0 << 11) + (along >> 5);
        v0 = a->z;
        SLOPES(v0, b->z, c->z, along, across)
        o->r[7] = across >> 1; o->r[8] = along >> 1; o->r[9] = (v0 << 15) + (along >> 1);
        s = 0;
        if (h12) s = MUL(per_line[h12], c->x - bx);
        o->r[10] = s; o->r[11] = (bx << 16) + s;
        s = 0;
        if (h01) s = MUL(per_line[h01], bx - ax);
        o->r[12] = s; o->r[13] = (ax << 16) + s;
        o->r[14] = s02; o->r[15] = (ax << 16) + s02; o->r[16] = a->row - 1;
        o->r[2] = go;
        o++; most--;
        pixels += MUL(d, h02);
    }
    *area = pixels >> 5;
    return (int)(o - first);
}

/* dx a line over n lines. Neighbours must agree along an edge, so a wide one takes the rest along. */
#define STEEP(n, dx) (MUL(per_line[n], dx) + ((u32)((dx) + 256) > 512 ? MULH(line_rest[n], dx) : 0))
void tri_world_fast(const vtx *a, const vtx *b, const vtx *c, int shift, int z)
{
    const vtx *t;
    s32 turn = 0, r0, r1, r2, h02, h01, h12, to_line, to_width, s02, d, ax, bx, s, along, across, v0, along2, across2, v2;
    int less = 16 - shift, ds = 16 - shift;
    u32 go;
#ifndef HOST
    volatile u32 *out = mm3d;
#endif
    SORTED(y)
    r0 = a->y >> 4; r1 = b->y >> 4; r2 = c->y >> 4;
    h02 = r0 - r2;
    if (h02 <= 0 || r0 <= 0 || r2 >= SH) return;
    ax = a->x; bx = b->x;
    if ((ax & bx & c->x) < 0 || (ax >= SW * 16 && bx >= SW * 16 && c->x >= SW * 16)) return;
    s02 = c->x - ax;
    if (h02 >= 512 || s02 > 16383 || s02 < -16383 || bx - ax > 16383 || bx - ax < -16383 || c->x - bx > 16383 || c->x - bx < -16383) {
        if (z) tri_worldz(a, b, c);
        else tri_world(a, b, c);        /* large ones need the exact way */
        return;
    }
    h01 = r0 - r1; h12 = r1 - r2;
    to_line = per_line[h02];
    s02 = STEEP(h02, s02);
    d = bx - ax - MULH(s02, h01);
    if (!d) return;
    go = (u32)h01 << 16 | h12;
    if (d < 0) d = -d; else go |= 0x80000000u;
    if (d >= WIDTHS) d = WIDTHS - 1;
    to_width = per_width[d];
#define SHIFTED(M, X, Y, S) \
    v0 = a->M >> shift; \
    SLOPES(v0, b->M >> shift, c->M >> shift, along, across) \
    along >>= less; across >>= ds; \
    OUT(X, across); OUT(Y, along); OUT(S, a->M + along);
    SHIFTED(w, T_WX, T_WY, T_WS)
    if (z) { OUT(T_ZX, -(across << 4)); OUT(T_ZY, -(along << 4)); OUT(T_ZS, 0x7fffffff - ((a->w + along) << 4)); }
    SHIFTED(u, T_UX, T_UY, T_US)
    SHIFTED(v, T_VX, T_VY, T_VS)
    v0 = a->g; v2 = a->b;
    SLOPES(v0, b->g, c->g, along, across)
    SLOPES(v2, b->b, c->b, along2, across2)
    OUT(T_GBX, (across & 0xffff0000) | (u32)across2 >> 16);
    OUT(T_GBY, (along & 0xffff0000) | (u32)along2 >> 16);
    OUT(T_GBS, PACK(v0 + (along >> 16), v2 + (along2 >> 16)));
    v0 = a->a; v2 = a->r;
    SLOPES(v0, b->a, c->a, along, across)
    SLOPES(v2, b->r, c->r, along2, across2)
    OUT(T_ARX, (across & 0xffff0000) | (u32)across2 >> 16);
    OUT(T_ARY, (along & 0xffff0000) | (u32)along2 >> 16);
    OUT(T_ARS, PACK(v0 + (along >> 16), v2 + (along2 >> 16)));
    s = 0;
    if (h12) { s = c->x - bx; s = STEEP(h12, s); }
    OUT(T_X12, s); OUT(T_XE12, (bx << 16) + s);
    s = 0;
    if (h01) { s = bx - ax; s = STEEP(h01, s); }
    OUT(T_X01, s); OUT(T_XE01, (ax << 16) + s);
    OUT(T_X02, s02); OUT(T_XS, (ax << 16) + s02); OUT(T_YS, r0 - 1);
    OUT(T_GO, go);
    stat_tris++;
    if (show_stats) stat_pixels += tri_visible(a, b, c, MUL(d, h02) >> 5);
}
