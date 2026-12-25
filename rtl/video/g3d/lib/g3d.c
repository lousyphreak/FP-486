/* See g3d.h. */
#include "g3d.h"
#include <math.h>
#include <string.h>

void g3d_dw(g3d_out *o, g3d_u32 v) { if (o->p == o->end) o->flush(o); *o->p++ = v; }
void g3d_f(g3d_out *o, float v) { g3d_u32 u; memcpy(&u, &v, 4); g3d_dw(o, u); }
void g3d_reg(g3d_out *o, int reg, g3d_u32 v) { g3d_dw(o, 0x10010000u | reg); g3d_dw(o, v); }
void g3d_draw_array(g3d_out *o, int prim, g3d_u32 first, g3d_u32 count) { g3d_dw(o, 0x30000000u | (g3d_u32)prim << 24 | count); g3d_dw(o, first); }
void g3d_draw_indexed(g3d_out *o, int prim, g3d_u32 address, g3d_u32 count) { g3d_dw(o, 0x40000000u | (g3d_u32)prim << 24 | count); g3d_dw(o, address); }
void g3d_draw_immediate(g3d_out *o, int prim, g3d_u32 count) { g3d_dw(o, 0x20000000u | (g3d_u32)prim << 24 | count); }
void g3d_draw_elements(g3d_out *o, int prim, const unsigned short *ix, g3d_u32 n) {
    g3d_u32 i;
    g3d_dw(o, 0x50000000u | (g3d_u32)prim << 24 | n);
    for (i = 0; i < n; i += 2) g3d_dw(o, ix[i] | (i + 1 < n ? (g3d_u32)ix[i + 1] << 16 : 0));
}
void g3d_clear(g3d_out *o, int color, int depth, int x0, int y0, int x1, int y1) {
    g3d_dw(o, 0x60000000u | (color ? 1u << 24 : 0) | (depth ? 2u << 24 : 0) | (depth == 2 ? 4u << 24 : 0));
    g3d_dw(o, x0 | (g3d_u32)y0 << 16); g3d_dw(o, x1 | (g3d_u32)y1 << 16);
}
void g3d_expand_depth(g3d_out *o, int x0, int y0, int x1, int y1) {
    g3d_dw(o, 0x68000000u); g3d_dw(o, x0 | (g3d_u32)y0 << 16); g3d_dw(o, x1 | (g3d_u32)y1 << 16);
}
void g3d_fence(g3d_out *o, g3d_u32 v) { g3d_dw(o, 0x70000000u); g3d_dw(o, v); }
void g3d_call(g3d_out *o, g3d_u32 a, g3d_u32 n) { g3d_dw(o, 0x80000000u | n); g3d_dw(o, a); }
void g3d_constants(g3d_out *o, int first, int n, const float *v) {
    int i;
    g3d_dw(o, 0x90000000u | (g3d_u32)n << 16 | first);
    for (i = 0; i < 4 * n; i++) g3d_f(o, v[i]);
}
g3d_u32 g3d_vtx_dwords(g3d_u32 f) {
    g3d_u32 n = 3 + (f & 1) + (f & 2 ? 3 : 0) + (f >> 2 & 1) + (f >> 3 & 1);
    if (f >> 4 & 3) n += (f >> 4 & 3) + 1;
    if (f >> 6 & 3) n += (f >> 6 & 3) + 1;
    return n;
}
static g3d_u32 pair(g3d_u32 low, g3d_u32 high) { return (low & 0xffff) | high << 16; }
void g3d_gradients(g3d_out *o, g3d_u32 groups, const short a[2], const short b[2], const short c[2]) {
    g3d_dw(o, 0xc0000000u | groups);
    g3d_dw(o, pair(a[0], a[1])); g3d_dw(o, pair(b[0], b[1])); g3d_dw(o, pair(c[0], c[1]));
}
void g3d_pixels(g3d_out *o, int x, int y, int n, const g3d_u32 *color, const unsigned short *z) {
    g3d_dw(o, 0xd0000000u | (n == 2 ? 1 : 0) | (color ? 2 : 0) | (z ? 4 : 0));
    g3d_dw(o, pair(x, y));
    if (color) { g3d_dw(o, color[0]); if (n == 2) g3d_dw(o, color[1]); }
    if (z) g3d_dw(o, pair(z[0], n == 2 ? z[1] : 0));
}
void g3d_fog_table(g3d_out *o, const unsigned short *e) {
    int i;
    g3d_dw(o, 0xb0402000u);
    for (i = 0; i < 64; i++) g3d_dw(o, e[i]);
}

