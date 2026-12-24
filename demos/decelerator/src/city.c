/* A city at night in parallel projection, where every copy of a block looks
 * the same but for its place. Eight blocks are set up in each frame, one
 * triangle at a time, and the card draws that triangle for every place on the
 * screen that has the block: six register writes a copy.
 *
 * All faces are flat and few directions occur, so the slopes of texture,
 * depth and height across the screen are worked out once per direction.
 *
 * Lengths are in units of 1/64 of a block's side, streets included. */
#include "city.h"
#include <stdlib.h>
#include <string.h>

#define SIDE 64
#define ROAD 9                          /* from the middle of the street to the plot */
#define KINDS 8
#define MAP 32

/* ------------------------------------------------------------- building */
typedef struct {
    u8 at[4][4];                        /* x, z, height: bottom left and right, top right and left from outside */
    s32 u[4], v[4];                     /* 27-bit fractions of the texture */
    u32 gb[4], ar[4];                   /* light, packed as the card wants it */
    u32 other_gb[4], other_ar[4];       /* and in the block's second set of colours */
    s16 climb[3], lit, square;                  /* how r, g, b change with height, if they do */
    u32 right_gb, right_r, left_gb, left_r;     /* and, in this frame, with a pixel to the right and left */
} face;
enum { T_OFFICE, T_GLASS, T_HOMES, T_ROOF, T_SIGN, PAINTS };
static const int paper[PAINTS] = {TX_OFFICE, TX_GLASS, TX_HOMES, TX_ROOF, TX_SIGN};
static const float span[PAINTS] = {24, 24, 24, 32, 8};          /* the texture's side in units */

/* Directions: where a face looks, which way its texture runs */
#define DIRECTIONS 40
static struct { float nx, ny, nz, tx, tz; int flat; } direction[DIRECTIONS];
static int directions;

typedef struct { int first, count; u8 paint, direction; } run;
typedef struct { run *runs; int run_count, tall; } block;
static block blocks[KINDS];
static u8 map[MAP][MAP], other[MAP][MAP], sunk[MAP][MAP];      /* kind, colours, how much of it is under the street */

#define FACES 3000
static face *faces;
static int face_count;
static struct { u16 kind; u8 paint, direction; } *tags;
static int building;                    /* the block being built */
static u8 ledge[KINDS][256];            /* the heights of its level faces */

static int find_direction(float nx, float ny, float nz)
{
    int i;
    float l = (float)sqrt(nx * nx + nz * nz);
    for (i = 0; i < directions; i++)
        if (nx * direction[i].nx + ny * direction[i].ny + nz * direction[i].nz > .9995f) return i;
    if (directions == DIRECTIONS) return 0;
    direction[i].nx = nx; direction[i].ny = ny; direction[i].nz = nz;
    direction[i].flat = l < .01f;
    direction[i].tx = l < .01f ? 1 : -nz / l;
    direction[i].tz = l < .01f ? 0 : nx / l;
    return directions++;
}

