#include "gfx.h"
#include <stdlib.h>
#include <string.h>
#include "font.h"

float sine[1024 + 256];
tex textures[TX_COUNT];
u32 tex_free = TEX_START;
static u32 font_base;
static u32 seed = 12345;

int rnd(void) { seed = seed * 1103515245 + 12345; return (seed >> 16) & 32767; }
float frnd(void) { return rnd() * (2.0f / 32767) - 1.0f; }

float fsin1(float turns)
{
    int i;
    turns *= 1024;
    i = F2I(turns);
    turns -= i;
    i &= 1023;
    return sine[i] + sine[i + 256] * (float)(2 * 3.14159265358979 / 1024) * turns;     /* the slope is the cosine */
}

float clampf(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
float smooth(float a, float b, float v)
{
    v = clampf((v - a) / (b - a), 0, 1);
    return v * v * (3 - 2 * v);
}

u32 mix_rgb(u32 a, u32 b, float t)
{
    int f = (int)(clampf(t, 0, 1) * 256), i;
    u32 out = 0;
    for (i = 0; i < 24; i += 8) {
        int ca = (a >> i) & 255, cb = (b >> i) & 255;
        out |= (u32)(ca + ((cb - ca) * f >> 8)) << i;
    }
    return out;
}

void rotation(mat3 m, float yaw, float pitch, float roll)
{
    float sy = fsin1(yaw), cy = fcos1(yaw), sp = fsin1(pitch), cp = fcos1(pitch), sr = fsin1(roll), cr = fcos1(roll);
    m[0][0] = cr * cy - sr * sp * sy; m[0][1] = -sr * cp; m[0][2] = cr * sy + sr * sp * cy;
    m[1][0] = sr * cy + cr * sp * sy; m[1][1] = cr * cp;  m[1][2] = sr * sy - cr * sp * cy;
    m[2][0] = -cp * sy;               m[2][1] = sp;       m[2][2] = cp * cy;
}

/* ------------------------------------------------------------ textures */

/* Tileable value noise, 0 to 1, summed over octaves */
static float lattice[64][64];
static float noise(float x, float y, int period)
{
    int ix = (int)floor(x), iy = (int)floor(y), x1, y1;
    float fx = x - ix, fy = y - iy, a, b;
    fx = fx * fx * (3 - 2 * fx);
    fy = fy * fy * (3 - 2 * fy);
    x1 = ((ix + 1) % period) & 63; y1 = ((iy + 1) % period) & 63;
    ix = (ix % period) & 63; iy = (iy % period) & 63;
    a = MIX(lattice[iy][ix], lattice[iy][x1], fx);
    b = MIX(lattice[y1][ix], lattice[y1][x1], fx);
    return MIX(a, b, fy);
}
float fbm(float u, float v, int period, int octaves)
{
    float sum = 0, gain = .5f, total = 0;
    for (; octaves > 0; octaves--) {
        sum += gain * noise(u * period, v * period, period);
        total += gain;
        gain *= .5f;
        period *= 2;
    }
    return sum / total;
}

static const struct { u8 size, mip; u32 format; } kinds[TX_COUNT] = {
    /* cloud, glow, chrome, gold, neon, tunnel, floor, rock, water, blue, amber,
     * street, office, glass, homes, roof, sign, hoop, core */
    {8, 0, F_8888}, {5, 0, F_8888}, {7, 0, F_8888}, {7, 0, F_8888}, {7, 0, F_8888}, {8, 1, F_1555},
    {7, 1, F_8888}, {8, 1, F_1555}, {7, 1, F_8888}, {5, 0, F_8888}, {5, 0, F_8888},
    {8, 1, F_1555}, {7, 1, F_1555}, {7, 1, F_1555}, {7, 1, F_1555}, {7, 1, F_1555}, {5, 1, F_8888}, {7, 1, F_8888}, {7, 1, F_8888}
};
#ifndef HOST
extern u8 texture_data[];               /* what make_texture() made, one after the other */
#endif

int find_textures(void)
{
    int i, j, level;
#ifndef HOST
    u8 *data = texture_data;
#endif
    for (i = 0; i < 1024 + 256; i++) sine[i] = (float)sin(i * (2 * 3.14159265358979 / 1024));
    for (i = 0; i < 64; i++)
        for (j = 0; j < 64; j++) lattice[i][j] = rnd() / 32767.0f;
    for (i = 0; i < TX_COUNT; i++) {
        tex *t = &textures[i];
        int wide = kinds[i].format == F_8888 ? 4 : 2;
        t->size = kinds[i].size;
        t->mip = kinds[i].mip;
        t->row = wide << t->size;
        t->bits = kinds[i].format | C_SIZE(t->size);
        t->bytes = 0;
        for (level = t->size; level >= (t->mip ? 0 : t->size); level--) t->bytes += wide << (2 * level);
        t->bytes = (t->bytes + 7) & ~7;
#ifdef HOST
        if (make_texture(i)) return 1;
#else
        t->data = data;
        data += t->bytes;
#endif
    }
    return 0;
}

static void unpack_font(u32 *to)
{
    const u32 *p = font_runs, *end = font_runs + sizeof font_runs / 4;
    while (p < end) {
        u32 n = *p++;
        if (n >> 16) for (n &= 0xffff; n; n--) *to++ = *p++;
        else { for (; n; n--) *to++ = *p; p++; }
    }
}

/* Points spread over the strokes of a word, width units wide */
void word_points(const char *word, float (*out)[3], int count, float width)
{
    static u8 sheet[65536];
    int total = 0, i;
    const char *s;
    float unit;
    unpack_font((u32 *)sheet);
    for (s = word; *s; s++) total += font_glyphs[0][*s - 33].advance + 5;
    unit = width / total;
    for (i = 0; i < count; ) {
        int x = rnd() % total, y = rnd() % 34, at = 0;
        const glyph *g;
        for (s = word;; s++) {
            g = &font_glyphs[0][*s - 33];
            if (x < at + g->advance + 5) break;
            at += g->advance + 5;
        }
        if (x - at + 3 >= g->w || (sheet[(g->y + y) * 256 + g->x + x - at + 3] & 15) < 9) continue;
        out[i][0] = (x + .5f * frnd() - total * .5f) * unit;
        out[i][1] = (17 - y - .5f * frnd()) * unit;
        out[i][2] = frnd() * .12f;
        i++;
    }
}

static void upload(u32 base, const u32 *data, u32 bytes)
{
    u32 i, *to = (u32 *)(VRAM + base);
    for (i = 0; i < bytes / 4; i++) to[i] = data[i];
}

u32 tex_alloc(u32 bytes)
{
    u32 at = tex_free;
    tex_free += (bytes + 15) & ~15;
#ifdef HOST
    if (tex_free > VRAM_SIZE - 16) abort();
#endif
    return at;
}

void load_textures(const int *list)
{
    engine_idle();
    tex_free = TEX_START;
    font_base = tex_alloc(65536);
    unpack_font((u32 *)(VRAM + font_base));
    for (; *list >= 0; list++) {
        tex *t = &textures[*list];
        t->base = tex_alloc(t->bytes);
        upload(t->base, (u32 *)t->data, t->bytes);
    }
}

u32 use(int index)
{
    texture(textures[index].base, textures[index].row);
    return textures[index].bits;
}

/* ---------------------------------------------------------------- text */
void text_begin(void)
{
    texture(font_base, 256);
    state(C_TEX | C_WRAP | C_NOZ | C_ATEX | C_BILINEAR | F_A4B4 | C_SIZE(8));
}
void text_colors(u32 color, u32 shadow)
{
    SET3D(S_COLOR0, shadow);
    SET3D(S_COLOR1, color);
}

float text_width(int size, const char *s, float scale, float spacing)
{
    float w = 0;
    for (; *s; s++) {
        int c = *s - 33;
        w += (c < 0 ? (size ? 5 : 12) : font_glyphs[size][c].advance + (size ? 1.5f : 4)) * scale + spacing;
    }
    return w - spacing - (size ? 1.5f : 4) * scale;
}

void text(int size, float x, float y, const char *s, float scale, float spacing)
{
    int row = size ? 17 : 34, pad = size ? 2 : 3, h = F2I(row * scale);
    s32 step = F2I(524288.0f / scale);
    for (; *s; s++) {
        int c = *s - 33;
        if (c < 0) x += (size ? 5 : 12) * scale + spacing;
        else {
            const glyph *g = &font_glyphs[size][c];
            /* Texel centres: without the half step the edges would bleed. */
            quad(F2I(x - pad * scale), F2I(y - pad * scale), F2I(g->w * scale), h,
                 ((s32)g->x << 19) + (scale > 1.01f ? step / 2 - 262144 : 0),
                 ((s32)g->y << 19) + (scale > 1.01f ? step / 2 - 262144 : 0), step, 0, 0, step);
            x += (g->advance + (size ? 1.5f : 4)) * scale + spacing;
        }
    }
}
void text_centered(int size, float x, float y, const char *s, float scale, float spacing)
{
    text(size, x - text_width(size, s, scale, spacing) * .5f, y, s, scale, spacing);
}

void flat_color(int r, int g, int b, int a) { quad_color(r, g, b, a); }
void cover(int r, int g, int b, int a)
{
    state(C_GOURAUD | C_NOZ | C_ASRC);
    quad_color(r, g, b, a);
    quad(0, 0, SW, SH, 0, 0, 0, 0, 0, 0);
}

void sprite_at(int x, int y, int n)
{
    static s32 steps[128];
    if (x < 0 || y < 0 || x + n > SW || y + n > SH || n >= 128) {
        if (n > 0) quad(x, y, n, n, 0, 0, (1 << 27) / n, 0, 0, (1 << 27) / n);
        return;
    }
    if (n < 1) return;
    /* As in quad(), but after the first only what changes: four or seven registers */
    if (n != sprite_size) {
        if (!sprite_size) { TRI(T_VX, 0); TRI(T_UY, 0); TRI(T_US, 0); TRI(T_X12, 0); TRI(T_X02, 0); }
        if (!steps[n]) steps[n] = (1 << 27) / n;
        TRI(T_UX, steps[n]); TRI(T_VY, -steps[n]); TRI(T_VS, steps[n] * (n - 1));
        sprite_size = n;
    }
    TRI(T_XE12, (x + n) << 20); TRI(T_XS, x << 20); TRI(T_YS, y + n - 1); TRI(T_GO, 0x80000000 | n);
    stat_tris++;
    stat_pixels += n * n;
}
void sprite(float x, float y, float size)
{
    int n = F2I(size);
    sprite_at(F2I(x - size * .5f), F2I(y - size * .5f), n);
}
