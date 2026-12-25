/* What the Voodoo Graphics' pixel registers become in the core's: the
 * reference for the hardware that does the same (rtl/video/voodoo). Plain
 * selections of bits, no arithmetic. g3d_voodoo_combine_tb.cpp compares the
 * outcome with the Voodoo's formulas.
 *
 *   texture unit 0's combine   a general stage, texture 0 -> texture 0. Left
 *                              out if it only passes the texture on
 *   colour and alpha combine   the last general stage -> spare 0
 *   fog                        the final combiner
 *
 * (other - local) * f + add is A * B + C * D + E with A = other, B = D = f,
 * C = -local, E = add. The Voodoo's f + 1 of 256 steps is up(f) or
 * 256 - up(f), so results can be a step off. An inverted output stays as it
 * is in its register; whoever reads it inverts it.
 *
 * Interpolated depth as a combiner input or as the fog's alpha: the
 * translator gives the bits 27-20 of Z (its integer part's upper byte) to all
 * three secondary colours, `z_as_color` says when.
 */
#ifndef G3D_VOODOO_COMBINE_H
#define G3D_VOODOO_COMBINE_H
#include <string.h>

typedef struct {                        /* the Voodoo's registers */
    unsigned fbzColorPath, fogMode, alphaMode, fbzMode, textureMode;        /* unit 0's */
    unsigned color0, color1, fogColor, chromaKey;
    int texture_id;                     /* trexInit1 bit 18: the unit delivers tmuConfig, blue, for its detection */
    unsigned tmuConfig;
    int cpu_pixels;                     /* for pixels from the frame buffer aperture with the pipeline on: they are the interpolated
                                         * colour, c_other and a_other whatever is selected, and there is no texture */
} g3d_voodoo_regs;

typedef struct {                        /* the core's */
    unsigned comb[3][4];                /* 20-23, 24-27, 18-1B: inputs rgb, alpha, outputs rgb, alpha */
    unsigned final0, final1, const0, const1, fog, key;      /* 28 29 2A 2B 2C 2D */
    unsigned blend;                     /* 0A */
    unsigned detail;                    /* TEXn+3 bits 20 (the factor is the detail's) and 19 (flip) */
    int texture;                        /* the texture is read at all; otherwise the unit can stay off */
    int primary, z_as_color;            /* attributes needed: colour and alpha, Z as the secondary colour */
    unsigned missing;                   /* what the core cannot do, see below */
} g3d_voodoo_pixel;

/* Bits of `missing`; what happens instead */
#define G3D_VM_TWO_FACTORS 1u           /* colour takes LOD, alpha LOD fraction or the other way round: both take the colour's */
#define G3D_VM_TRILINEAR 2u             /* the factor changes sides at odd levels, but is not the LOD's: it does not change */
#define G3D_VM_OVERRIDE 4u              /* localselect_override with the interpolated colour as c_other as well: it is overridden, too */
#define G3D_VM_INVERTED 8u              /* the alpha mask or the override look at an inverted texture alpha: they see it as it was. Or
                                         * the override is on for pixels from the CPU: none */
#define G3D_VM_BEFORE_FOG 16u           /* blending with the colour before fog, with fog on: the colour after it */
#define G3D_VM_ALPHA_PLANES 32u         /* destination alpha is 1 */
#define G3D_VM_FOG_W 64u                /* the integer part of W as the fog's alpha (Voodoo 2): Z is taken */
#define G3D_VM_DITHER_SUB 128u          /* dither subtraction: none */
#define G3D_VM_ID_FOG 256u              /* texture_id with fog on: no fog */

/* An input: source, | 16 alpha for all channels, | 0x20 256 - x, | 0xe0 -x.
 * In the alpha part, a source without 16 is its blue. */
enum { VS_ZERO = 0, VS_C0 = 1, VS_C1 = 2, VS_FOG = 3, VS_ITER = 4, VS_Z = 5, VS_T0 = 8, VS_T1 = 9, VS_OUT = 12,
       VS_A = 0x10, VS_FACTOR0 = 0x15, VS_INV = 0x20, VS_NEG = 0xe0 };
#define VI(a, b, c, d) ((unsigned)(a) | (unsigned)(b) << 8 | (unsigned)(c) << 16 | (unsigned)(d) << 24)

