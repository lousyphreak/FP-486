// Databook model of the S3d engine's 3D unit: 3D lines and the five
// triangle commands (DB019-B 15.4.5-15.4.8, 19.4), drawn straight into
// video memory. It is the specification virge_s3d.sv is tested against,
// written the way the hardware works: a walker that produces one run of
// pixels per scan line with its attributes stepped to the first pixel, then
// each pixel through Z, texture, generation, lighting, fog and alpha
// blending (figure 15-7) into the destination format.
//
// The structure and arithmetic follow 86Box's tri() and tex_sample_*()
// (vid_s3_virge.c), which have run a lot of real software, except where
// the databook says otherwise or 86Box leaves something out:
//
//   - Z is S16.15 in the start, the X delta and the Y delta (19.4), and
//     the 16-bit Z is the integer part, 0 when negative. 86Box doubles
//     the start only.
//   - ZB COMP 000b with normal Z buffering disables Z buffering (15.4.6:
//     "z-buffering is effectively disabled"): no Z read or write, every
//     pixel drawn. 86Box draws nothing.
//   - MUX buffering (15.4.7), which 86Box treats as no Z buffering. The
//     Z word is the destination's 16-bit word at the pixel (destination
//     base and stride, 2 bytes per pixel whatever the destination format,
//     which the databook restricts to 16 bpp); bit 15 set marks a Z value,
//     held as Z bits 15-1. Z pass: a colour word, or a Z word the compare
//     passes against, takes the source Z if ZUP is set; nothing else is
//     drawn. Draw pass: only pixels whose word is a Z value equal to the
//     source's are coloured.
//   - 8 bpp destinations (86Box draws nothing) take the blue channel, as
//     a palette index sits in the blue byte of every colour register
//     (19.3); a palettized texel decodes to (0, 0, index).
//   - Texel formats 3-7 (86Box decodes them as ARGB1555). Blend4 values
//     are filtered first and generate their colour after (15.4.8.2): a
//     Blend4 texel decodes to t * 17 in red, green and blue, and generation
//     makes COLOR0 + (COLOR1 - COLOR0) * f / 255 (rounded towards zero)
//     from the filtered value f. Alpha4/Blend4 holds alpha in the high
//     nibble. YU/YV texels are 16 bits, Y in the low byte, U in the high
//     byte of the even word of a doubleword and V in the odd one, converted
//     with the BT.601 equations.
//   - M2TPP and M8TPP filter between levels D and D + 1 (15.4.8.1); 86Box
//     uses level D only. The integer part of D picks level s - D, bits
//     26-19 weigh the next smaller level: c + ((c' - c) * frac >> 8).
//     V2TPP filters texels 1 and 3 (one above the other). The reserved
//     filter 111b filters like 4TPP.
//   - Flat (not mipmapped) textures step rows by the SOURCE STRIDE of
//     DEST_SRC_STR (19.4); 86Box uses 2^s texels.
//   - Without TWE, a sample whose U or V lies outside [0, 1) takes the
//     border colour (TEX_BDR_CLR, in the texel format); the neighbours of
//     an inside sample wrap like texel addresses do. 86Box tests each tap
//     for -1 <= U, V < 0 only.
//   - Fog (bit 17) applies to textured triangles only, and not with source
//     alpha blending (19.4: "not available for Gouraud shaded triangles or
//     if source alpha is used for blending"). The fog factor is the source
//     alpha, clamped to 0-255. 86Box fogs everything with the raw alpha.
//   - ABC 11b blends with the source alpha, clamped, before texturing
//     (15.4.8.5); 86Box adds it to the texel alpha in complex reflection.
//     Complex reflection adds the clamped source colour.
//   - Texture blending mode 11b (reserved) acts as decal. 86Box draws
//     nothing.
//   - 3D lines (86Box has none) walk like 2D lines: a run of pixels per
//     scan line from the X accumulator, clamped to END0 on the first scan
//     line and ending past END1 on the last, pixels before END0 or past
//     END1 masked as 86Box's 2D line masks them. Colour, alpha and Z step
//     once per pixel walked, the way drivers (Mesa s3v) compute their
//     deltas: per pixel along the major axis.
//   - Perspective: Q = 2^46 / W (W <= 0: 0; at most 2^31 - 1), then
//     U * Q >> (8 + s), as 86Box does for the DX (the original ViRGE
//     shifts by 12). D is not corrected.
//   - The sub-pixel prestep, X clipping offset and attribute products are
//     exact: A + ((dAdX * p) >> 5) + dAdX * dx in 64 bits, kept to 32.
//     86Box wraps the product at 32 bits first. All accumulators are 32
//     bits and wrap.
//   - Colour starts are S8.7, sign extended (86Box zero extends them).
//   - A destination format above 010b (reserved) draws nothing, nor do
//     the reserved 3D commands.
//   - Fog and alpha blending divide by 255 exactly, as 86Box does.
//
// Memory wraps at 4 MiB, byte by byte. Scan lines go up from TYS: rows
// are dest_base + y * stride for y counting down past 0.
#include "virge_s3d_model.h"
#include <stdio.h>

