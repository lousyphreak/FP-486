/* The textures are computed when the demo is built (a 486 takes half a minute
 * over them) and sit in the program. This runs on the PC. */
#include "gfx.h"
#include <stdlib.h>

typedef struct { float r, g, b, a; } color4;
static int c8(float v) { return v <= 0 ? 0 : v >= 1 ? 255 : (int)(v * 255); }
static color4 rgb4(u32 c, float gain)
{
    color4 o;
    o.r = ((c >> 16) & 255) * gain / 255; o.g = ((c >> 8) & 255) * gain / 255; o.b = (c & 255) * gain / 255; o.a = 1;
    return o;
}
static color4 mix4(color4 a, color4 b, float t)
{
    a.r = MIX(a.r, b.r, t); a.g = MIX(a.g, b.g, t); a.b = MIX(a.b, b.b, t); a.a = MIX(a.a, b.a, t);
    return a;
}

/* A piecewise gradient: pairs of position and colour */
typedef struct { float at; u32 rgb; } stop;
static color4 gradient(const stop *s, float t)
{
    while (s[1].at < t && s[1].at < 1) s++;
    return mix4(rgb4(s[0].rgb, 1), rgb4(s[1].rgb, 1), clampf((t - s[0].at) / (s[1].at - s[0].at), 0, 1));
}

