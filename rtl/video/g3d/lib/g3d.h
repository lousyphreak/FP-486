/* The G3D core's programming interface: command stream builders, the vertex
 * engine's assembler and a fixed-function transform and lighting layer.
 * Plain C89 so that Open Watcom, GCC and the test bench all take it. */
#ifndef G3D_H
#define G3D_H
#ifdef __cplusplus
extern "C" {
#endif
typedef unsigned int g3d_u32;

/* Where the dwords go: a buffer that flush() empties, or the FIFO. */
typedef struct g3d_out {
    g3d_u32 *p, *end;
    void (*flush)(struct g3d_out *);
    g3d_u32 *start;
    void *user;
} g3d_out;
void g3d_dw(g3d_out *o, g3d_u32 v);
void g3d_f(g3d_out *o, float v);

enum {                                  /* registers */
    G3D_COLOR_BASE = 0x00, G3D_COLOR_PITCH, G3D_Z_BASE, G3D_Z_PITCH, G3D_SCISSOR0, G3D_SCISSOR1, G3D_RASTER, G3D_ZMODE,
    G3D_STENCIL0, G3D_STENCIL1, G3D_BLEND, G3D_ZOFFSET, G3D_STIPPLE, G3D_DETAIL0, G3D_DETAIL1, G3D_TEX0 = 0x10, G3D_TEX1 = 0x14, G3D_COMB2 = 0x18,
    G3D_COMB = 0x20, G3D_FINAL0 = 0x28, G3D_FINAL1, G3D_CONST0, G3D_CONST1, G3D_FOG, G3D_KEY, G3D_CLEAR_COLOR = 0x30, G3D_CLEAR_Z,
    G3D_VTX_BASE = 0x40, G3D_VTX_FORMAT, G3D_VS_PC, G3D_CLIP_PC
};
enum { G3D_LIST, G3D_STRIP, G3D_FAN };
enum { G3D_NEVER, G3D_LESS, G3D_EQUAL, G3D_LEQUAL, G3D_GREATER, G3D_NOTEQUAL, G3D_GEQUAL, G3D_ALWAYS };
enum { G3D_ARGB8888, G3D_RGB565, G3D_ARGB1555, G3D_ARGB4444, G3D_L8, G3D_A8, G3D_AL88, G3D_P8, G3D_DXT1, G3D_DXT3, G3D_DXT5, G3D_I8 };
#define G3D_CULL_CW 1u                  /* RASTER */
#define G3D_CULL_CCW 2u
#define G3D_FLAT 4u
#define G3D_LAST_VERTEX 8u              /* flat colour from a triangle's last vertex */
#define G3D_NO_CLIP 16u                 /* vertices only have screen coordinates */
#define G3D_HIZ 32u                     /* the depth surface is in the tile store */
#define G3D_STIPPLED 64u                /* only pixels whose bit in STIPPLE is set: (y & 3) * 8 + (x & 7) */
#define G3D_Z16 32u                     /* ZMODE: 16 bits of depth, in the upper two of the three bytes */
#define G3D_ZFLOAT 64u                  /* depth is 1/w as a float; both further bits also only with G3D_Z16: */
#define G3D_ZBIAS 128u                  /* ZOFFSET's lower half is added */
#define G3D_ZCONST 256u                 /* its upper half is compared instead of the depth */
#define G3D_FOG_TABLE (1u << 24)        /* FOG: alpha from the table, by the pixel's 1/w */
#define G3D_FMT_W 1u                    /* VTX_FORMAT; the stride in dwords is in bits 21-16 */
#define G3D_FMT_NORMAL 2u
#define G3D_FMT_COLOR 4u
#define G3D_FMT_COLOR2 8u
#define G3D_FMT_TEX0(n) (((n) - 1u) << 4)   /* 2 to 4 coordinates */
#define G3D_FMT_TEX1(n) (((n) - 1u) << 6)

void g3d_reg(g3d_out *o, int reg, g3d_u32 v);
void g3d_draw_array(g3d_out *o, int prim, g3d_u32 first, g3d_u32 count);
void g3d_draw_indexed(g3d_out *o, int prim, g3d_u32 address, g3d_u32 count);
void g3d_draw_immediate(g3d_out *o, int prim, g3d_u32 count);     /* the vertices follow */
void g3d_draw_elements(g3d_out *o, int prim, const unsigned short *index, g3d_u32 count);
/* depth: 1, or 2 if the rectangle is the whole surface, which makes it fast. */
void g3d_clear(g3d_out *o, int color, int depth, int x0, int y0, int x1, int y1);
/* Writes the depth of a surface in the tile store out as it is, for the CPU
 * or as a texture. A fence has to follow. */
void g3d_expand_depth(g3d_out *o, int x0, int y0, int x1, int y1);
void g3d_fence(g3d_out *o, g3d_u32 value);
void g3d_call(g3d_out *o, g3d_u32 address, g3d_u32 dwords);
void g3d_constants(g3d_out *o, int first, int vectors, const float *v);
g3d_u32 g3d_vtx_dwords(g3d_u32 format);
/* Triangles with gradients. Behind g3d_gradients come floats, each group first
 * the values at corner a, then the changes a pixel along x, then along y:
 * z w; with G3D_GRAD_COLOR r g b a; G3D_GRAD_COLOR2 the secondary r g b and fog;
 * G3D_GRAD_TEX0 s t q of unit 0; G3D_GRAD_TEX1 of unit 1. What the state uses
 * must be there. Corners are {x, y} in 1/16 pixels. A rectangle goes from a to
 * b along x and to c along y; it has the pixels whose centres are inside. */
#define G3D_GRAD_TEX0 1u
#define G3D_GRAD_TEX1 2u
#define G3D_GRAD_COLOR 4u
#define G3D_GRAD_COLOR2 8u
#define G3D_GRAD_RECT 256u
void g3d_gradients(g3d_out *o, g3d_u32 groups, const short a[2], const short b[2], const short c[2]);
/* One or two pixels beside each other, as the primary colour (ARGB) and 16 bits
 * of depth each; color or z may be missing. 1/w is 1. */
void g3d_pixels(g3d_out *o, int x, int y, int n, const g3d_u32 *color, const unsigned short *z);
/* 64 entries: {change to the next in 1/4 steps, alpha} */
void g3d_fog_table(g3d_out *o, const unsigned short *entries);

/* Surfaces */
void g3d_target(g3d_out *o, g3d_u32 color, int pitch, int bpp, g3d_u32 depth, int width, int height);
/* Texture layout: blocks of 4x4 texels, every level in blocks 2^n to 2^(n+1)-1. */
int g3d_block_bytes(int format);
g3d_u32 g3d_level_offset(int format, int logw, int logh, int level, int face);
g3d_u32 g3d_texture_bytes(int format, int logw, int logh, int cube);
/* Copies a level of whole texels (any uncompressed format) into the layout. */
void g3d_tile_level(void *level, const void *texels, int format, int w, int h);
#define G3D_TEX_MODE(fmt, logw, logh) ((g3d_u32)(fmt) | (g3d_u32)(logw) << 4 | (g3d_u32)(logh) << 8 | 1u << 24)
#define G3D_CLAMP_S (1u << 12)
#define G3D_MIRROR_S (2u << 12)
#define G3D_CLAMP_T (1u << 14)
#define G3D_MIRROR_T (2u << 14)
#define G3D_LINEAR (3u << 16)
#define G3D_MIP_NEAREST (1u << 18)
#define G3D_MIP_LINEAR (2u << 18)
#define G3D_MAXLEVEL(n) ((g3d_u32)(n) << 20)
#define G3D_CUBE (1u << 25)
#define G3D_PROJECTED (1u << 26)
/* TEXn + 3: textures as the Voodoo has them (sim/g3d_voodoo_tex.h). The format is
   its lower 4 bits in TEXn + 1 and G3D_VT_FMT16 here. Limits are 4.2, levels are not blended. */
enum { G3D_RGB332 = 16, G3D_YIQ422, G3D_AI44, G3D_ARGB8332, G3D_AYIQ8422, G3D_AP88 };
#define G3D_VT_FMT16 1u
#define G3D_VT_ON 2u
#define G3D_VT_LOD(min, max) ((g3d_u32)(min) << 2 | (g3d_u32)(max) << 8)
#define G3D_VT_SPLIT (1u << 14)         /* only the even levels are there, or with ODD the odd ones */
#define G3D_VT_ODD (1u << 15)
#define G3D_VT_BANK(n) ((g3d_u32)(n) << 16)
#define G3D_VT_OWN_Q (1u << 18)         /* q is the divisor */
#define G3D_VT_FLIP (1u << 19)          /* the factor is inverted at odd levels */
#define G3D_VT_DETAIL (1u << 20)        /* the factor is the detail's, not the level's fraction */
#define G3D_VT_POSITIVE (1u << 21)      /* coordinates are 0 where the divisor is negative */
int g3d_max_level(int logw, int logh);
void g3d_texture(g3d_out *o, int unit, g3d_u32 address, g3d_u32 mode, int bias16);

/* Register combiners. An input is source | mapping | usage. */
enum { G3D_ZERO, G3D_C0, G3D_C1, G3D_FOGC, G3D_PRIMARY, G3D_SECONDARY, G3D_T0 = 8, G3D_T1, G3D_SPARE0 = 12, G3D_SPARE1,
       G3D_SUM = 14, G3D_EF = 15 };
#define G3D_ALPHA 0x10u
#define G3D_INVERT 0x20u
#define G3D_EXPAND 0x40u
#define G3D_NEGATE 0xe0u
#define G3D_ONE 0x20u                   /* zero, inverted */
#define G3D_IN(a, b, c, d) ((g3d_u32)(a) | (g3d_u32)(b) << 8 | (g3d_u32)(c) << 16 | (g3d_u32)(d) << 24)
#define G3D_OUT(ab, cd, sum) ((g3d_u32)(ab) | (g3d_u32)(cd) << 4 | (g3d_u32)(sum) << 8)
#define G3D_X2 (1u << 12)
#define G3D_X4 (2u << 12)
#define G3D_BIAS (1u << 14)
#define G3D_MUX (1u << 15)
#define G3D_AB_DOT (1u << 16)
#define G3D_CD_DOT (1u << 17)
#define G3D_PLUS(e) ((g3d_u32)(e) << 24) /* an input that is added to the sum */
#define G3D_FACTORS (1u << 26)          /* FINAL1: the textures' factors are the alphas of the secondary colour and spare 1 */
#define G3D_OVERRIDE (1u << 27)         /* from the last general stage on, the primary colour is constant 0 where texture 0's alpha is 128 or more */
#define G3D_KEY_COLOR(rgb, of) ((g3d_u32)(rgb) | 1u << 24 | (g3d_u32)(of) << 26)  /* KEY: pixels to drop. of: 0 primary, 1 texture 0, 2 constant 1 */
#define G3D_KEY_EVEN(of) (1u << 25 | (g3d_u32)(of) << 28)                         /* those with an even alpha */
void g3d_stage(g3d_out *o, int stage, g3d_u32 rgbin, g3d_u32 ain, g3d_u32 rgbout, g3d_u32 aout);
/* rgb = a * b + (1 - a) * c + d, alpha = g; 1 to 3 general stages */
void g3d_final(g3d_out *o, g3d_u32 abcd, int e, int f, int g, int stages);
enum { G3D_TEX_NONE, G3D_TEX_REPLACE, G3D_TEX_MODULATE, G3D_TEX_MODULATE2, G3D_TEX_ADD, G3D_TEX_DECAL };
/* The usual multitexture setups: colour op tex0 op tex1, + specular, + fog. */
void g3d_combine(g3d_out *o, int tex0, int tex1, int specular, int fog);

#define G3D_BLEND_ZERO 0u
#define G3D_BLEND_ONE 1u
#define G3D_BLEND_SRC 2u
#define G3D_BLEND_INV_SRC 3u
#define G3D_BLEND_SRCA 4u
#define G3D_BLEND_INV_SRCA 5u
#define G3D_BLEND_DSTA 6u
#define G3D_BLEND_INV_DSTA 7u
#define G3D_BLEND_DST 8u
#define G3D_BLEND_INV_DST 9u
#define G3D_BLENDING(s, d) (1u | (s) << 4 | (d) << 8)
#define G3D_DITHER (1u << 12)
#define G3D_KILL 2u                     /* what KEY says is dropped */
#define G3D_DITHER_VOODOO (G3D_DITHER | 4u)
#define G3D_DITHER_VOODOO2X2 (G3D_DITHER | 12u)
#define G3D_WRITE_ALL (15u << 16)
#define G3D_ALPHA_TEST(f, ref) (1u << 20 | (g3d_u32)(f) << 21 | (g3d_u32)(ref) << 24)

/* Vertex engine assembler. */
enum { G3D_MAD, G3D_DP3, G3D_DP4, G3D_MIN, G3D_MAX, G3D_SLT, G3D_SGE, G3D_RCP, G3D_RSQ, G3D_LOG, G3D_EXP };
#define G3D_SWZ(x, y, z, w) ((x) | (y) << 2 | (z) << 4 | (w) << 6)
#define G3D_R(n) (0u | (n) << 2 | 0xe4u << 5)       /* temporary */
#define G3D_V(n) (1u | (n) << 2 | 0xe4u << 5)       /* input */
#define G3D_K (2u | 0xe4u << 5)                     /* the instruction's constant */
#define G3D_0 (3u | 0xe4u << 5)
#define G3D_1 (3u | 1u << 2 | 0xe4u << 5)
#define G3D_HALF (3u | 2u << 2 | 0xe4u << 5)
#define G3D_2 (3u | 3u << 2 | 0xe4u << 5)
#define G3D_S(x, swz) (((x) & ~(255u << 5)) | (g3d_u32)(swz) << 5)
#define G3D_XXXX 0x00
#define G3D_YYYY 0x55
#define G3D_ZZZZ 0xaa
#define G3D_WWWW 0xff
#define G3D_NEG(x) ((x) ^ 1u << 13)
#define G3D_O(n) (8u | (n))                         /* destination: output (and register) n */
#define G3D_X 1
#define G3D_Y 2
#define G3D_Z 4
#define G3D_W 8
#define G3D_XY 3
#define G3D_XYZ 7
#define G3D_XYZW 15
#define G3D_SAT 0x100                               /* flags, or'ed into op */
#define G3D_REL 0x200
typedef struct { g3d_u32 w[256 * 3]; int n; } g3d_program;
void g3d_ins(g3d_program *p, int op, int dst, int mask, g3d_u32 a, g3d_u32 b, g3d_u32 c, int k);
void g3d_load(g3d_out *o, g3d_program *p, int at);  /* marks the last instruction as the end */

/* Fixed function. Constants 0-3 projection * modelview (rows), 4 viewport,
 * 5-7 modelview rows for eye space, 8 the fog line, 9-13 clip planes, 14 camera (object space),
 * 15 ambient + emissive (alpha: the vertex alpha), 16-31 two texture matrices and
 * texgen, 32 + 4n light n: direction to it or position, diffuse, specular,
 * attenuation. Lights and camera are in object space. */
typedef struct {
    int lights;                         /* 0: the vertex colour (or white) */
    int positional;                     /* a bit per light */
    int specular;                       /* half vector, power in constant 14's w */
    int texture0, texture1;             /* coordinates */
    int reflect0;                       /* unit 0 takes the reflection vector (cube maps) */
    int fog;                            /* linear in eye depth */
    int color;                          /* vertices have colours */
    int secondary;                      /* the vertex's secondary colour goes through (not with specular) */
} g3d_ff;
/* What a program does not write is undefined: with neither specular nor
 * secondary, the combiners must not read the secondary colour, and without
 * fog not its alpha. */
void g3d_fixed_function(g3d_out *o, const g3d_ff *f, int at);
void g3d_clip_program(g3d_out *o, int at);
void g3d_screen_program(g3d_out *o, int at);        /* x, y, z, 1/w vertices */
void g3d_viewport(g3d_out *o, int x, int y, int w, int h);
void g3d_init(g3d_out *o);                          /* programs at 448 (clip) and 480 (screen), plain state */

void g3d_mul(float *r, const float *a, const float *b);     /* 4x4, rows */
void g3d_perspective(float *m, float fovy, float aspect, float near_, float far_);
#ifdef __cplusplus
}
#endif
#endif