#define VRAM_MASK 0x3fffffu

typedef struct { int r, g, b, a; } rgba_t;
typedef struct { int32_t r, g, b, a, z, u, v, w, d; } attr_t;

typedef struct {
    uint8_t *vram;
    const struct s3d_model_regs *regs;
    uint32_t cmd;
    int command, bytes, textured, lit, persp;
    uint32_t dest_base, dest_stride;
    uint32_t zb_base, zb_stride;    // the Z words: Z buffer, or the destination for MUX
    int hc, clip_l, clip_r, clip_t, clip_b;
    int zmode, zcomp, zup, ztest;
    int fog, abc;
    rgba_t fog_color;
    // Texture.
    int tex_fmt, tex_bytes, filter, s, wrap, blend_mode;
    uint32_t level_base[16];
    uint32_t flat_stride;
    int32_t tbu, tbv;
    uint32_t tex_bdr;
    rgba_t color0, color1;
} ctx_t;

static uint32_t rd(const ctx_t *c, uint32_t a, int n) {
    uint32_t v = 0;
    for (int i = 0; i < n; i++) v |= (uint32_t) c->vram[(a + (uint32_t) i) & VRAM_MASK] << (8 * i);
    return v;
}

static void wr(const ctx_t *c, uint32_t a, int n, uint32_t v) {
    for (int i = 0; i < n; i++) c->vram[(a + (uint32_t) i) & VRAM_MASK] = (uint8_t) (v >> (8 * i));
}

static int clamp8(int32_t x) { return x < 0 ? 0 : x > 255 ? 255 : x; }

// x / 255 for 0 <= x <= 65025, as the hardware does it.
static int div255(int x) { return (x + 1 + (x >> 8)) >> 8; }

// The product of a 32-bit attribute delta and a step count in 1/32 pixel.
static int32_t step32(int32_t delta, int64_t steps32) {
    return (int32_t) (uint32_t) (((int64_t) delta * steps32) >> 5);
}

static int16_t lo16(uint32_t v) { return (int16_t) (v & 0xffff); }
static int16_t hi16(uint32_t v) { return (int16_t) (v >> 16); }

static int zpass(int comp, uint32_t zs, uint32_t zb) {
    switch (comp) {
        case 0: return 0;
        case 1: return zs > zb;
        case 2: return zs == zb;
        case 3: return zs >= zb;
        case 4: return zs < zb;
        case 5: return zs != zb;
        case 6: return zs <= zb;
        default: return 1;
    }
}

static uint32_t z16(int32_t z) { return z < 0 ? 0 : (uint32_t) z >> 15; }