void g3d_target(g3d_out *o, g3d_u32 color, int pitch, int bpp, g3d_u32 depth, int w, int h) {
    g3d_reg(o, G3D_COLOR_BASE, color);
    g3d_reg(o, G3D_COLOR_PITCH, pitch | (bpp == 32 ? 1u << 16 : 0) | (bpp == 15 ? 1u << 17 : 0));
    g3d_reg(o, G3D_Z_BASE, depth);
    g3d_reg(o, G3D_Z_PITCH, (w + 7) / 8);
    g3d_reg(o, G3D_SCISSOR0, 0);
    g3d_reg(o, G3D_SCISSOR1, w | (g3d_u32)h << 16);
}
static int up2(int n) { return n > 2 ? n - 2 : 0; }
int g3d_block_bytes(int f) { return f == G3D_ARGB8888 ? 64 : f <= G3D_ARGB4444 || f == G3D_AL88 ? 32 : f == G3D_DXT1 ? 8 : 16; }
g3d_u32 g3d_level_offset(int f, int lw, int lh, int level, int face) {
    int a = lw - level < 0 ? 0 : lw - level, b = lh - level < 0 ? 0 : lh - level;
    return ((1u << (up2(a) + up2(b))) + ((g3d_u32)face << (up2(lw) + up2(lh) + 1))) * g3d_block_bytes(f);
}
g3d_u32 g3d_texture_bytes(int f, int lw, int lh, int cube) { return (cube ? 12u : 2u) * g3d_block_bytes(f) << (up2(lw) + up2(lh)); }
int g3d_max_level(int lw, int lh) { return up2(lw > lh ? lw : lh); }
void g3d_tile_level(void *level, const void *texels, int f, int w, int h) {
    int bytes = g3d_block_bytes(f) / 16, bw = (w + 3) / 4, x, y;
    for (y = 0; y < h; y++)
        for (x = 0; x < w; x += 4)
            memcpy((char *)level + (((y >> 2) * bw + (x >> 2)) * 16 + (y & 3) * 4) * bytes, (const char *)texels + (y * w + x) * bytes,
                   (w - x < 4 ? w - x : 4) * bytes);
}
void g3d_texture(g3d_out *o, int unit, g3d_u32 address, g3d_u32 mode, int bias16) {
    g3d_dw(o, 0x10030000u | (G3D_TEX0 + 4 * unit));
    g3d_dw(o, address); g3d_dw(o, mode); g3d_dw(o, bias16 & 255);
}