static color4 t_cloud(float u, float v)
{
    float wx = fbm(u, v, 4, 3), wy = fbm(v, u, 4, 3), n;
    static const stop s[] = {{0, 0x100830}, {.45f, 0x4a2a90}, {.65f, 0xb060c8}, {.85f, 0xffb0a0}, {1, 0xfff0d8}};
    color4 c;
    n = fbm(u + wx * .25f + 1, v + wy * .25f + 1, 4, 6);
    n = clampf((n - .3f) * 2.3f, 0, 1);
    c = gradient(s, n);
    c.a = clampf((n - .25f) * 1.15f, 0, .85f);
    return c;
}
static color4 t_glow(float u, float v)
{
    float x = u * 2 - 1, y = v * 2 - 1, d = (float)sqrt(x * x + y * y), g;
    color4 c;
    g = clampf(1 - d, 0, 1);
    c.r = c.g = c.b = 1;
    c.a = clampf(g * g * .75f + clampf(1 - d * 4, 0, 1) * .6f, 0, 1);
    return c;
}
/* Sparks: white inside, coloured outside */
static color4 spark(float u, float v, u32 rgb)
{
    float x = u * 2 - 1, y = v * 2 - 1, d = (float)sqrt(x * x + y * y), g = clampf(1 - d, 0, 1);
    color4 c = mix4(rgb4(rgb, 1), rgb4(0xffffff, 1), clampf(1.5f - d * 3.6f, 0, 1));
    c.a = clampf(g * g * 1.5f + clampf(1 - d * 2.6f, 0, 1), 0, 1);
    return c;
}
static color4 t_blue(float u, float v) { return spark(u, v, 0x3088ff); }
static color4 t_amber(float u, float v) { return spark(u, v, 0xff7820); }
/* Reflections by the direction a surface faces: a horizon, a sky, a sun */
static color4 reflect_map(float u, float v, const stop *s, float bx, float by, float power)
{
    float x = u * 2 - 1, y = v * 2 - 1, d, l;
    color4 c = gradient(s, clampf(v + .035f * fsin1(u * 1.5f) + .02f * fsin1(u * 4 + .3f), 0, 1)), white = {1, 1, 1, 1};
    d = (float)sqrt((x - bx) * (x - bx) + (y - by) * (y - by));
    l = clampf(1 - d * power, 0, 1);
    return mix4(c, white, l * l);
}
static color4 t_chrome(float u, float v)
{
    static const stop s[] = {{0, 0x081848}, {.22f, 0x2860c0}, {.40f, 0xa0d8ff}, {.48f, 0xffffff}, {.505f, 0x281030},
                             {.62f, 0x602858}, {.80f, 0xe08040}, {1, 0xffe0a0}};
    return reflect_map(u, v, s, -.3f, -.55f, 2.6f);
}
static color4 t_gold(float u, float v)
{
    static const stop s[] = {{0, 0x301000}, {.25f, 0xa05000}, {.42f, 0xffc040}, {.49f, 0xfff8d0}, {.52f, 0x401800},
                             {.7f, 0x904008}, {.88f, 0xffa030}, {1, 0xffe890}};
    return reflect_map(u, v, s, .3f, -.5f, 2.4f);
}
static color4 t_neon(float u, float v)
{
    static const stop s[] = {{0, 0x000820}, {.25f, 0x0050a0}, {.42f, 0x20f0e0}, {.49f, 0xf0ffff}, {.52f, 0x200030},
                             {.7f, 0x800880}, {.88f, 0xff30a0}, {1, 0xffc0f0}};
    return reflect_map(u, v, s, -.3f, .5f, 2.4f);
}
/* A neon tube bent to a circle, to be coloured by the light on it, and its white core */
static color4 tube(float u, float v, float glow, float wide)
{
    float x = u * 2 - 1, y = v * 2 - 1, d = (float)fabs((float)sqrt(x * x + y * y) - .84f), g = clampf(1 - d / .15f, 0, 1);
    color4 c = {1, 1, 1, 0};
    c.a = clampf(g * g * glow + clampf(wide - d * 32, 0, 1), 0, 1);
    return c;
}
static color4 t_hoop(float u, float v) { return tube(u, v, .75f, 1.5f); }
static color4 t_core(float u, float v) { return tube(u, v, 0, 1); }
static color4 t_tunnel(float u, float v)
{
    /* Plates with seams and rivets, light strips between */
    float pu = u * 4, pv = v * 4, fu, fv, edge, n = fbm(u, v, 8, 5), shade;
    int iu = (int)pu, iv = (int)pv;
    color4 c;
    if (iv & 1) pu += .5f;
    iu = (int)pu & 3;
    fu = pu - (float)floor(pu); fv = pv - (float)floor(pv);
    edge = fu < fv ? fu : fv;
    if (1 - fu < edge) edge = 1 - fu;
    if (1 - fv < edge) edge = 1 - fv;
    shade = .56f + .42f * n + .06f * ((iu * 7 + iv * 13) & 3);
    if (edge < .035f) shade *= .25f;
    else if (edge < .075f) shade *= fv < fu ? 1.6f : 1.35f;
    {
        float ru = (float)fabs(fu - .5f) - .38f, rv = (float)fabs(fv - .5f) - .38f, d = ru * ru + rv * rv;
        if (d < .0016f) shade *= d < .0006f ? 1.9f : .5f;
    }
    shade *= shade * .78f;
    c.r = shade * .94f; c.g = shade * .95f; c.b = shade; c.a = 1;
    if ((iu + iv * 2) % 4 == 1 && fv > .4f && fv < .6f && fu > .15f && fu < .85f) {
        c.r = .55f; c.g = 1; c.b = 1;
    }
    return c;
}
static color4 t_floor(float u, float v)
{
    float fu = u * 2 - (float)floor(u * 2), fv = v * 2 - (float)floor(v * 2), n = fbm(u, v, 8, 5);
    int odd = ((int)(u * 2) + (int)(v * 2)) & 1;
    float edge = fu < fv ? fu : fv, d;
    color4 c = odd ? rgb4(0x182040, .6f + .8f * n) : rgb4(0x506090, .6f + .8f * n);
    if (1 - fu < edge) edge = 1 - fu;
    if (1 - fv < edge) edge = 1 - fv;
    d = clampf(1 - edge * 28, 0, 1);
    c = mix4(c, rgb4(0x40e0ff, 1), d * d);
    c.a = odd ? .62f : .74f;
    return c;
}
static color4 t_rock(float u, float v)
{
    float n = fbm(u, v, 6, 6), m = fbm(v + .5f, u, 12, 4), s;
    color4 c;
    s = .35f + .9f * n * (.5f + .7f * m);
    c.r = s; c.g = s * .97f; c.b = s * .93f; c.a = 1;
    return c;
}
static color4 t_water(float u, float v)
{
    /* Crests: where two warped wave trains meet */
    float w = fbm(u, v, 5, 4), a, b2, r;
    color4 c;
    a = (float)fabs(fsin1(v * 5 + w * 1.6f + .12f * fsin1(u * 3)));
    b2 = (float)fabs(fsin1(v * 3 + u * 2 + w * 1.3f));
    r = (1 - a) * .65f + (1 - b2) * .5f;
    r = clampf(r * r * 1.1f, 0, 1);
    c.r = .48f + .42f * r; c.g = .55f + .37f * r; c.b = .66f + .28f * r; c.a = 1;
    return c;
}