// ------------------------------------------------------------- texture
static rgba_t decode(const ctx_t *c, uint32_t val, int odd) {
    rgba_t o;
    uint32_t word = odd ? val >> 16 : val & 0xffff;
    switch (c->tex_fmt) {
        case 0:
            o.b = val & 0xff;
            o.g = (val >> 8) & 0xff;
            o.r = (val >> 16) & 0xff;
            o.a = (val >> 24) & 0xff;
            break;
        case 1:
            o.b = (word & 0xf) * 0x11;
            o.g = ((word >> 4) & 0xf) * 0x11;
            o.r = ((word >> 8) & 0xf) * 0x11;
            o.a = ((word >> 12) & 0xf) * 0x11;
            break;
        case 2:
            o.b = ((word & 0x1f) << 3) | ((word & 0x1c) >> 2);
            o.g = ((word & 0x3e0) >> 2) | ((word & 0x380) >> 7);
            o.r = ((word & 0x7c00) >> 7) | ((word & 0x7000) >> 12);
            o.a = word & 0x8000 ? 255 : 0;
            break;
        case 3:
            o.r = o.g = o.b = (val & 0xf) * 17;
            o.a = ((val >> 4) & 0xf) * 17;
            break;
        case 4:
            o.r = o.g = o.b = (val & 0xf) * 17;
            o.a = 255;
            break;
        case 5:
            o.r = o.g = o.b = ((val >> 4) & 0xf) * 17;
            o.a = 255;
            break;
        case 6:
            o.r = o.g = 0;
            o.b = val & 0xff;
            o.a = 255;
            break;
        default: {
            int y = (int) (word & 0xff) - 16;
            int u = (int) ((val >> 8) & 0xff) - 128;
            int v = (int) ((val >> 24) & 0xff) - 128;
            o.r = clamp8((298 * y + 409 * v + 128) >> 8);
            o.g = clamp8((298 * y - 100 * u - 208 * v + 128) >> 8);
            o.b = clamp8((298 * y + 516 * u + 128) >> 8);
            o.a = 255;
            break;
        }
    }
    return o;
}

// The texel at (ui, vi) of a level. Texels of 2 bytes or less are read as
// part of their doubleword (YU/YV needs both halves).
static rgba_t texel(const ctx_t *c, int level, uint32_t ui, uint32_t vi) {
    uint32_t pitch = c->filter & 4 ? c->flat_stride : (uint32_t) c->tex_bytes << level;
    uint32_t a = c->level_base[level] + vi * pitch + ui * (uint32_t) c->tex_bytes;
    uint32_t dword = rd(c, a & ~3u, 4);
    uint32_t val = c->tex_bytes == 4 ? dword : c->tex_bytes == 2 ? dword : (dword >> (8 * (a & 3))) & 0xff;
    return decode(c, val, c->tex_bytes == 2 && (a & 2));
}

// Taps: 1 nearest, 2 the texel and the one below (V2TPP), 4 bilinear.
static rgba_t sample_level(const ctx_t *c, int level, int32_t u, int32_t v, int taps) {
    if (!c->wrap && ((uint32_t) (u | v) & 0xf8000000u)) return decode(c, c->tex_bdr, 0);
    int shift = 27 - level;
    uint32_t m = (1u << level) - 1;
    uint32_t ui = (uint32_t) (u >> shift) & m, vi = (uint32_t) (v >> shift) & m;
    int du = (u >> (shift - 8)) & 0xff, dv = (v >> (shift - 8)) & 0xff;
    rgba_t t0 = texel(c, level, ui, vi), o;
    if (taps == 1) return t0;
    rgba_t t2 = texel(c, level, ui, (vi + 1) & m);
    if (taps == 2) {
        o.r = (t0.r * (256 - dv) + t2.r * dv) >> 8;
        o.g = (t0.g * (256 - dv) + t2.g * dv) >> 8;
        o.b = (t0.b * (256 - dv) + t2.b * dv) >> 8;
        o.a = (t0.a * (256 - dv) + t2.a * dv) >> 8;
        return o;
    }
    rgba_t t1 = texel(c, level, (ui + 1) & m, vi);
    rgba_t t3 = texel(c, level, (ui + 1) & m, (vi + 1) & m);
    int w0 = (256 - du) * (256 - dv), w1 = du * (256 - dv), w2 = (256 - du) * dv, w3 = du * dv;
    o.r = (t0.r * w0 + t1.r * w1 + t2.r * w2 + t3.r * w3) >> 16;
    o.g = (t0.g * w0 + t1.g * w1 + t2.g * w2 + t3.g * w3) >> 16;
    o.b = (t0.b * w0 + t1.b * w1 + t2.b * w2 + t3.b * w3) >> 16;
    o.a = (t0.a * w0 + t1.a * w1 + t2.a * w2 + t3.a * w3) >> 16;
    return o;
}

// Q = 2^46 / W for the perspective correction.
static int64_t reciprocal(int32_t w) {
    if (w <= 0) return 0;
    int64_t q = ((int64_t) 1 << 46) / w;
    return q > 0x7fffffff ? 0x7fffffff : q;
}

static int generate(int c0, int c1, int f) {
    int p = (c1 - c0) * f;
    return c0 + (p >= 0 ? div255(p) : -div255(-p));
}