/* The lamps light the streets, the sky the roofs: a colour by height and direction */
static void light(float *c, u32 rgb, float h, float nx, float ny, float nz, int glows)
{
    float street = (float)exp(-h / 16) * (1 - ny) * .9f, high = .62f + .30f * clampf(h / 160, 0, 1) + .12f * nx - .14f * nz;
    int i;
    static const float lamp[3] = {1.0f, .62f, .30f}, moon[3] = {.62f, .70f, 1.0f};
    for (i = 0; i < 3; i++) {
        float base = (rgb >> (16 - 8 * i) & 255) / 255.0f;
        c[i] = clampf(glows ? base : base * (high * moon[i] + street * lamp[i]), 0, .996f) * 32640;
    }
}
/* The second set of colours. It is nowhere lighter, because both share the change with height. */
static u32 repaint(int kind, int paint, u32 rgb)
{
    static const u32 tint[KINDS] = {0x9cb4ff, 0xffb890, 0xffc49c, 0xb8b4c0, 0xffffff, 0x98d8e0, 0xd8d8ff, 0xffb088};
    static const u32 sign[KINDS] = {0xa8d8ff, 0xc08850, 0x3080ff, 0, 0xc0e0ff, 0xd07040, 0, 0};
    u32 c = 0;
    int i;
    if (paint == T_SIGN) return sign[kind] ? sign[kind] : rgb;
    if (paint == T_ROOF && kind != 5) return rgb;
    for (i = 0; i < 24; i += 8) c |= (rgb >> i & 255) * (tint[kind] >> i & 255) / 255 << i;
    return c;
}
static int corner_h[4], corner_x[4], corner_z[4];
static void add_face(int paint, u32 rgb)
{
    face *f = &faces[face_count];
    float ax = corner_x[1] - corner_x[0], ay = corner_h[1] - corner_h[0], az = corner_z[1] - corner_z[0];
    float bx = corner_x[3] - corner_x[0], by = corner_h[3] - corner_h[0], bz = corner_z[3] - corner_z[0];
    float nx = by * az - bz * ay, ny = bz * ax - bx * az, nz = bx * ay - by * ax, l = 1 / (float)sqrt(nx * nx + ny * ny + nz * nz), c[4][3], o[4][3];
    int i, k, d;
    if (face_count == FACES) return;
    nx *= l; ny *= l; nz *= l;
    d = find_direction(nx, ny, nz);
    for (i = 0; i < 4; i++) {
        float u = corner_x[i] * direction[d].tx + corner_z[i] * direction[d].tz, v = direction[d].flat ? (float)corner_z[i] : (float)-corner_h[i];
        f->at[i][0] = (u8)corner_x[i]; f->at[i][1] = (u8)corner_z[i]; f->at[i][2] = (u8)corner_h[i]; f->at[i][3] = 0;
        f->u[i] = F2I(u * (134217728 / span[paint])); f->v[i] = F2I(v * (134217728 / span[paint]));
        light(c[i], rgb, (float)corner_h[i], nx, ny, nz, paint == T_SIGN);
        light(o[i], repaint(building, paint, rgb), (float)corner_h[i], nx, ny, nz, paint == T_SIGN);
    }
    for (k = 0; k < 3; k++) f->climb[k] = (s16)(by ? F2I(clampf((c[3][k] - c[0][k]) / by, -32000, 32000)) : 0);
    if (direction[d].flat) ledge[building][corner_h[0]] = 1;
    f->square = 1;
    for (k = 0; k < 4; k++) f->square &= f->at[0][k] + f->at[2][k] == f->at[1][k] + f->at[3][k];
    f->lit = (s16)(f->climb[0] | f->climb[1] | f->climb[2]);
    for (i = 0; i < 4; i++) { f->gb[i] = PACK(F2I(c[i][1]), F2I(c[i][2])); f->ar[i] = PACK(32640, F2I(c[i][0])); }
    for (i = 0; i < 4; i++) { f->other_gb[i] = PACK(F2I(o[i][1]), F2I(o[i][2])); f->other_ar[i] = PACK(32640, F2I(o[i][0])); }
    tags[face_count].kind = (u16)building; tags[face_count].paint = (u8)paint; tags[face_count++].direction = (u8)d;
    for (i = 0; i < 4; i++) if (corner_h[i] > blocks[building].tall) blocks[building].tall = corner_h[i];
}
static void corner(int i, int x, int z, int h) { corner_x[i] = x; corner_z[i] = z; corner_h[i] = h; }
static void wall(int xa, int za, int xb, int zb, int h0, int h1, int paint, u32 rgb)
{
    corner(0, xa, za, h0); corner(1, xb, zb, h0); corner(2, xb, zb, h1); corner(3, xa, za, h1);
    add_face(paint, rgb);
}
static void top(int x0, int z0, int x1, int z1, int h, int paint, u32 rgb)
{
    corner(0, x0, z0, h); corner(1, x1, z0, h); corner(2, x1, z1, h); corner(3, x0, z1, h);
    add_face(paint, rgb);
}
static void box(int x0, int z0, int x1, int z1, int h0, int h1, int paint, u32 rgb, u32 roof)
{
    wall(x0, z0, x1, z0, h0, h1, paint, rgb); wall(x1, z0, x1, z1, h0, h1, paint, rgb);
    wall(x1, z1, x0, z1, h0, h1, paint, rgb); wall(x0, z1, x0, z0, h0, h1, paint, rgb);
    if (roof) top(x0, z0, x1, z1, h1, paint == T_SIGN ? T_SIGN : T_ROOF, roof);
}
/* A box whose walls stand a little over its roof, with machines up there */
static void house(int x0, int z0, int x1, int z1, int h0, int h1, int paint, u32 rgb, int machines)
{
    int rim = h1 + 2;
    wall(x0, z0, x1, z0, h0, rim, paint, rgb); wall(x1, z0, x1, z1, h0, rim, paint, rgb);
    wall(x1, z1, x0, z1, h0, rim, paint, rgb); wall(x0, z1, x0, z0, h0, rim, paint, rgb);
    wall(x1, z0, x0, z0, h1, rim, T_ROOF, 0xb0b0c0); wall(x1, z1, x1, z0, h1, rim, T_ROOF, 0xb0b0c0);
    wall(x0, z1, x1, z1, h1, rim, T_ROOF, 0xb0b0c0); wall(x0, z0, x0, z1, h1, rim, T_ROOF, 0xb0b0c0);
    top(x0, z0, x1, z1, h1, T_ROOF, 0x8890a8);
    for (; machines > 0; machines--) {
        int w = 2 + rnd() % 3, d = 2 + rnd() % 3, x = x0 + 2 + rnd() % (x1 - x0 - 3 - w), z = z0 + 2 + rnd() % (z1 - z0 - 3 - d);
        box(x, z, x + w, z + d, h1, h1 + 2 + rnd() % 3, T_ROOF, 0xa0a4b4, 0xc8ccd8);
    }
}
static void pyramid(int x0, int z0, int x1, int z1, int h0, int h1, int paint, u32 rgb)
{
    int x[4], z[4], i;
    x[0] = x[3] = x0; x[1] = x[2] = x1; z[0] = z[1] = z0; z[2] = z[3] = z1;
    for (i = 0; i < 4; i++) {
        corner(0, x[i], z[i], h0); corner(1, x[i + 1 & 3], z[i + 1 & 3], h0);
        corner(2, x0 + x1 >> 1, z0 + z1 >> 1, h1); corner(3, x0 + x1 >> 1, z0 + z1 >> 1, h1);
        add_face(paint, rgb);
    }
}
static void octagon(int x, int z, int r, int h0, int h1, int paint, u32 rgb, u32 roof)
{
    int c = (r * 106 + 128) >> 8, px[9], pz[9], i;
    px[0] = x - c; pz[0] = z - r; px[1] = x + c; pz[1] = z - r; px[2] = x + r; pz[2] = z - c; px[3] = x + r; pz[3] = z + c;
    px[4] = x + c; pz[4] = z + r; px[5] = x - c; pz[5] = z + r; px[6] = x - r; pz[6] = z + c; px[7] = x - r; pz[7] = z - c;
    px[8] = px[0]; pz[8] = pz[0];
    for (i = 0; i < 8; i++) wall(px[i], pz[i], px[i + 1], pz[i + 1], h0, h1, paint, rgb);
    if (!roof) return;
    top(x - c, z - r, x + c, z + r, h1, T_ROOF, roof);
    for (i = 0; i < 2; i++) {
        int s = i ? 6 : 2;
        corner(0, px[s], pz[s], h1); corner(1, px[s + 1], pz[s + 1], h1);
        corner(2, px[s + 2], pz[s + 2], h1); corner(3, px[s + 7 & 7], pz[s + 7 & 7], h1);
        add_face(T_ROOF, roof);
    }
}
/* All trees have the same slope, so that few directions come together. */
static void tree(int x, int z, int r)
{
    static const u32 leaves[3] = {0x60a848, 0x489858, 0x80a840};
    u32 c = leaves[rnd() % 3];
    pyramid(x - r, z - r, x + r, z + r, 2, 2 + 3 * r, T_ROOF, c);
    if (r > 2) pyramid(x - r + 1, z - r + 1, x + r - 1, z + r - 1, 2 + 2 * r, 2 * r + 2 + 3 * (r - 1), T_ROOF, c);
}
#define LOW ROAD
#define HIGH (SIDE - ROAD)
static void pavement(void) { top(LOW, LOW, HIGH, HIGH, 1, T_ROOF, 0x585c70); }