/* ---- the city */
static float dice(int a, int b)
{
    u32 h = (u32)a * 374761393u + (u32)b * 668265263u;
    h = (h ^ h >> 13) * 1274126177u;
    return (h >> 16 & 1023) / 1023.0f;
}
/* 8 x 8 windows. wide, tall: how much of a cell the glass takes */
static color4 windows(float u, float v, float wide, float tall, u32 wall, u32 glass, const u32 *lit, float share, int salt)
{
    int x = (int)(u * 8), y = (int)(v * 8);
    float fu = (float)fabs(u * 8 - x - .5f) * 2, fv = (float)fabs(v * 8 - y - .5f) * 2, n = fbm(u, v, 16, 3), d;
    color4 c = rgb4(wall, .75f + .5f * n);
    if (fv > .93f) c = mix4(c, rgb4(0, 1), .45f);      /* the floors' edges */
    if (fu > wide || fv > tall) return c;
    d = dice(x + salt, y * 7 + salt);
    if (d < share) {
        /* brighter towards the ceiling lamps */
        float up = 1 - (v * 8 - y);
        c = rgb4(lit[(int)(d / share * 3.99f)], .78f + .30f * up);
        if (dice(x * 3 + salt, y) > .55f && fu < .12f) c = mix4(c, rgb4(0x201810, 1), .7f);
    } else c = rgb4(glass, .6f + .9f * d);
    return c;
}
static color4 t_office(float u, float v)
{
    static const u32 lit[4] = {0xffe8b0, 0xfff4d8, 0xffd890, 0xd8f0ff};
    return windows(u, v, .72f, .62f, 0x686478, 0x141c34, lit, .46f, 11);
}
static color4 t_glass(float u, float v)
{
    static const u32 lit[4] = {0xa8e8ff, 0xe8f8ff, 0x70c8f0, 0xffe8c0};
    return windows(u, v, .90f, .80f, 0x283448, 0x183c5c, lit, .38f, 23);
}
static color4 t_homes(float u, float v)
{
    static const u32 lit[4] = {0xffc860, 0xffe0a0, 0xffa848, 0xffd890};
    return windows(u, v, .46f, .56f, 0x806050, 0x181828, lit, .42f, 37);
}
static color4 t_roof(float u, float v)
{
    float n = fbm(u, v, 16, 4), fu = u * 8 - (float)floor(u * 8), fv = v * 8 - (float)floor(v * 8), s = .62f + .5f * n;
    color4 c;
    if (fu < .07f || fv < .07f) s *= .72f;
    c.r = c.g = c.b = clampf(s, 0, 1); c.a = 1;
    return c;
}
static color4 t_sign(float u, float v)
{
    float s = v < .12f || v > .88f ? .55f : 1;
    color4 c;
    if (((int)(u * 4) & 3) == 3) s *= .8f;
    c.r = c.g = c.b = s; c.a = 1;
    return c;
}
/* One block's side: the streets run along both edges, their middle at 0. */
static color4 t_street(float u, float v)
{
    float n = fbm(u, v, 32, 3), a = (float)fabs(u < .5f ? u : u - 1) * 64, b = (float)fabs(v < .5f ? v : v - 1) * 64, s, pool = 0;
    color4 c = rgb4(0x2c2e3a, .7f + .6f * n);
    int crossing = a < 8 && b < 8, i;
    static const float lamps[6][2] = {{8, 20}, {8, 48}, {34, 8}, {-8, 20}, {-8, 48}, {34, -8}};
    if (a > 7.2f && b > 7.2f) c = rgb4(0x54545e, .7f + .5f * n);         /* pavement */
    else if (!crossing) {
        float side = a < b ? a : b, along = a < b ? v : u, from = a < b ? b : a;
        if (from < 11.5f && from > 8.5f && side < 6.8f && ((int)(side + 64) & 1)) c = rgb4(0xb0b0b8, .8f);     /* where people cross */
        else if (side < .45f && from > 12.5f) c = rgb4(0xd0a040, .8f);
        else if (side > 3.2f && side < 3.7f && from > 12.5f && ((int)(along * 32) & 1)) c = rgb4(0xa0a0a8, .7f);
    }
    for (i = 0; i < 6; i++) {
        float x = u * 64 - lamps[i][0], y = v * 64 - lamps[i][1];
        x -= 64 * (float)floor(x / 64 + .5f); y -= 64 * (float)floor(y / 64 + .5f);
        s = clampf(1 - (float)sqrt(x * x + y * y) / 13, 0, 1);
        pool += s * s;
    }
    pool = clampf(pool, 0, 1.2f);
    c.r = clampf(c.r * (.75f + 2.0f * pool) + .10f * pool, 0, 1); c.g = clampf(c.g * (.75f + 1.3f * pool) + .055f * pool, 0, 1); c.b = clampf(c.b * (.85f + .6f * pool), 0, 1);
    return c;
}