void g3d_stage(g3d_out *o, int n, g3d_u32 rgbin, g3d_u32 ain, g3d_u32 rgbout, g3d_u32 aout) {
    g3d_dw(o, 0x10040000u | (n == 2 ? G3D_COMB2 : G3D_COMB + 4 * n));
    g3d_dw(o, rgbin); g3d_dw(o, ain); g3d_dw(o, rgbout); g3d_dw(o, aout);
}
void g3d_final(g3d_out *o, g3d_u32 abcd, int e, int f, int g, int stages) {
    g3d_dw(o, 0x10020000u | G3D_FINAL0);
    g3d_dw(o, abcd); g3d_dw(o, G3D_IN(e, f, g, stages - 1));
}
static void tex_stage(g3d_out *o, int n, int src, int tex, int op) {
    g3d_u32 c = src, a = src | G3D_ALPHA, t = tex, ta = tex | G3D_ALPHA, out = G3D_OUT(0, 0, G3D_SPARE0);
    switch (op) {
    case G3D_TEX_REPLACE: g3d_stage(o, n, G3D_IN(t, G3D_ONE, 0, 0), G3D_IN(ta, G3D_ONE, 0, 0), out, out); break;
    case G3D_TEX_MODULATE: g3d_stage(o, n, G3D_IN(t, c, 0, 0), G3D_IN(ta, a, 0, 0), out, out); break;
    case G3D_TEX_MODULATE2: g3d_stage(o, n, G3D_IN(t, c, 0, 0), G3D_IN(ta, a, 0, 0), out | G3D_X2, out); break;
    case G3D_TEX_ADD: g3d_stage(o, n, G3D_IN(t, G3D_ONE, c, G3D_ONE), G3D_IN(ta, a, 0, 0), out, out); break;
    case G3D_TEX_DECAL: g3d_stage(o, n, G3D_IN(t, ta, c, ta | G3D_INVERT), G3D_IN(a, G3D_ONE, 0, 0), out, out); break;
    default: g3d_stage(o, n, G3D_IN(c, G3D_ONE, 0, 0), G3D_IN(a, G3D_ONE, 0, 0), out, out); break;
    }
}
void g3d_combine(g3d_out *o, int t0, int t1, int specular, int fog) {
    int out = specular ? G3D_SUM : G3D_SPARE0;
    tex_stage(o, 0, G3D_PRIMARY, G3D_T0, t0);
    if (t1) tex_stage(o, 1, G3D_SPARE0, G3D_T1, t1);
    g3d_final(o, fog ? G3D_IN(G3D_FOGC | G3D_ALPHA, out, G3D_FOGC, 0) : G3D_IN(G3D_ONE, out, 0, 0), 0, 0, G3D_SPARE0 | G3D_ALPHA, t1 ? 2 : 1);
}

void g3d_ins(g3d_program *p, int op, int dst, int mask, g3d_u32 a, g3d_u32 b, g3d_u32 c, int k) {
    g3d_u32 *w = p->w + 3 * p->n++;
    w[0] = (op & 15) | (op & G3D_SAT ? 16u : 0) | (g3d_u32)(dst & 15) << 5 | (g3d_u32)mask << 9 | (g3d_u32)k << 13 |
           (op & G3D_REL ? 1u << 21 : 0) | a << 22;
    w[1] = a >> 10 | b << 4 | c << 18;
    w[2] = 0;
}
void g3d_load(g3d_out *o, g3d_program *p, int at) {
    int i;
    p->w[3 * p->n - 1] |= 1;
    g3d_dw(o, 0xa0000000u | (g3d_u32)p->n << 16 | at);
    for (i = 0; i < 3 * p->n; i++) g3d_dw(o, p->w[i]);
}