static void build(int kind)
{
    int i, j;
    building = kind;
    blocks[kind].tall = 0;
    pavement();
    switch (kind) {
    case 0:                             /* A stepped tower with ribs and a spire */
        house(LOW + 1, LOW + 1, HIGH - 1, HIGH - 1, 1, 26, T_OFFICE, 0xffe8d0, 4);
        house(16, 16, 48, 48, 26, 90, T_OFFICE, 0xffe8d0, 0);
        for (i = 0; i < 5; i++) {       /* only their fronts: they are a window's width deep */
            int a = 17 + i * 7, b = a + 2;
            wall(a, 15, b, 15, 26, 96, T_ROOF, 0xffe8d0); wall(b, 49, a, 49, 26, 96, T_ROOF, 0xffe8d0);
            wall(15, b, 15, a, 26, 96, T_ROOF, 0xffe8d0); wall(49, a, 49, b, 26, 96, T_ROOF, 0xffe8d0);
        }
        house(20, 20, 44, 44, 90, 150, T_OFFICE, 0xffe8d0, 0);
        house(24, 24, 40, 40, 150, 184, T_OFFICE, 0xffe8d0, 0);
        box(27, 27, 37, 37, 184, 200, T_SIGN, 0xffb060, 0xffe0a0);
        pyramid(28, 28, 36, 36, 200, 232, T_ROOF, 0xffffff);
        box(31, 31, 33, 33, 226, 250, T_ROOF, 0xc0c8e0, 0xffffff);
        break;
    case 1:                             /* Two eight-sided glass towers and a bridge */
        house(LOW + 1, LOW + 1, HIGH - 1, HIGH - 1, 1, 12, T_GLASS, 0xc0e0ff, 4);
        octagon(23, 23, 11, 12, 160, T_GLASS, 0xb0e8ff, 0xa0a8c0);
        octagon(23, 23, 8, 160, 176, T_GLASS, 0xb0e8ff, 0xa0a8c0);
        octagon(42, 42, 10, 12, 98, T_GLASS, 0xb0e8ff, 0xa0a8c0);
        octagon(42, 42, 7, 98, 110, T_GLASS, 0xb0e8ff, 0xa0a8c0);
        for (i = 0; i < 4; i++) { octagon(23, 23, 12, 40 + i * 32, 42 + i * 32, T_SIGN, 0x40c0ff, 0x80a0c0); }
        for (i = 0; i < 2; i++) { octagon(42, 42, 11, 48 + i * 40, 50 + i * 40, T_SIGN, 0xc69862, 0x907050); }
        box(30, 30, 35, 35, 70, 78, T_GLASS, 0xffffff, 0xc0c0d0);
        box(22, 22, 24, 24, 176, 206, T_ROOF, 0xc0c8e0, 0xffffff);
        break;
    case 2:                             /* Offices around a yard */
        house(LOW + 2, LOW + 2, HIGH - 2, 24, 1, 58, T_OFFICE, 0xd0e0ff, 5);
        house(LOW + 2, 40, HIGH - 2, HIGH - 2, 1, 44, T_OFFICE, 0xd0e0ff, 5);
        house(LOW + 2, 23, 22, 41, 1, 34, T_OFFICE, 0xd0e0ff, 3);     /* its ends inside the other two */
        for (i = 0; i < 3; i++) tree(30 + i * 8, 32, 3);
        box(30, 14, 44, 20, 58, 66, T_ROOF, 0xb0b8d0, 0xd0d8e8);
        box(28, LOW + 1, 42, LOW + 2, 40, 54, T_SIGN, 0xff3060, 0xff3060);
        break;
    case 3:                             /* Brick homes with chimneys and gardens */
        for (i = 0; i < 2; i++)
            for (j = 0; j < 2; j++) {
                int x = LOW + 2 + i * 22, z = LOW + 2 + j * 22, h = 18 + (i * 7 + j * 11) % 13;
                house(x, z, x + 19, z + 8, 1, h, T_HOMES, 0xffd0b0, 1);
                house(x, z + 8, x + 8, z + 19, 1, h - 5, T_HOMES, 0xffd0b0, 0);
                box(x + 3, z + 3, x + 5, z + 5, h, h + 6, T_ROOF, 0xc08070, 0x604040);
                tree(x + 13, z + 13, 3); tree(x + 17, z + 16, 2);
            }
        break;
    case 4:                             /* A park */
        top(LOW + 1, LOW + 1, HIGH - 1, HIGH - 1, 2, T_ROOF, 0x3c7848);
        top(24, 26, 42, 40, 3, T_GLASS, 0x3070c0);
        for (i = 0; i < 20; i++) {
            int x = 13 + rnd() % 38, z = 13 + rnd() % 38;
            if (x > 20 && x < 46 && z > 22 && z < 44) continue;
            tree(x, z, 2 + rnd() % 3);
        }
        octagon(33, 33, 4, 3, 6, T_ROOF, 0xffffff, 0xffffff);
        box(32, 32, 34, 34, 6, 16, T_SIGN, 0xc0e0ff, 0xffffff);
        break;
    case 5:                             /* A finned tower of our own century's taste */
        house(LOW + 1, LOW + 1, HIGH - 1, HIGH - 1, 1, 18, T_GLASS, 0xe0d0ff, 3);
        box(18, 18, 46, 46, 18, 118, T_GLASS, 0xe0c8ff, 0x9098b0);
        for (i = 0; i < 6; i++) {
            int h = 118 + (i < 3 ? i : 5 - i) * 7, a = 18 + i * 5 + (i > 2);
            box(a, 14, a + 2, 18, 18, h, T_ROOF, 0xe0d8ff, 0xffffff);
            box(a, 46, a + 2, 50, 18, h, T_ROOF, 0xe0d8ff, 0xffffff);
        }
        for (i = 0; i < 5; i++) box(17, 17, 47, 47, 36 + i * 18, 37 + i * 18, T_SIGN, 0xa050ff, 0x8060c0);
        house(24, 24, 40, 40, 118, 136, T_GLASS, 0xe0c8ff, 2);
        break;
    case 6:                             /* Shops under signs */
        for (i = 0; i < 4; i++)
            for (j = 0; j < 2; j++) {
                static const u32 neon[8] = {0xff2060, 0x20ffd0, 0xffb020, 0x40a0ff, 0xff50e0, 0x80ff40, 0xff7030, 0x60e0ff};
                int x = LOW + 1 + i * 11, z = j ? 34 : LOW + 2, h = 9 + (i * 5 + j * 3) % 9;
                house(x, z, x + 10, z + 18, 1, h, i + j & 1 ? T_HOMES : T_OFFICE, 0xffe0c8, 1);
                box(x + 1, j ? z + 18 : z - 1, x + 9, j ? z + 19 : z, h - 3, h + 3, T_SIGN, neon[i + 4 * j], neon[i + 4 * j]);
            }
        break;
    case 7:                             /* A slab with balconies */
        house(20, LOW + 3, 44, HIGH - 3, 1, 84, T_HOMES, 0xe8e0ff, 4);
        for (i = 0; i < 9; i++) {
            box(18, LOW + 5, 20, HIGH - 5, 8 + i * 8, 10 + i * 8, T_ROOF, 0xd0d0e8, 0xf0f0ff);
            box(44, LOW + 5, 46, HIGH - 5, 8 + i * 8, 10 + i * 8, T_ROOF, 0xd0d0e8, 0xf0f0ff);
        }
        for (i = 0; i < 4; i++) { tree(13, 15 + i * 11, 2); tree(51, 15 + i * 11, 2); }
        box(28, 28, 36, 36, 84, 92, T_ROOF, 0xb0b8d0, 0xd0d8e8);
        break;
    }
}