static rgba_t sample(const ctx_t *c, const attr_t *at) {
    int32_t u, v;
    if (c->persp) {
        int64_t q = reciprocal(at->w);
        u = (int32_t) (uint32_t) (((int64_t) at->u * q) >> (8 + c->s)) + c->tbu;
        v = (int32_t) (uint32_t) (((int64_t) at->v * q) >> (8 + c->s)) + c->tbv;
    } else {
        u = (int32_t) ((uint32_t) at->u + (uint32_t) c->tbu);
        v = (int32_t) ((uint32_t) at->v + (uint32_t) c->tbv);
    }
    int level = c->s, frac = 0;
    if (!(c->filter & 4) && at->d >= 0) {
        level = c->s - ((at->d >> 27) & 0xf);
        frac = (at->d >> 19) & 0xff;
        if (level < 0) {
            level = 0;
            frac = 0;
        }
    }
    int taps = c->filter & 2 ? 4 : c->filter == 5 ? 2 : 1;
    rgba_t o = sample_level(c, level, u, v, taps);
    if (!(c->filter & 4) && (c->filter & 1) && level > 0 && frac) {
        rgba_t o2 = sample_level(c, level - 1, u, v, taps);
        o.r += ((o2.r - o.r) * frac) >> 8;
        o.g += ((o2.g - o.g) * frac) >> 8;
        o.b += ((o2.b - o.b) * frac) >> 8;
        o.a += ((o2.a - o.a) * frac) >> 8;
    }
    if (c->tex_fmt >= 3 && c->tex_fmt <= 5) {
        int f = o.b;
        o.r = generate(c->color0.r, c->color1.r, f);
        o.g = generate(c->color0.g, c->color1.g, f);
        o.b = generate(c->color0.b, c->color1.b, f);
    }
    return o;
}

// --------------------------------------------------------------- pixel
// One pixel at column x of the rows row_d (destination) and row_z (Z
// words), already clipped.
uint64_t s3d_model_pixels;
uint32_t s3d_model_trace = 0xffffffffu;    // a destination address to trace

static void pixel(const ctx_t *c, int x, uint32_t row_d, uint32_t row_z, const attr_t *at) {
    s3d_model_pixels++;
    uint32_t dest = row_d + (uint32_t) x * (uint32_t) c->bytes;
    uint32_t zaddr = row_z + (uint32_t) x * 2u;
    uint32_t zs = z16(at->z);
    if (dest == s3d_model_trace)
        fprintf(stderr, "model %06x: x %d u %08x v %08x w %08x d %08x r %08x g %08x b %08x a %08x z %08x\n", dest, x,
                (uint32_t) at->u, (uint32_t) at->v, (uint32_t) at->w, (uint32_t) at->d, (uint32_t) at->r,
                (uint32_t) at->g, (uint32_t) at->b, (uint32_t) at->a, (uint32_t) at->z);
    if (c->zmode == 0 && c->ztest) {
        if (!zpass(c->zcomp, zs, rd(c, zaddr, 2))) return;
        if (c->zup) wr(c, zaddr, 2, zs);
    } else if (c->zmode == 1) {
        uint32_t word = rd(c, zaddr, 2);
        if ((word & 0x8000) && !zpass(c->zcomp, zs >> 1, word & 0x7fff)) return;
        if (c->zup) wr(c, zaddr, 2, 0x8000 | (zs >> 1));
        return;
    } else if (c->zmode == 2) {
        uint32_t word = rd(c, zaddr, 2);
        if (!(word & 0x8000) || (word & 0x7fff) != zs >> 1) return;
    }

    rgba_t src = {clamp8(at->r >> 7), clamp8(at->g >> 7), clamp8(at->b >> 7), clamp8(at->a >> 7)};
    rgba_t o = src;
    if (c->textured) {
        o = sample(c, at);
        if (c->lit) {
            switch (c->blend_mode) {
                case 0:
                    o.r = o.r + src.r > 255 ? 255 : o.r + src.r;
                    o.g = o.g + src.g > 255 ? 255 : o.g + src.g;
                    o.b = o.b + src.b > 255 ? 255 : o.b + src.b;
                    break;
                case 1:
                    o.r = (o.r * src.r) >> 8;
                    o.g = (o.g * src.g) >> 8;
                    o.b = (o.b * src.b) >> 8;
                    break;
                default:
                    break;
            }
        }
        if (c->abc == 3) o.a = src.a;
    }
    if (c->fog) {
        int f = src.a;
        o.r = div255(o.r * f + c->fog_color.r * (255 - f));
        o.g = div255(o.g * f + c->fog_color.g * (255 - f));
        o.b = div255(o.b * f + c->fog_color.b * (255 - f));
    }
    if (c->abc & 2) {
        uint32_t d = rd(c, dest, c->bytes);
        rgba_t dc;
        if (c->bytes == 1) {
            dc.r = dc.g = 0;
            dc.b = d;
        } else if (c->bytes == 2) {
            dc.b = ((d & 0x1f) << 3) | ((d & 0x1f) >> 2);
            dc.g = ((d & 0x3e0) >> 2) | ((d & 0x3e0) >> 7);
            dc.r = ((d & 0x7c00) >> 7) | ((d & 0x7c00) >> 12);
        } else {
            dc.b = d & 0xff;
            dc.g = (d >> 8) & 0xff;
            dc.r = (d >> 16) & 0xff;
        }
        int a = o.a;
        o.r = div255(o.r * a + dc.r * (255 - a));
        o.g = div255(o.g * a + dc.g * (255 - a));
        o.b = div255(o.b * a + dc.b * (255 - a));
    }
    switch (c->bytes) {
        case 1: wr(c, dest, 1, (uint32_t) o.b); break;
        case 2: wr(c, dest, 2, (uint32_t) (((o.r >> 3) << 10) | ((o.g >> 3) << 5) | (o.b >> 3))); break;
        default: wr(c, dest, 3, (uint32_t) ((o.r << 16) | (o.g << 8) | o.b)); break;
    }
}