static g3d_voodoo_pixel g3d_voodoo_map(const g3d_voodoo_regs *v) {
    g3d_voodoo_pixel p;
    const unsigned cp = v->fbzColorPath, tm = v->textureMode, fm = v->fogMode, am = v->alphaMode, fz = v->fbzMode;
#define B(r, n) ((r) >> (n) & 1)
    unsigned tex_inv_c = 0, tex_inv_a = 0, texrgb, texa, stage = 0;
    memset(&p, 0, sizeof p);

    /* ------------------------------------------------- texture combine
     * c_other and a_other are unit 1's, that is 0 with one unit. For the
     * Voodoo 2, A is VS_T1 (VS_T1 | VS_A) unless zero_other, factor 2 is unit
     * 1's alpha, and the stage is needed unless the unit only passes on its own. */
    if (v->texture_id) {
        p.comb[0][0] = VI(0, 0, 0, 0); p.comb[0][1] = VI(0, 0, 0, 0);
        p.comb[0][2] = VS_T0 << 8 | (unsigned)VS_FOG << 24; p.comb[0][3] = VS_T0 << 8;
        stage = 1;
        if (B(fm, 0)) p.missing |= G3D_VM_ID_FOG;
    } else if (B(cp, 27) && !v->cpu_pixels) {
        const unsigned mc = tm >> 14 & 7, ma = tm >> 23 & 7, tri = B(tm, 30);
        const unsigned pass_c = !B(tm, 13) && B(tm, 18) && !B(tm, 20), pass_a = !B(tm, 22) && (B(tm, 27) || B(tm, 28)) && !B(tm, 29);
        static const unsigned factor_c[8] = {0, VS_T0, VS_T1 | VS_A, VS_T0 | VS_A, VS_FACTOR0, VS_FACTOR0, 0, 0};
        static const unsigned factor_a[8] = {0, VS_T0 | VS_A, VS_T1 | VS_A, VS_T0 | VS_A, VS_FACTOR0, VS_FACTOR0, 0, 0};
        const unsigned fc = factor_c[mc] ^ (B(tm, 17) ? 0 : VS_INV), fa = factor_a[ma] ^ (B(tm, 26) ? 0 : VS_INV);
        const int lod_c = B(tm, 13) && (mc == 4 || mc == 5), lod_a = B(tm, 22) && (ma == 4 || ma == 5);
        tex_inv_c = B(tm, 20); tex_inv_a = B(tm, 29);
        stage = !(pass_c && pass_a);
        if (stage) {
            p.comb[0][0] = VI(0, fc, B(tm, 13) ? VS_T0 | VS_NEG : 0, fc);
            p.comb[0][1] = VI(0, fa, B(tm, 22) ? VS_T0 | VS_A | VS_NEG : 0, fa);
            p.comb[0][2] = VS_T0 << 8 | (B(tm, 18) ? (unsigned)VS_T0 : B(tm, 19) ? (unsigned)(VS_T0 | VS_A) : 0u) << 24;
            p.comb[0][3] = VS_T0 << 8 | (B(tm, 27) || B(tm, 28) ? VS_T0 | VS_A : 0u) << 24;
        }
        p.detail = (lod_c ? mc == 4 : ma == 4) << 20 | tri << 19;
        if (lod_c && lod_a && mc != ma) p.missing |= G3D_VM_TWO_FACTORS;
        if (tri && ((B(tm, 13) && !lod_c) || (B(tm, 22) && !lod_a))) p.missing |= G3D_VM_TRILINEAR;
    }
    texrgb = VS_T0 | (tex_inv_c ? VS_INV : 0);
    texa = VS_T0 | VS_A | (tex_inv_a ? VS_INV : 0);
    if (v->cpu_pixels) { texrgb = VS_ITER; texa = VS_ITER | VS_A; }

    /* ------------------------------------------------- colour, alpha combine
     * rgbselect and aselect 3 are pixels from the CPU as well. */
    {
        unsigned *s = p.comb[stage];
        const unsigned rs = v->cpu_pixels ? 3 : cp & 3, as = v->cpu_pixels ? 3 : cp >> 2 & 3, ls = cp >> 5 & 3, mc = cp >> 10 & 7, ma = cp >> 19 & 7;
        const unsigned override = B(cp, 7);
        const unsigned cother = rs == 1 ? texrgb : rs == 2 ? (unsigned)VS_C1 : (unsigned)VS_ITER;
        const unsigned aother = as == 1 ? texa : as == 2 ? (unsigned)(VS_C1 | VS_A) : (unsigned)(VS_ITER | VS_A);
        const unsigned clocal = !override && B(cp, 4) ? VS_C0 : VS_ITER;
        const unsigned alocal = ls == 1 ? VS_C0 | VS_A : ls == 2 ? VS_Z : VS_ITER | VS_A;      /* (Z: every channel has it) */
        const unsigned factor_c[8] = {0, clocal, aother, alocal, texa, texrgb, 0, 0};
        const unsigned factor_a[8] = {0, alocal, aother, alocal, texa, 0, 0, 0};
        const unsigned fc = factor_c[mc] ^ (B(cp, 13) ? 0 : VS_INV), fa = factor_a[ma] ^ (B(cp, 22) ? 0 : VS_INV);
        const unsigned add = cp >> 14 & 3;
        const unsigned masked = B(fz, 13), keyed = B(fz, 1);
        const int blends = B(am, 4) && !((am >> 8 & 15) == 4 && (am >> 12 & 15) == 0);
        unsigned uses[12], i;
        s[0] = VI(B(cp, 8) ? 0 : cother, fc, B(cp, 9) ? clocal | VS_NEG : 0, fc);
        s[1] = VI(B(cp, 17) ? 0 : aother, fa, B(cp, 18) ? alocal | VS_NEG : 0, fa);
        s[2] = VS_OUT << 8 | (add == 1 ? clocal : add == 2 ? alocal : 0u) << 24;
        s[3] = VS_OUT << 8 | (B(cp, 23) || B(cp, 24) ? alocal : 0u) << 24;
        if (override && rs != 1 && rs != 2 && (!B(cp, 8) || keyed)) p.missing |= G3D_VM_OVERRIDE;

        /* -------------------------------------------------------------- fog */
        {
            const unsigned on = B(fm, 0) && !v->texture_id, constant = on && B(fm, 5), mix = on && !constant;
            const unsigned from = fm >> 3 & 3;
            const unsigned a = from == 0 ? VS_FOG | VS_A : from == 1 ? VS_ITER | VS_A : VS_Z;
            const unsigned color = VS_OUT | (B(cp, 16) ? VS_INV : 0);
            p.final0 = VI(mix ? a : 0, mix && !B(fm, 1) ? VS_FOG : 0, mix && B(fm, 2) ? 0 : color, constant ? VS_FOG : 0);
            p.fog = (v->texture_id ? v->tmuConfig & 255 : v->fogColor & 0xffffff) | (unsigned)(mix && from == 0) << 24;
            if (mix && from == 3) p.missing |= G3D_VM_FOG_W;
            uses[8] = p.final0 & 255;
        }
        /* The final combiner's alpha is spare 0's. */
        p.final1 = (unsigned)(VS_OUT | VS_A | (B(cp, 25) ? VS_INV : 0)) << 16 | stage << 24 | 1u << 26 | override << 27;
        p.const0 = v->color0; p.const1 = v->color1;

        /* ------------------------------------------- chroma key, alpha mask */
        p.key = ((v->chromaKey & 0xffffff) ^ (rs == 1 && tex_inv_c ? 0xffffff : 0)) | keyed << 24 | masked << 25 |
                (rs == 3 ? 0 : rs) << 26 | (as == 3 ? 0 : as) << 28;
        if ((tex_inv_a && ((masked && as == 1) || override)) || (v->cpu_pixels && override)) p.missing |= G3D_VM_INVERTED;

        /* ------------------------------------- alpha test, blending, dither */
        {
            /*                                 0  As C  Ad 1  -As -C -Ad                     saturate: min(As, 1 - 1) */
            static const unsigned src[16] = {0, 4, 8, 6, 1, 5, 9, 7, 0, 0, 0, 0, 0, 0, 0, 0};
            static const unsigned dst[16] = {0, 4, 2, 6, 1, 5, 3, 7, 0, 0, 0, 0, 0, 0, 0, 2};
            const unsigned sf = am >> 8 & 15, df = am >> 12 & 15;
            p.blend = (unsigned)blends | (keyed | masked) << 1 | 1u << 2 | B(fz, 11) << 3 | src[sf] << 4 | dst[df] << 8 | B(fz, 8) << 12 |
                      (B(fz, 9) ? 15u : 0) << 16 | B(am, 0) << 20 | (am >> 1 & 7) << 21 | (am >> 24) << 24;
            if (blends && df == 15 && B(fm, 0)) p.missing |= G3D_VM_BEFORE_FOG;
            if (B(fz, 18)) p.missing |= G3D_VM_ALPHA_PLANES;
            if (blends && B(fz, 19)) p.missing |= G3D_VM_DITHER_SUB;
        }

        /* ------------------------------------------------ what all this reads */
        for (i = 0; i < 4; i++) { uses[i] = s[0] >> (8 * i) & 255; uses[4 + i] = s[1] >> (8 * i) & 255; }
        uses[9] = s[2] >> 24; uses[10] = s[3] >> 24; uses[11] = 0;
        for (i = 0; i < 12; i++) {
            p.texture |= (uses[i] & 15) == VS_T0;
            p.primary |= (uses[i] & 15) == VS_ITER;
            p.z_as_color |= (uses[i] & 31) == VS_Z;     /* (with 16: the factor) */
        }
        p.texture |= override || (keyed && rs == 1) || (masked && as == 1);
        p.primary |= (keyed && rs != 1 && rs != 2) || (masked && as != 1 && as != 2);
        p.texture = p.texture && B(cp, 27) && !v->texture_id;
    }
#undef B
    return p;
}
#endif