int make_city(void)
{
    int i, k, p, d, n;
    face *sorted;
    faces = malloc(FACES * sizeof *faces);
    sorted = malloc(FACES * sizeof *sorted);
    tags = malloc(FACES * sizeof *tags);
    if (!faces || !sorted || !tags) return 1;
    for (k = 0; k < KINDS; k++) build(k);
    /* Runs of one texture and one direction */
    for (n = k = 0; k < KINDS; k++) {
        run *r = blocks[k].runs = malloc(PAINTS * DIRECTIONS * sizeof *r);
        if (!r) return 1;
        for (p = 0; p < PAINTS; p++)
            for (d = 0; d < directions; d++) {
                r->first = n; r->paint = (u8)p; r->direction = (u8)d;
                for (i = 0; i < face_count; i++)
                    if (tags[i].kind == k && tags[i].paint == p && tags[i].direction == d) sorted[n++] = faces[i];
                if ((r->count = n - r->first) != 0) r++;
            }
        blocks[k].run_count = (int)(r - blocks[k].runs);
    }
    free(faces); free(tags);
    faces = sorted;
    /* The tall ones stand in the middle. The glass pairs keep to one side of it, the
     * finned ones to the other. Each stands as high above the street as its place
     * allows, the rest of it below. */
    for (i = 0; i < MAP; i++)
        for (k = 0; k < MAP; k++) {
            /* Tall blocks have low ones for neighbours, which keeps the streets in sight. */
            static const u8 glass[8] = {0, 1, 2, 7, 1, 0, 5, 7}, fins[8] = {5, 0, 7, 2, 0, 7, 2, 0}, low[8] = {4, 6, 3, 4, 2, 6, 3, 4}, edge[8] = {3, 6, 4, 2, 3, 7, 6, 3};
            static const u8 reach[KINDS] = {130, 84, 26, 0, 0, 66, 0, 44};     /* how far each kind can sink */
            int x = i - MAP / 2, z = k - MAP / 2, off = x * x + z * z, dice = rnd() >> 4 & 7, tall = (i + k & 1) && off < 90;
            const u8 *from = tall ? x + z > 1 ? glass : fins : off < 90 ? low : edge;
            u32 h = (u32)i * 374761393u + (u32)k * 668265263u;
            for (p = 0; p < 7 && ((i && map[i - 1][k] == from[dice]) || (tall && i && k && map[i - 1][k - 1] == from[dice])
                || (tall && i && map[i - 1][k + 1 & MAP - 1] == from[dice])); p++) dice = dice + 1 & 7;
            map[i][k] = from[dice];
            h = (h ^ h >> 13) * 1274126177u; h ^= h >> 16;
            other[i][k] = (u8)(h >> 9 & 1);
            /* No ledge may lie in the street itself, where the two would flicker. */
            for (p = reach[from[dice]] * (h & 255) >> 8; p; p--) {
                const u8 *at = &ledge[from[dice]][p];
                if (!(at[-1] | at[0] | at[1] | at[2])) break;
            }
            sunk[i][k] = (u8)p;
        }
    return 0;
}

/* -------------------------------------------------------------- drawing */
typedef struct { s32 x, y, z; } step;   /* 1/65536 pixel, S16.15 */
static step along_x[SIDE + 1], along_z[SIDE + 1], up[256];
typedef struct { s32 ux, uy, vx, vy, zx, zy, hx, hy, level; } slope;   /* per pixel right and per line up */
static struct { slope s[PAINTS]; int seen, front; float hx, hy, zx, zy, tx, ty, wx, wy; } view[DIRECTIONS];

#ifdef __WATCOMC__
s32 MUL20(s32 a, s32 b);
#pragma aux MUL20 = "imul edx" "shrd eax,edx,20" parm [eax] [edx] value [eax] modify exact [eax edx];
s32 MUL16(s32 a, s32 b);
#pragma aux MUL16 = "imul eax,edx" "sar eax,16" parm [eax] [edx] value [eax] modify exact [eax];
#else
#define MUL20(a, b) ((s32)(((long long)(a) * (b)) >> 20))
#define MUL16(a, b) ((s32)((s32)(a) * (s32)(b)) >> 16)
#endif

static s32 per_line[1024];              /* 2^20 / n */

#ifndef HOST
void launch_asm(const s32 *base, const copy *c, const copy *last, volatile u32 *regs);
#pragma aux launch_asm "*" parm caller [] modify exact [eax ecx edx];
#endif
/* base: the edges' X (12, 01, 02), Z, Y, the launch */
static void launch(const s32 *base, const copy *c, const copy *last)
{
#ifdef HOST
    for (; c < last; c++) {
        TRI(T_XE12, base[0] + c->x); TRI(T_XE01, base[1] + c->x); TRI(T_XS, base[2] + c->x);
        TRI(T_ZS, base[3] + c->z); TRI(T_YS, base[4] + c->y); TRI(T_GO, base[5]);
    }
#else
    launch_asm(base, c, last, mm3d);
#endif
}

/* The copies in each set of colours; the second starts from other ones. */
static const copy *first[2], *last[2];
static void launch_both(const s32 *base, const face *f, int a)
{
    launch(base, first[0], last[0]);
    if (first[1] < last[1]) {
        TRI(T_GBS, f->other_gb[a]); TRI(T_ARS, f->other_ar[a]);
        launch(base, first[1], last[1]);
    }
    stat_tris += (last[0] - first[0]) + (last[1] - first[1]);
}