static void attr_add(attr_t *a, const attr_t *d) {
    a->r = (int32_t) ((uint32_t) a->r + (uint32_t) d->r);
    a->g = (int32_t) ((uint32_t) a->g + (uint32_t) d->g);
    a->b = (int32_t) ((uint32_t) a->b + (uint32_t) d->b);
    a->a = (int32_t) ((uint32_t) a->a + (uint32_t) d->a);
    a->z = (int32_t) ((uint32_t) a->z + (uint32_t) d->z);
    a->u = (int32_t) ((uint32_t) a->u + (uint32_t) d->u);
    a->v = (int32_t) ((uint32_t) a->v + (uint32_t) d->v);
    a->w = (int32_t) ((uint32_t) a->w + (uint32_t) d->w);
    a->d = (int32_t) ((uint32_t) a->d + (uint32_t) d->d);
}

// base + delta * steps / 32 for every attribute.
static attr_t attr_step(const attr_t *base, const attr_t *d, int64_t steps32) {
    attr_t a;
    a.r = (int32_t) ((uint32_t) base->r + (uint32_t) step32(d->r, steps32));
    a.g = (int32_t) ((uint32_t) base->g + (uint32_t) step32(d->g, steps32));
    a.b = (int32_t) ((uint32_t) base->b + (uint32_t) step32(d->b, steps32));
    a.a = (int32_t) ((uint32_t) base->a + (uint32_t) step32(d->a, steps32));
    a.z = (int32_t) ((uint32_t) base->z + (uint32_t) step32(d->z, steps32));
    a.u = (int32_t) ((uint32_t) base->u + (uint32_t) step32(d->u, steps32));
    a.v = (int32_t) ((uint32_t) base->v + (uint32_t) step32(d->v, steps32));
    a.w = (int32_t) ((uint32_t) base->w + (uint32_t) step32(d->w, steps32));
    a.d = (int32_t) ((uint32_t) base->d + (uint32_t) step32(d->d, steps32));
    return a;
}

static uint32_t row(uint32_t base, uint32_t stride, int y) {
    return (base + (uint32_t) ((int64_t) y * stride)) & VRAM_MASK;
}