#define I(op, dst, mask, a, b, c, k) g3d_ins(&p, op, dst, mask, a, b, c, k)
#define SW(x, s) G3D_S(x, s)
static void position(g3d_program *q) {  /* o0, o1 and r1.w = 1/w from v0 */
    int i;
    for (i = 0; i < 4; i++) g3d_ins(q, G3D_DP4, G3D_O(0), 1 << i, G3D_V(0), G3D_K, G3D_0, i);
    g3d_ins(q, G3D_RCP, G3D_O(1), G3D_W, SW(G3D_R(0), G3D_WWWW), G3D_1, G3D_0, 0);
    g3d_ins(q, G3D_MAD, G3D_O(1), G3D_XYZ, G3D_R(0), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    g3d_ins(q, G3D_MAD, G3D_O(1), G3D_XY, G3D_R(1), G3D_K, SW(G3D_K, G3D_SWZ(2, 3, 3, 3)), 4);
}
void g3d_fixed_function(g3d_out *o, const g3d_ff *f, int at) {
    g3d_program p;
    int i;
    p.n = 0;
    position(&p);
    if (f->texture0) I(G3D_MAD, G3D_O(4), G3D_XYZW, G3D_V(4), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    if (f->texture1) I(G3D_MAD, G3D_O(5), G3D_XYZW, G3D_V(5), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    if (f->reflect0) {                  /* r = 2 (n.e) n - e, e to the camera */
        I(G3D_MAD, 6, G3D_XYZ, G3D_K, G3D_1, G3D_NEG(G3D_V(0)), 14);
        I(G3D_DP3, 7, G3D_XYZ, G3D_V(1), G3D_R(6), G3D_0, 0);
        I(G3D_MAD, 7, G3D_XYZ, G3D_R(7), G3D_2, G3D_0, 0);
        I(G3D_MAD, 7, G3D_XYZ, G3D_R(7), G3D_V(1), G3D_NEG(G3D_R(6)), 0);
        I(G3D_MAD, G3D_O(4), G3D_XYZ, G3D_R(7), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    }
    if (f->fog)                         /* 1 near, 0 far: w * scale + offset */
        I(G3D_MAD | G3D_SAT, G3D_O(3), G3D_W, SW(G3D_R(0), G3D_WWWW), SW(G3D_K, G3D_XXXX), SW(G3D_K, G3D_YYYY), 8);
    if (!f->lights) {
        I(G3D_MAD, G3D_O(2), G3D_XYZW, G3D_V(2), G3D_1, G3D_0, 0);
    } else {
        I(G3D_MAD, 3, G3D_XYZW, G3D_K, G3D_1, G3D_0, 15);
        if (f->specular) {
            I(G3D_MAD, 4, G3D_XYZ, G3D_0, G3D_1, G3D_0, 0);
            I(G3D_MAD, 6, G3D_XYZ, G3D_K, G3D_1, G3D_NEG(G3D_V(0)), 14);
            I(G3D_DP3, 6, G3D_W, G3D_R(6), G3D_R(6), G3D_0, 0);
            I(G3D_RSQ, 6, G3D_W, SW(G3D_R(6), G3D_WWWW), G3D_1, G3D_0, 0);
        }
        for (i = 0; i < f->lights; i++) {
            int k = 32 + 4 * i, last = i == f->lights - 1 && !f->color, dir = G3D_K;
            if (f->positional >> i & 1) {       /* r5 = the direction, r7.w = attenuation */
                I(G3D_MAD, 5, G3D_XYZ, G3D_K, G3D_1, G3D_NEG(G3D_V(0)), k);
                I(G3D_DP3, 5, G3D_W, G3D_R(5), G3D_R(5), G3D_0, 0);
                I(G3D_MAD, 7, G3D_W, SW(G3D_R(5), G3D_WWWW), SW(G3D_K, G3D_XXXX), G3D_1, k + 3);
                I(G3D_RCP, 7, G3D_W, SW(G3D_R(7), G3D_WWWW), G3D_1, G3D_0, 0);
                I(G3D_RSQ, 5, G3D_W, SW(G3D_R(5), G3D_WWWW), G3D_1, G3D_0, 0);
                I(G3D_MAD, 5, G3D_XYZ, G3D_R(5), SW(G3D_R(5), G3D_WWWW), G3D_0, 0);
                I(G3D_DP3 | G3D_SAT, 7, G3D_X, G3D_V(1), G3D_R(5), G3D_0, 0);
                I(G3D_MAD, 7, G3D_X, G3D_R(7), SW(G3D_R(7), G3D_WWWW), G3D_0, 0);
                dir = G3D_R(5);
            } else
                I(G3D_DP3 | G3D_SAT, 7, G3D_X, G3D_V(1), G3D_K, G3D_0, k);
            if (f->specular) {          /* half vector = light + camera, normalized */
                I(G3D_MAD, 5, G3D_XYZ, G3D_R(6), SW(G3D_R(6), G3D_WWWW), dir, k);
                I(G3D_DP3, 5, G3D_W, G3D_R(5), G3D_R(5), G3D_0, 0);
                I(G3D_RSQ, 5, G3D_W, SW(G3D_R(5), G3D_WWWW), G3D_1, G3D_0, 0);
                I(G3D_DP3, 7, G3D_Y, G3D_V(1), G3D_R(5), G3D_0, 0);
                I(G3D_MAD | G3D_SAT, 7, G3D_Y, G3D_R(7), SW(G3D_R(5), G3D_WWWW), G3D_0, 0);
                I(G3D_LOG, 7, G3D_Y, SW(G3D_R(7), G3D_YYYY), G3D_1, G3D_0, 0);
                I(G3D_MAD, 7, G3D_Y, G3D_R(7), SW(G3D_K, G3D_WWWW), G3D_0, 14);
                I(G3D_EXP, 7, G3D_Y, SW(G3D_R(7), G3D_YYYY), G3D_1, G3D_0, 0);
                I(G3D_MAD, 4, G3D_XYZ, SW(G3D_R(7), G3D_YYYY), G3D_K, G3D_R(4), k + 2);
            }
            I(G3D_MAD, last ? G3D_O(2) : 3, last ? G3D_XYZW : G3D_XYZ, SW(G3D_R(7), G3D_XXXX), G3D_K, G3D_R(3), k + 1);
        }
        if (f->color) I(G3D_MAD, G3D_O(2), G3D_XYZW, G3D_R(3), G3D_V(2), G3D_0, 0);
        if (f->specular) I(G3D_MAD, G3D_O(3), G3D_XYZ, G3D_R(4), G3D_1, G3D_0, 0);
    }
    if (f->secondary) I(G3D_MAD, G3D_O(3), f->fog ? G3D_XYZ : G3D_XYZW, G3D_V(3), G3D_1, G3D_0, 0);
    g3d_load(o, &p, at);
}
void g3d_clip_program(g3d_out *o, int at) {
    g3d_program p;
    g3d_u32 t = SW(G3D_R(5), G3D_XXXX), iw = SW(G3D_R(6), G3D_WWWW);
    p.n = 0;
    I(G3D_DP4 | G3D_REL, 5, G3D_X, G3D_V(0), G3D_K, G3D_0, 9);
    I(G3D_DP4 | G3D_REL, 5, G3D_Y, G3D_R(0), G3D_K, G3D_0, 9);
    I(G3D_MAD, 5, G3D_Z, SW(G3D_R(5), G3D_XXXX), G3D_1, G3D_NEG(SW(G3D_R(5), G3D_YYYY)), 0);
    I(G3D_RCP, 5, G3D_Z, SW(G3D_R(5), G3D_ZZZZ), G3D_1, G3D_0, 0);
    I(G3D_MAD, 5, G3D_X, G3D_R(5), SW(G3D_R(5), G3D_ZZZZ), G3D_0, 0);
    I(G3D_MAD, 3, G3D_XYZW, G3D_R(3), SW(G3D_R(0), G3D_WWWW), G3D_0, 0);
    I(G3D_MAD, 4, G3D_XYZW, G3D_R(4), SW(G3D_R(0), G3D_WWWW), G3D_0, 0);
    I(G3D_MAD, 5, G3D_W, G3D_V(0), G3D_1, G3D_0, 0);      /* one input register per instruction */
    I(G3D_MAD, 6, G3D_XYZW, G3D_V(3), SW(G3D_R(5), G3D_WWWW), G3D_0, 0);
    I(G3D_MAD, 7, G3D_XYZW, G3D_R(3), G3D_1, G3D_NEG(G3D_R(6)), 0);
    I(G3D_MAD, 3, G3D_XYZW, G3D_R(7), t, G3D_R(6), 0);
    I(G3D_MAD, 6, G3D_XYZW, G3D_V(4), SW(G3D_R(5), G3D_WWWW), G3D_0, 0);
    I(G3D_MAD, 7, G3D_XYZW, G3D_R(4), G3D_1, G3D_NEG(G3D_R(6)), 0);
    I(G3D_MAD, 4, G3D_XYZW, G3D_R(7), t, G3D_R(6), 0);
    I(G3D_MAD, 7, G3D_XYZW, G3D_R(1), G3D_1, G3D_NEG(G3D_V(1)), 0);
    I(G3D_MAD, 1, G3D_XYZW, G3D_R(7), t, G3D_V(1), 0);
    I(G3D_MAD, 7, G3D_XYZW, G3D_R(2), G3D_1, G3D_NEG(G3D_V(2)), 0);
    I(G3D_MAD, 2, G3D_XYZW, G3D_R(7), t, G3D_V(2), 0);
    I(G3D_MAD, 7, G3D_XYZW, G3D_R(0), G3D_1, G3D_NEG(G3D_V(0)), 0);
    I(G3D_MAD, G3D_O(0), G3D_XYZW, G3D_R(7), t, G3D_V(0), 0);
    I(G3D_RCP, 6, G3D_W, SW(G3D_R(0), G3D_WWWW), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(5), G3D_XYZW, G3D_R(4), iw, G3D_0, 0);
    I(G3D_MAD, G3D_O(4), G3D_XYZW, G3D_R(3), iw, G3D_0, 0);
    I(G3D_MAD, G3D_O(3), G3D_XYZW, G3D_R(2), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(2), G3D_XYZW, G3D_R(1), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(1), G3D_XYZ, G3D_R(0), iw, G3D_0, 0);
    I(G3D_MAD, G3D_O(1), G3D_W, iw, G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(1), G3D_XY, G3D_R(1), G3D_K, SW(G3D_K, G3D_SWZ(2, 3, 3, 3)), 4);
    g3d_load(o, &p, at);
}
void g3d_screen_program(g3d_out *o, int at) {
    g3d_program p;
    p.n = 0;
    I(G3D_MAD, G3D_O(1), G3D_XYZW, G3D_V(0), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(2), G3D_XYZW, G3D_V(2), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(3), G3D_XYZW, G3D_V(3), G3D_1, G3D_0, 0);
    I(G3D_MAD, G3D_O(4), G3D_XYZW, G3D_V(4), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    I(G3D_MAD, G3D_O(5), G3D_XYZW, G3D_V(5), SW(G3D_R(1), G3D_WWWW), G3D_0, 0);
    g3d_load(o, &p, at);
}
void g3d_viewport(g3d_out *o, int x, int y, int w, int h) {
    float v[4];
    v[0] = w * 0.5f; v[1] = -h * 0.5f; v[2] = x + w * 0.5f; v[3] = y + h * 0.5f;
    g3d_constants(o, 4, 1, v);
}
void g3d_init(g3d_out *o) {
    static const float planes[20] = {0, 0, 1, 0, 1, 0, 0, 2, -1, 0, 0, 2, 0, 1, 0, 2, 0, -1, 0, 2};
    g3d_clip_program(o, 448);
    g3d_screen_program(o, 480);
    g3d_constants(o, 9, 5, planes);
    g3d_reg(o, G3D_CLIP_PC, 448);
    g3d_reg(o, G3D_RASTER, 0);
    g3d_reg(o, G3D_ZMODE, 1u | G3D_LESS << 1 | 16u);
    g3d_reg(o, G3D_STENCIL0, 0);
    g3d_reg(o, G3D_STENCIL1, 0xffff);
    g3d_reg(o, G3D_BLEND, G3D_WRITE_ALL);
    g3d_reg(o, G3D_ZOFFSET, 0);
    g3d_reg(o, G3D_TEX0 + 1, 0);
    g3d_reg(o, G3D_TEX1 + 1, 0);
    g3d_reg(o, G3D_TEX0 + 3, 0);
    g3d_reg(o, G3D_TEX1 + 3, 0);
    g3d_reg(o, G3D_FOG, 0);
    g3d_combine(o, 0, 0, 0, 0);
}
void g3d_mul(float *r, const float *a, const float *b) {
    float t[16];
    int i, j;
    for (i = 0; i < 4; i++) for (j = 0; j < 4; j++)
        t[4 * i + j] = a[4 * i] * b[j] + a[4 * i + 1] * b[4 + j] + a[4 * i + 2] * b[8 + j] + a[4 * i + 3] * b[12 + j];
    memcpy(r, t, sizeof t);
}
/* Looking along -z; depth 0 to just below 1. */
void g3d_perspective(float *m, float fovy, float aspect, float n, float f) {
    float c = (float)(cos(fovy / 2) / sin(fovy / 2)), k = 0.9999999f;
    memset(m, 0, 16 * sizeof *m);
    m[0] = c / aspect; m[5] = c; m[10] = k * f / (n - f); m[11] = k * n * f / (n - f); m[14] = -1;
}