/* A face's corners on the screen, relative to its block: x in 1/65536 pixel */
static s32 px[4], pz[4];
static int row[4];
static s32 off[4];                      /* what rounding to a line took away, 20 bits of fraction */
static slope bent;                      /* the current direction's */

static s32 edge(int from, int to, int lines)    /* x per line, 20 bits of fraction */
{
    s32 dx = px[to] - px[from];
    return dx ? MUL20(dx, per_line[lines]) << 4 : 0;
}
#ifdef HOST
#define OUT(i, v) TRI(i, v)
#else
#define OUT(i, v) (out[i] = whole((u32)(v)))
#endif
/* The gradients along a line, when it is drawn to the right or to the left */
static void set_across(const face *f, int rightwards)
{
#ifndef HOST
    volatile u32 *out = mm3d;
#endif
    if (rightwards) {
        OUT(T_UX, bent.ux); OUT(T_VX, bent.vx); OUT(T_ZX, bent.zx);
        if (f->lit) { OUT(T_GBX, f->right_gb); OUT(T_ARX, f->right_r); }
    } else {
        OUT(T_UX, -bent.ux); OUT(T_VX, -bent.vx); OUT(T_ZX, -bent.zx);
        if (f->lit) { OUT(T_GBX, f->left_gb); OUT(T_ARX, f->left_r); }
    }
}
/* The start at corner a and the gradients up an edge from there. Returns the first line's depth. */
static s32 set_along(const face *f, int a, s32 steep)
{
    s32 u = bent.uy, v = bent.vy, z = bent.zy;
#ifndef HOST
    volatile u32 *out = mm3d;
#endif
    if (steep) { u += MUL20(steep, bent.ux); v += MUL20(steep, bent.vx); z += MUL20(steep, bent.zx); }
    /* The texture stays with the true corner, not with the line it was rounded to. */
    OUT(T_UY, u); OUT(T_US, f->u[a] + u + MUL20(off[a], bent.uy));
    OUT(T_VY, v); OUT(T_VS, f->v[a] + v + MUL20(off[a], bent.vy));
    OUT(T_ZY, z);
    if (f->lit) {
        s32 h = bent.hy;
        if (steep) h += MUL20(steep, bent.hx);
        OUT(T_GBY, PACK(MUL16(h, f->climb[1]), MUL16(h, f->climb[2]))); OUT(T_ARY, MUL16(h, f->climb[0]) & 0xffff);
    }
    OUT(T_GBS, f->gb[a]); OUT(T_ARS, f->ar[a]);
    return pz[a] + z;
}

/* Set a shape up and draw the copies. Both return its area in half pixels. */
static u32 city_triangle(int a, int b, int c, const face *f)
{
    int t, h02, h01, h12;
    s32 s02, d, x, base[6];
    if (row[a] < row[b]) { t = a; a = b; b = t; }
    if (row[b] < row[c]) {
        t = b; b = c; c = t;
        if (row[a] < row[b]) { t = a; a = b; b = t; }
    }
    h02 = row[a] - row[c];
    if (h02 <= 0) return 0;
    h01 = row[a] - row[b]; h12 = h02 - h01;
    s02 = edge(a, c, h02);
    d = px[b] - px[a] - h01 * (s02 >> 4);
    if (d > -2048 && d < 2048) return 0;
    set_across(f, d > 0);
    base[3] = set_along(f, a, s02);
    x = h12 ? edge(b, c, h12) : 0;
    TRI(T_X12, x); base[0] = (px[b] << 4) + x;
    x = h01 ? edge(a, b, h01) : 0;
    TRI(T_X01, x); base[1] = (px[a] << 4) + x;
    TRI(T_X02, s02); base[2] = (px[a] << 4) + s02;
    base[4] = row[a] - 1;
    base[5] = h01 << 16 | h12 | (d > 0 ? 0x80000000 : 0);
    launch_both(base, f, a);
    return (u32)((d < 0 ? -d : d) >> 8) * h02 >> 8;
}
/* A parallelogram as two shapes that share no scan line, because a line costs
 * the card about as much as five pixels. a is the lowest corner, b the lower
 * and c the higher one next to it, d the top. The first shape has its long
 * edge from a to c and changes from edge a-b to b-d on the other side. The
 * second is what remains between c and d. */
static u32 city_square(int a, const face *f)
{
    int b = a + 1 & 3, c = a + 3 & 3, d = a + 2 & 3, t, h_ab, h_ac, h_bd, h_cd;
    s32 ab, ac, bd, cd, width, base[6];
    if (row[b] < row[c]) { t = b; b = c; c = t; }
    h_ab = row[a] - row[b]; h_ac = row[a] - row[c]; h_bd = row[b] - row[d]; h_cd = row[c] - row[d];
    if (h_ac <= 0) return 0;
    ac = edge(a, c, h_ac);
    ab = h_ab ? edge(a, b, h_ab) : 0;
    bd = h_bd == h_ac ? ac : h_bd ? edge(b, d, h_bd) : 0;
    width = px[b] - px[a] - h_ab * (ac >> 4);
    if (width > -2048 && width < 2048) return 0;
    set_across(f, width > 0);
    base[3] = set_along(f, a, ac);
    TRI(T_X01, ab); base[1] = (px[a] << 4) + ab;
    TRI(T_X12, bd); base[0] = (px[b] << 4) + bd;
    TRI(T_X02, ac); base[2] = (px[a] << 4) + ac;
    base[4] = row[a] - 1;
    t = width > 0 ? 0x80000000 : 0;
    base[5] = h_ab << 16 | h_ac - h_ab | t;
    launch_both(base, f, a);
    if (h_cd > 0) {
        cd = h_cd == h_ab ? ab : edge(c, d, h_cd);
        base[3] = set_along(f, c, cd);
        TRI(T_X02, cd); base[2] = (px[c] << 4) + cd;
        base[0] = base[1] = (px[b] << 4) + bd * (row[b] - row[c] + 1);
        base[4] = row[c] - 1;
        base[5] = h_cd | t;
        launch_both(base, f, c);
    }
    return (u32)((width < 0 ? -width : width) >> 8) * h_ac >> 7;
}