// ------------------------------------------------------------ triangle
static void triangle(const ctx_t *c) {
    const uint32_t *t = c->regs->tri;
    attr_t base = {lo16(t[20]), hi16(t[19]), lo16(t[19]), hi16(t[20]),
                   (int32_t) t[23], (int32_t) t[14], (int32_t) t[13], (int32_t) t[5], (int32_t) t[12]};
    attr_t dx = {lo16(t[16]), hi16(t[15]), lo16(t[15]), hi16(t[16]),
                 (int32_t) t[21], (int32_t) t[8], (int32_t) t[7], (int32_t) t[3], (int32_t) t[6]};
    attr_t dy = {lo16(t[18]), hi16(t[17]), lo16(t[17]), hi16(t[18]),
                 (int32_t) t[22], (int32_t) t[11], (int32_t) t[10], (int32_t) t[4], (int32_t) t[9]};
    int ltr = t[31] >> 31;
    int y = (int) (t[30] & 0x7ff);
    int32_t x1 = (int32_t) t[29], dx1 = (int32_t) t[28];
    for (int half = 0; half < 2; half++) {
        int lines = half ? (int) (t[31] & 0x7ff) : (int) ((t[31] >> 16) & 0x7ff);
        int32_t x2 = (int32_t) (half ? t[25] : t[27]);
        int32_t dx2 = (int32_t) (half ? t[24] : t[26]);
        for (; lines > 0; lines--) {
            int x = (int32_t) ((uint32_t) x1 + 0xfffffu) >> 20;
            int xe = (int32_t) ((uint32_t) x2 + 0xfffffu) >> 20;
            int p = (int) (((uint32_t) x1 - 1) >> 15) & 31;
            if (ltr)
                p = 32 - p;
            else {
                x--;
                xe--;
            }
            int skip = ltr ? x >= xe : x <= xe;
            int clip_dx = 0;
            if (!skip && c->hc) {
                if (y < c->clip_t || y > c->clip_b) skip = 1;
                else if (ltr) {
                    if (x > c->clip_r || xe < c->clip_l) skip = 1;
                    if (xe > c->clip_r) xe = c->clip_r + 1;
                    if (x < c->clip_l) {
                        clip_dx = c->clip_l - x;
                        x = c->clip_l;
                    }
                    if (x >= xe) skip = 1;
                } else {
                    if (x < c->clip_l || xe > c->clip_r) skip = 1;
                    if (xe < c->clip_l) xe = c->clip_l - 1;
                    if (x > c->clip_r) {
                        clip_dx = x - c->clip_r;
                        x = c->clip_r;
                    }
                    if (x <= xe) skip = 1;
                }
            }
            if (!skip) {
                attr_t a = attr_step(&base, &dx, (int64_t) p + 32 * (int64_t) clip_dx);
                uint32_t row_d = row(c->dest_base, c->dest_stride, y);
                uint32_t row_z = row(c->zb_base, c->zb_stride, y);
                for (; x != xe; x += ltr ? 1 : -1) {
                    pixel(c, x, row_d, row_z, &a);
                    attr_add(&a, &dx);
                }
            }
            x1 = (int32_t) ((uint32_t) x1 + (uint32_t) dx1);
            x2 = (int32_t) ((uint32_t) x2 + (uint32_t) dx2);
            attr_add(&base, &dy);
            y--;
        }
    }
}

// ---------------------------------------------------------------- line
static void line(const ctx_t *c) {
    const uint32_t *l = c->regs->l3d;
    attr_t a = {lo16(l[4]), hi16(l[3]), lo16(l[3]), hi16(l[4]), (int32_t) l[7], 0, 0, 0, 0};
    attr_t d = {lo16(l[2]), hi16(l[1]), lo16(l[1]), hi16(l[2]), (int32_t) l[6], 0, 0, 0, 0};
    int end0 = (int) ((l[11] >> 16) & 0x7ff), end1 = (int) (l[11] & 0x7ff);
    int32_t xacc = (int32_t) l[13], ldx = (int32_t) l[12];
    int y = (int) (l[14] & 0x7ff);
    int count = (int) (l[15] & 0x7ff), dir = l[15] >> 31;
    for (int h = count; h > 0; h--) {
        int x = xacc >> 20;
        if (h == count && (dir ? x > end0 : x < end0)) x = end0;
        int new_x = h == 1 ? end1 + (dir ? 1 : -1) : (int32_t) ((uint32_t) xacc + (uint32_t) ldx) >> 20;
        if (!(dir ? x > new_x : x < new_x)) {
            uint32_t row_d = row(c->dest_base, c->dest_stride, y);
            uint32_t row_z = row(c->zb_base, c->zb_stride, y);
            int first = 1;
            do {
                int draw = 1;
                if ((h == count || !first) && (dir ? x < end0 : x > end0)) draw = 0;
                if ((h == 1 || !first) && (dir ? x > end1 : x < end1)) draw = 0;
                if (c->hc && (x < c->clip_l || x > c->clip_r || y < c->clip_t || y > c->clip_b)) draw = 0;
                if (draw) pixel(c, x, row_d, row_z, &a);
                attr_add(&a, &d);
                if (x < new_x) x++;
                else if (x > new_x) x--;
                first = 0;
            } while (x != new_x);
        }
        xacc = (int32_t) ((uint32_t) xacc + (uint32_t) ldx);
        y--;
    }
}