static color4 (*const recipes[TX_COUNT])(float, float) = {t_cloud, t_glow, t_chrome, t_gold, t_neon, t_tunnel, t_floor, t_rock, t_water, t_blue, t_amber,
    t_street, t_office, t_glass, t_homes, t_roof, t_sign, t_hoop, t_core};

int make_texture(int index)
{
    tex *t = &textures[index];
    int s = t->size, n = 1 << s, x, y, wide = t->row >> s, level;
    u32 *work = malloc(n * n * 4);
    u8 *out;
    if (!work) return 1;
    for (y = 0; y < n; y++)
        for (x = 0; x < n; x++) {
            color4 c = recipes[index]((x + .5f) / n, (y + .5f) / n);
            work[y * n + x] = (u32)c8(c.a) << 24 | (u32)c8(c.r) << 16 | (u32)c8(c.g) << 8 | c8(c.b);
        }
    if (!(t->data = out = calloc(1, t->bytes))) return 1;
    for (level = s;; level--) {
        int m = 1 << level;
        for (y = 0; y < m; y++)
            for (x = 0; x < m; x++) {
                u32 p = work[y * m + x];
                if (wide == 4) *(u32 *)out = p;
                else {
                    /* An ordered dither hides the 5-bit steps. */
                    static const u8 bayer[4][4] = {{0, 4, 1, 5}, {6, 2, 7, 3}, {1, 5, 0, 4}, {7, 3, 6, 2}};
                    int d = bayer[y & 3][x & 3], r = ((p >> 16) & 255) + d, g = ((p >> 8) & 255) + d, b = (p & 255) + d;
                    if (r > 255) r = 255;
                    if (g > 255) g = 255;
                    if (b > 255) b = 255;
                    *(u16 *)out = (u16)(0x8000 | r >> 3 << 10 | g >> 3 << 5 | b >> 3);
                }
                out += wide;
            }
        if (!t->mip || !level) break;
        m >>= 1;
        for (y = 0; y < m; y++)
            for (x = 0; x < m; x++) {
                u32 *q = work + y * 2 * m * 2 + x * 2, sum = 0;
                int i;
                for (i = 0; i < 32; i += 8)
                    sum |= (((q[0] >> i & 255) + (q[1] >> i & 255) + (q[m * 2] >> i & 255) + (q[m * 2 + 1] >> i & 255) + 2) >> 2) << i;
                work[y * m + x] = sum;
            }
    }
    free(work);
    return 0;
}