void city_start(void)
{
    static const int list[] = {TX_STREET, TX_OFFICE, TX_GLASS, TX_HOMES, TX_ROOF, TX_SIGN, TX_GLOW, -1};
    int i;
    load_textures(list);
    for (i = 1; i < 1024; i++) per_line[i] = (1 << 20) / i;
}

#define PLACES 200
static copy place[KINDS][2][PLACES], street[2][4][PLACES];
static int places[KINDS][2], streets[2][4];
static float shown[KINDS];              /* how many of them, counting parts, for the statistics */
static float unit, yaw_c, yaw_s, tilt_c, tilt_s, depth, middle_x, middle_z;

/* From the city to the screen, relative to its middle */
static void project(float x, float z, float h, float *sx, float *sy, float *sz)
{
    float across = x * yaw_c - z * yaw_s, away = x * yaw_s + z * yaw_c;
    *sx = across * unit;
    *sy = -(h * tilt_c + away * tilt_s) * unit;
    *sz = (away * tilt_c - h * tilt_s) * depth;
}
static void fill_steps(step *s, int count, float x, float z, float h)
{
    float sx, sy, sz;
    s32 cx = 0, cy = 0, cz = 0, dx, dy, dz;
    project(x, z, h, &sx, &sy, &sz);
    dx = F2I(sx * 65536); dy = F2I(sy * 65536); dz = F2I(sz * 32768);
    for (; count; count--, s++) { s->x = cx; s->y = cy; s->z = cz; cx += dx; cy += dy; cz += dz; }
}
/* The mipmap level for a texture that moves so many texels a pixel to the
 * right and a line up. Between two levels the card needs two clocks a pixel,
 * so that is kept to a short stretch around the change. */
static s32 level(float ux, float vx, float uy, float vy)
{
    float a = ux * ux + vx * vx, b = uy * uy + vy * vy, l, whole_level;
    if (a < b) { l = a; a = b; b = l; }
    l = 1.4427f * (float)log(a) * .38f + 1.4427f * (float)log(b + a * .02f) * .12f + .12f;
    if (l <= 0) return 0;
    if (l > 6) l = 6;
    whole_level = (float)floor(l); l -= whole_level;
    return F2I((whole_level + clampf((l - .5f) * 4 + .5f, 0, 1)) * 134217728);
}
/* Which way things change on a face when one goes a pixel right or a line up */
static void look_at(int i)
{
    /* The view's axes in the city, per pixel, and the ray */
    float k = 1 / unit, right_x = yaw_c * k, right_z = -yaw_s * k, up_x = yaw_s * tilt_s * k, up_z = yaw_c * tilt_s * k, up_h = tilt_c * k;
    float ray_x = yaw_s * tilt_c, ray_z = yaw_c * tilt_c, ray_h = -tilt_s;
    float nx = direction[i].nx, ny = direction[i].ny, nz = direction[i].nz, facing = nx * ray_x + ny * ray_h + nz * ray_z, a, b, xx, xz, yx, yz;
    view[i].front = facing < -.004f;
    view[i].seen = 0;
    if (!view[i].front) return;
    a = -(nx * right_x + nz * right_z) / facing;
    b = -(nx * up_x + ny * up_h + nz * up_z) / facing;
    xx = right_x + a * ray_x; xz = right_z + a * ray_z; view[i].hx = a * ray_h;
    yx = up_x + b * ray_x; yz = up_z + b * ray_z; view[i].hy = up_h + b * ray_h;
    view[i].zx = a * depth * 32768; view[i].zy = b * depth * 32768;
    view[i].tx = xx * direction[i].tx + xz * direction[i].tz; view[i].ty = yx * direction[i].tx + yz * direction[i].tz;
    if (direction[i].flat) { view[i].wx = xz; view[i].wy = yz; } else { view[i].wx = -view[i].hx; view[i].wy = -view[i].hy; }
}
static const slope *slopes_of(int d, int paint)
{
    slope *s = &view[d].s[paint];
    if (!(view[d].seen >> paint & 1)) {
        float k = 134217728 / span[paint], n = (paint == T_SIGN ? 32 : 128) / span[paint];
        view[d].seen |= 1 << paint;
        s->ux = F2I(view[d].tx * k); s->uy = F2I(view[d].ty * k); s->vx = F2I(view[d].wx * k); s->vy = F2I(view[d].wy * k);
        s->zx = F2I(view[d].zx); s->zy = F2I(view[d].zy); s->hx = F2I(view[d].hx * 65536); s->hy = F2I(view[d].hy * 65536);
        s->level = level(view[d].tx * n, view[d].wx * n, view[d].ty * n, view[d].wy * n);
    }
    return s;
}

/* The blocks on the screen, and which of the streets' four rhythms runs by */
static void find_places(void)
{
    float reach = (400 + 60 * unit) / unit, reach_away = (240 / unit + 250 * tilt_c) / tilt_s + 60, sx, sy, sz, ax, ay, az, bx, by, bz;
    int i, j, i0, i1, j0, j1, k;
    float ex = (float)fabs(yaw_c) * reach + (float)fabs(yaw_s) * reach_away, ez = (float)fabs(yaw_s) * reach + (float)fabs(yaw_c) * reach_away;
    memset(places, 0, sizeof places); memset(shown, 0, sizeof shown); memset(streets, 0, sizeof streets);
    i0 = (int)floor((middle_x - ex) / SIDE); i1 = (int)floor((middle_x + ex) / SIDE);
    j0 = (int)floor((middle_z - ez) / SIDE); j1 = (int)floor((middle_z + ez) / SIDE);
    project(SIDE, 0, 0, &ax, &ay, &az); project(0, SIDE, 0, &bx, &by, &bz);
    for (i = i0; i <= i1; i++) {
        project(i * SIDE - middle_x, j0 * SIDE - middle_z, 0, &sx, &sy, &sz);
        for (j = j0; j <= j1; j++, sx += bx, sy += by, sz += bz) {
            /* its middle on the screen */
            float mx = sx + (ax + bx) * .5f, my = sy + (ay + by) * .5f, r = 46 * unit;
            copy *c;
            int set = other[i & MAP - 1][j & MAP - 1], down = sunk[i & MAP - 1][j & MAP - 1];
            if (mx < -SW / 2 - r || mx > SW / 2 + r || my < -SH / 2 - r) continue;
            k = map[i & MAP - 1][j & MAP - 1];
            if (my - ((blocks[k].tall - down) * tilt_c) * unit > SH / 2 + r) continue;
            if (places[k][set] == PLACES) continue;
            c = &place[k][set][places[k][set]++];
            {
                float high = (blocks[k].tall - down) * tilt_c * unit * .5f, half = r * tilt_s + high;    /* half its height on the screen */
                shown[k] += clampf((SW / 2 + r - (float)fabs(mx)) / (2 * r), 0, 1) * clampf((SH / 2 + half - (float)fabs(my - high)) / (2 * half), 0, 1);
            }
            c->x = F2I(sx * 1048576) + (SW / 2 << 20); c->y = F2I(sy) + SH / 2; c->z = F2I(sz * 32768) + (30000 << 15);
            if (my <= SH / 2 + r) {
                int p = (i * 5 ^ i >> 2) & 3, q = (j * 3 ^ j >> 1) & 3;
                if (streets[0][p] < PLACES) street[0][p][streets[0][p]++] = *c;
                if (streets[1][q] < PLACES) street[1][q][streets[1][q]++] = *c;
            }
            /* What is below the street, the street hides. */
            c->y += F2I(down * tilt_c * unit); c->z += F2I(down * tilt_s * depth * 32768);
        }
    }
}