void s3d_model_draw(uint8_t *vram, const struct s3d_model_regs *r) {
    ctx_t c = {0};
    c.vram = vram;
    c.regs = r;
    c.cmd = r->cmd;
    c.command = (c.cmd >> 27) & 15;
    int fmt = (c.cmd >> 2) & 7;
    if (!(c.cmd >> 31) || fmt > 2) return;
    if (c.command != 8 && c.command != 0 && c.command != 1 && c.command != 2 && c.command != 5 &&
        c.command != 6)
        return;
    c.bytes = fmt + 1;
    c.textured = c.command == 1 || c.command == 2 || c.command == 5 || c.command == 6;
    c.lit = c.command == 1 || c.command == 5;
    c.persp = c.command == 5 || c.command == 6;
    c.dest_base = r->dest_base & 0x3ffff8;
    c.dest_stride = (r->stride >> 16) & 0xff8;
    c.hc = (c.cmd >> 1) & 1;
    c.clip_l = (r->clip_lr >> 16) & 0x7ff;
    c.clip_r = r->clip_lr & 0x7ff;
    c.clip_t = (r->clip_tb >> 16) & 0x7ff;
    c.clip_b = r->clip_tb & 0x7ff;
    c.zmode = (c.cmd >> 24) & 3;
    c.zcomp = (c.cmd >> 20) & 7;
    c.zup = (c.cmd >> 23) & 1;
    c.ztest = c.zcomp != 0;
    if (c.zmode == 1 || c.zmode == 2) {
        c.zb_base = c.dest_base;
        c.zb_stride = c.dest_stride;
    } else {
        c.zb_base = r->z_base & 0x3ffff8;
        c.zb_stride = r->z_stride & 0xff8;
    }
    c.abc = (c.cmd >> 18) & 3;
    c.fog = c.textured && ((c.cmd >> 17) & 1) && c.abc != 3;
    c.fog_color.r = (r->fog >> 16) & 0xff;
    c.fog_color.g = (r->fog >> 8) & 0xff;
    c.fog_color.b = r->fog & 0xff;
    if (c.textured) {
        static const int tex_bytes[8] = {4, 2, 2, 1, 1, 1, 1, 2};
        c.tex_fmt = (c.cmd >> 5) & 7;
        c.tex_bytes = tex_bytes[c.tex_fmt];
        c.filter = (c.cmd >> 12) & 7;
        c.s = (c.cmd >> 8) & 15;
        c.wrap = (c.cmd >> 26) & 1;
        c.blend_mode = (c.cmd >> 15) & 3;
        // Levels follow each other from the largest (level s) down.
        uint32_t base = r->tex_base & 0x3ffff8;
        for (int lv = 15; lv >= 0; lv--) {
            c.level_base[lv] = base;
            if (lv <= c.s) base += ((uint32_t) c.tex_bytes << (2 * lv));
        }
        c.flat_stride = r->stride & 0xff8;
        c.tbu = (int32_t) ((r->tri[2] & 0xfffff) << 11);
        c.tbv = (int32_t) ((r->tri[1] & 0xfffff) << 11);
        c.tex_bdr = r->tex_bdr & 0xffffff;
        c.color0 = (rgba_t) {(r->color0 >> 16) & 0xff, (r->color0 >> 8) & 0xff, r->color0 & 0xff, 255};
        c.color1 = (rgba_t) {(r->color1 >> 16) & 0xff, (r->color1 >> 8) & 0xff, r->color1 & 0xff, 255};
    }
    if (c.command == 8) line(&c);
    else triangle(&c);
}