static void sort_places(copy *c, int n)
{
    int i, j;
    for (i = 1; i < n; i++) {
        copy x = c[i];
        for (j = i; j && c[j - 1].y > x.y; j--) c[j] = c[j - 1];
        c[j] = x;
    }
}
/* For the statistics: how much of a face's copies is on the screen */
static float on_screen(int l, int r, int top, int bottom, const copy *c, const copy *last)
{
    float sum = 0, all = (float)(r - l + 1) * (bottom - top + 1);
    for (; c < last; c++) {
        int x = c->x >> 20, x0 = x + l, x1 = x + r + 1, y0 = c->y + top, y1 = c->y + bottom + 1;
        if (x0 < 0) x0 = 0;
        if (x1 > SW) x1 = SW;
        if (y0 < 0) y0 = 0;
        if (y1 > SH) y1 = SH;
        if (x0 < x1 && y0 < y1) sum += (x1 - x0) * (y1 - y0);
    }
    return sum / all;
}
static int exact;                       /* this frame counts pixels exactly */
static float lights_guessed, lights_counted;
/* A light for every street of a rhythm */
static void light_at(float x, float z, float h, int size, const copy *c, int count)
{
    float sx, sy, sz;
    s32 base[6];
    int px, py;
    project(x, z, h, &sx, &sy, &sz);
    px = F2I(sx - size * .5f); py = F2I(sy - size * .5f);
    base[0] = base[1] = (px + size) << 20; base[2] = px << 20; base[3] = F2I(sz * 32768) - (200 << 15); base[4] = py + size - 1; base[5] = 0x80000000 | size;
    launch(base, c, c + count);
    stat_tris += count;
    lights_guessed += size * size * count;
    if (exact && count) lights_counted += size * size * on_screen(px, px + size - 1, py, py + size - 1, c, c + count);
}
static void light_size(int n)
{
    TRI(T_VX, 0); TRI(T_UY, 0); TRI(T_US, 0); TRI(T_X12, 0); TRI(T_X01, 0); TRI(T_X02, 0); TRI(T_ZX, 0); TRI(T_ZY, 0);
    TRI(T_UX, (1 << 27) / n); TRI(T_VY, -((1 << 27) / n)); TRI(T_VS, (1 << 27) / n * (n - 1));
}

static void city_lights(float t, int beat)
{
    int i, j, k;
    u32 bits;
    /* Lamps along the streets and lights on wheels, hidden behind houses like everything else */
    bits = use(TX_GLOW);
    state(C_LIT | C_MODULATE | C_ZTEST | C_ATEX | C_BILINEAR | bits);
    k = F2I(clampf(9 * unit, 4, 60));
    light_size(k);
    flat_color(255, 170, 80, 0);
    for (i = 0; i < 4; i++) {
        light_at(ROAD - 1, 20, 6, k, street[0][i], streets[0][i]); light_at(ROAD - 1, 48, 6, k, street[0][i], streets[0][i]);
        light_at(34, ROAD - 1, 6, k, street[1][i], streets[1][i]);
    }
    k = F2I(clampf(4.5f * unit, 3, 40));
    light_size(k);
    for (j = 0; j < 2; j++) {
        /* white in front, red behind */
        flat_color(255, j ? 40 : 240, j ? 30 : 200, 0);
        for (i = 0; i < 4; i++) {
            static const u8 start[4][3] = {{3, 22, 51}, {12, 40, 47}, {0, 31, 57}, {8, 15, 44}};
            int n;
            for (n = 0; n < 3; n++) {
                float a = start[i][n] + t * .55f + (j ? -5 : 0), b = start[i][2 - n] - t * .48f + (j ? 5 : 0);
                a -= SIDE * (float)floor(a / SIDE); b -= SIDE * (float)floor(b / SIDE);
                light_at(-3.5f, a, 1.5f, k, street[0][i], streets[0][i]); light_at(3.5f, b, 1.5f, k, street[0][i], streets[0][i]);
                light_at(b, -3.5f, 1.5f, k, street[1][i], streets[1][i]); light_at(a, 3.5f, 1.5f, k, street[1][i], streets[1][i]);
            }
        }
    }
    /* Warning lights on the towers, on the beat */
    k = F2I(clampf((4 + 12 * beat / 255.0f) * unit, 3, 60));
    light_size(k);
    flat_color(255, 50, 40, 0);
    for (i = 0; i < 2; i++) {
        light_at(32, 32, 250, k, place[0][i], places[0][i]);
        light_at(23, 23, 206, k, place[1][i], places[1][i]);
    }
}

/* unit_pixels: pixels per unit; the angles in turns; x and z: what is in the middle */
void city_draw(float x, float z, float unit_pixels, float yaw, float tilt, float t, int beat)
{
    int i, j, k, paint, flat = 0, sorted = 0;
    static float correct, correct_lights;
    float guessed = 0, counted = 0;
    s32 lod = -1;
    u32 bits;
    unit = unit_pixels; middle_x = x; middle_z = z;
    yaw_c = fcos1(yaw); yaw_s = fsin1(yaw); tilt_c = fcos1(tilt); tilt_s = fsin1(tilt);
    depth = 28000 / ((240 / unit + 250) / tilt_s + 500);

    clear_z();
    /* The streets: one rectangle, its texture turned and squeezed */
    bits = use(TX_STREET);
    state(C_TEX | C_WRAP | C_ZLESS | C_TRILINEAR | bits);
    {
        float s = 134217728 / (SIDE * unit), ux = yaw_c * s, vx = -yaw_s * s, uy = -yaw_s / tilt_s * s, vy = -yaw_c / tilt_s * s;
        float u = x / SIDE, v = z / SIDE;
        u -= (float)floor(u); v -= (float)floor(v);
        {
            float n = 1 / 524288.0f;         /* 256 texels */
            TRI(T_DS, level(ux * n, vx * n, uy * n, vy * n));
        }
        {
            /* The depth, so that it hides what is below: a line up, and at the lowest line */
            s32 up_z = F2I(tilt_c / (tilt_s * unit) * depth * 32768);
            TRI(T_ZX, 0); TRI(T_ZY, up_z); TRI(T_ZS, (30002 << 15) - up_z * (SH / 2 - 1));
        }
        quad(0, 0, SW, SH, F2I(u * 134217728 - 320 * ux - 240 * uy), F2I(v * 134217728 - 320 * vx - 240 * vy), F2I(ux), F2I(vx), F2I(uy), F2I(vy));
    }
    /* Meanwhile: */
    find_places();
    fill_steps(along_x, SIDE + 1, 1, 0, 0); fill_steps(along_z, SIDE + 1, 0, 1, 0); fill_steps(up, 256, 0, 0, 1);
    for (i = 0; i < directions; i++) look_at(i);
    /* Close up, few copies are drawn and much of them is outside: every eighth
     * frame counts exactly and corrects the guess for the others. */
    for (k = i = 0; k < KINDS; k++) i += places[k][0] + places[k][1];
    exact = stat_exact && i < 60;
    if (i >= 60 || !correct) correct = correct_lights = 1;
    lights_guessed = lights_counted = 0;

    for (paint = 0; paint < PAINTS; paint++) {
        bits = use(paper[paint]);
        state(C_LIT | C_MODULATE | C_WRAP | C_ZLESS | C_TRILINEAR | bits);
        for (k = 0; k < KINDS; k++) {
            const run *r = blocks[k].runs, *end = r + blocks[k].run_count;
            u32 area = 0;
            s32 left = 0x7fffffff, right = -0x7fffffff;
            if (!(places[k][0] + places[k][1])) continue;
            /* From top to bottom, and how far they reach to the sides */
            for (i = 0; i < 2; i++) {
                const copy *c = place[k][i], *stop = c + places[k][i];
                if (!sorted) sort_places(place[k][i], places[k][i]);
                for (; c < stop; c++) {
                    s32 q = c->x >> 4;
                    if (q < left) left = q;
                    if (q > right) right = q;
                }
            }
            left = (SW << 16) - left; right = -right;
            for (; r < end; r++) {
                face *f, *stop;
                if (r->paint != paint || !view[r->direction].front) continue;
                bent = *slopes_of(r->direction, paint);
                if (bent.level != lod) { lod = bent.level; TRI(T_DS, lod); }
                for (f = &faces[r->first], stop = f + r->count; f < stop; f++) {
                    int lowest = -30000, highest = 30000, a = 0, out_left = 0, out_right = 0;
                    for (j = 0; j < 4; j++) {
                        const step *p = &along_x[f->at[j][0]], *q = &along_z[f->at[j][1]], *h = &up[f->at[j][2]];
                        px[j] = p->x + q->x;
                        off[j] = p->y + q->y + h->y;
                        row[j] = off[j] + 32768 >> 16;
                        off[j] = off[j] - (row[j] << 16) << 4;
                        pz[j] = p->z + q->z + h->z;
                        if (row[j] > lowest) { lowest = row[j]; a = j; }
                        if (row[j] < highest) highest = row[j];
                        out_left += px[j] < right; out_right += px[j] > left;
                    }
                    if (out_left == 4 || out_right == 4) continue;
                    /* Only the copies that have it on the screen */
                    for (i = 0; i < 2; i++) {
                        const copy *c = place[k][i], *stop = c + places[k][i];
                        while (c < stop && c->y + lowest <= 0) c++;
                        while (c < stop && stop[-1].y + highest >= SH) stop--;
                        first[i] = c; last[i] = stop;
                    }
                    if (first[0] == last[0] && first[1] == last[1]) continue;
                    if (f->lit) {
                        s32 g = MUL16(bent.hx, f->climb[1]), b = MUL16(bent.hx, f->climb[2]), q = MUL16(bent.hx, f->climb[0]);
                        f->right_gb = PACK(g, b); f->left_gb = PACK(-g, -b); f->right_r = q & 0xffff; f->left_r = -q & 0xffff;
                        flat = 0;
                    } else if (!flat) {
                        TRI(T_GBX, 0); TRI(T_ARX, 0); TRI(T_GBY, 0); TRI(T_ARY, 0);
                        flat = 1;
                    }
                    {
                        u32 size = f->square ? city_square(a, f)
                            : city_triangle(0, 1, 2, f) + city_triangle(0, 2, 3, f);
                        area += size;
                        if (exact && size) {
                            int l = px[0], r = px[0];
                            for (j = 1; j < 4; j++) { if (px[j] < l) l = px[j]; if (px[j] > r) r = px[j]; }
                            for (i = 0; i < 2; i++) counted += (size >> 1) * on_screen(l >> 16, r >> 16, highest, lowest, first[i], last[i]);
                        }
                    }
                }
            }
            guessed += (area >> 1) * shown[k];
        }
        sorted = 1;
    }
    if (exact && guessed > 0) correct = counted / guessed;
    stat_pixels += (u32)(guessed * correct);
    TRI(T_DS, 0);

    city_lights(t, beat);
    if (exact && lights_guessed > 0) correct_lights = lights_counted / lights_guessed;
    stat_pixels += (u32)(lights_guessed * correct_lights);

    /* Haze over the far end */
    state(C_GOURAUD | C_NOZ | C_ASRC);
    TRI(T_GBX, 0); TRI(T_ARX, 0);
    TRI(T_GBY, 0); TRI(T_ARY, (170 << 7) / 260 << 16); TRI(T_GBS, PACK(20 << 7, 72 << 7)); TRI(T_ARS, PACK(0, 26 << 7));
    quad(0, 0, SW, 260, 0, 0, 0, 0, 0, 0);
}
