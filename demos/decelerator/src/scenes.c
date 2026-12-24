/* What the demo shows. Every scene is drawn from the frame number alone,
 * except those that feed a picture back into the next one. */
#include "scenes.h"
#include "beats.h"
#include "mesh.h"
#include "city.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include "logo.h"

int detail = 256, show_stats = 1;
float stat_fps = 60;
int ring_ready;
static const char *now_detail;          /* replaces the caption's second line */
static int milestone;                   /* the counter alone, once it is past a million: 1 + the frame that began */

#define MAX_VERTS 4096
static vtx sv[MAX_VERTS];

/* The pictures answer to the song's own drums, as hard as those are played. */
#define SIXTEENTH (BEAT / 4)
#define SIXTEENTHS ((int)sizeof beats)
static float scene_start;               /* in frames; t counts from there */
static float beat_pulse(float t)        /* up to 1 on a hit, falling to 0 within a beat */
{
    float f = (t + scene_start) * (1.0f / SIXTEENTH), best = 0;
    int now = (int)floor(f + .02f), i;
    for (i = now; i > now - 4; i--)
        if (i >= 0 && i < SIXTEENTHS && beats[i]) {
            float left = clampf(1 - (f - i) * .25f, 0, 1), pulse = left * left * beats[i] * (1 / 9.0f);
            if (pulse > best) best = pulse;
        }
    return best;
}
static float since_hit(float t)         /* frames since the last hard one */
{
    float f = (t + scene_start) * (1.0f / SIXTEENTH);
    int now = (int)floor(f + .02f), i;
    for (i = now; i > now - 32; i--)
        if (i >= 0 && i < SIXTEENTHS && beats[i] >= 8) return f > i ? (f - i) * SIXTEENTH : 0;
    return 1000;
}
static float bar_pulse(float t)
{
    float f = 1 - (float)fmod(t, BAR) / BAR;
    f *= f;
    return f * f;
}

/* -------------------------------------------------------------- meshes */
static mesh knot, small_knot, logo;

/* A tube along a (p, q) torus knot */
static int make_knot(mesh *m, int p, int q, int along, int around, float major, float minor, float tube)
{
    int i, j, range[1][2];
    vert *made = malloc(along * around * sizeof *made);
    m->t = malloc(2 * along * around * sizeof *m->t);
    if (!made || !m->t) return 1;
    for (i = 0; i < along; i++) {
        float c[3][3], tx, ty, tz, bx, by, bz, nx, ny, nz, l;
        for (j = 0; j < 3; j++) {
            float a = (i + (j - 1) * .5f) / along, r = major + minor * fcos1(a * q);
            c[j][0] = r * fcos1(a * p); c[j][1] = r * fsin1(a * p); c[j][2] = minor * 1.1f * fsin1(a * q);
        }
        tx = c[2][0] - c[0][0]; ty = c[2][1] - c[0][1]; tz = c[2][2] - c[0][2];
        /* towards the axis, made square to the tangent */
        nx = c[1][0]; ny = c[1][1]; nz = c[1][2] * 2;
        l = (nx * tx + ny * ty + nz * tz) / (tx * tx + ty * ty + tz * tz);
        nx -= l * tx; ny -= l * ty; nz -= l * tz;
        l = 1 / (float)sqrt(nx * nx + ny * ny + nz * nz);
        nx *= l; ny *= l; nz *= l;
        bx = ty * nz - tz * ny; by = tz * nx - tx * nz; bz = tx * ny - ty * nx;
        l = 1 / (float)sqrt(bx * bx + by * by + bz * bz);
        bx *= l; by *= l; bz *= l;
        for (j = 0; j < around; j++) {
            float co = fcos1((float)j / around), si = fsin1((float)j / around);
            vert *v = &made[i * around + j];
            int i1 = (i + 1) % along, j1 = (j + 1) % around;
            u16 *t = m->t[2 * (i * around + j)];
            v->nx = nx * co + bx * si; v->ny = ny * co + by * si; v->nz = nz * co + bz * si;
            v->x = c[1][0] + v->nx * tube; v->y = c[1][1] + v->ny * tube; v->z = c[1][2] + v->nz * tube;
            t[0] = i * around + j; t[1] = i * around + j1; t[2] = i1 * around + j;
            t[3] = i1 * around + j; t[4] = i * around + j1; t[5] = i1 * around + j1;
        }
    }
    range[0][0] = 0; range[0][1] = along * around;
    i = mesh_make(m, made, along * around, 2 * along * around, 1, range, 1);
    free(made);
    return i;
}

/* ------------------------------------------------------------ backdrops */
/* The whole screen in one command: a turned and scaled texture */
static void rotozoom(float cu, float cv, float scale, float angle)
{
    float s = scale * 134217728 / 640, dx = fcos1(angle) * s, dy = fsin1(angle) * s;
    /* kept in one turn of the texture so that the fractions fit */
    cu -= (float)floor(cu); cv -= (float)floor(cv);
    quad(0, 0, SW, SH, F2I(cu * 134217728 - 320 * dx + 240 * dy), F2I(cv * 134217728 - 320 * dy - 240 * dx),
         F2I(dx), F2I(dy), F2I(-dy), F2I(dx));
}

#define STARS 500
#define STAR_NEAR 164                   /* depths in 1/4096 */
static struct { float x, y, z; } star[STARS];
static struct { s16 x, y, z; } star_place[STARS];
static s16 star_scale[4096 + STAR_NEAR];
static u8 star_size[4096 + STAR_NEAR];
static void make_stars(void)
{
    int i;
    for (i = 0; i < STARS; i++) {
        star[i].x = frnd(); star[i].y = frnd(); star[i].z = rnd() / 32768.0f;
        star_place[i].x = (s16)(star[i].x * 90 * 32); star_place[i].y = (s16)(star[i].y * 90 * 32); star_place[i].z = (s16)(star[i].z * 4096);
    }
    for (i = STAR_NEAR; i < 4096 + STAR_NEAR; i++) {
        star_scale[i] = (s16)(4096 * 256 / i);
        star_size[i] = (u8)F2I(clampf(1.6f * 4096 / i + 1.5f, 3, 26));
    }
}
static void stars(float t, float speed, int count, int bright)
{
    u32 bits = use(TX_GLOW);
    int i, near_by = F2I(t * speed * 4096);
    state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits);
    for (i = 0; i < count; i++) {
        int z = ((star_place[i].z - near_by) & 4095) + STAR_NEAR, scale = star_scale[z], size = star_size[z];
        if ((i & 63) == 0) {
            int k = i & 64 ? 255 : 170;
            flat_color(k * bright >> 8, k * bright >> 8, bright, 0);
        }
        sprite_at(320 + (star_place[i].x * scale >> 13) - (size >> 1), 240 + (star_place[i].y * scale >> 13) - (size >> 1), size);
    }
}

/* --------------------------------------------------------------- intro */
static void intro_start(void)
{
    static const int list[] = {TX_CLOUD, TX_GLOW, -1};
    load_textures(list);
}
static const struct { float bar, length; const char *line[2]; } cards[] = {
    {.5f, 1.4f, {"1996", 0}},
    {2, 1.9f, {"THEY CALLED THE VIRGE", "A 3D DECELERATOR"}},
    {4, 1.9f, {"THEY WERE RIGHT", 0}},
    {6, 1.75f, {"SO WE BUILT", "A FAST ONE"}},
};
static void intro_draw(float t)
{
    float rise = smooth(0, 5 * BAR, t), z = 1 - t / (10.0f * BAR);
    int i, k = (int)(200 * rise);
    u32 bits = use(TX_CLOUD);
    /* Four screens of filtered, blended clouds: one command each */
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_BILINEAR | bits);
    flat_color(k * 50 >> 8, k * 60 >> 8, k * 110 >> 8, 0);
    rotozoom(.3f + t * .0002f, .5f, .9f * z + .2f, t * .0001f);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_ATEX | C_BILINEAR | bits);
    flat_color(k * 110 >> 8, k * 100 >> 8, k * 200 >> 8, 0);
    rotozoom(.7f - t * .0004f, .2f + t * .0002f, 1.2f * z * z + .15f, -t * .00015f);
    stars(t, .0016f, 260, (int)(60 + 195 * rise));
    bits = use(TX_CLOUD);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_ATEX | C_BILINEAR | bits);
    flat_color(k * 200 >> 8, k * 170 >> 8, k * 240 >> 8, 0);
    rotozoom(.15f + t * .0005f, .8f, 1.0f * z * z * z + .12f, .3f + t * .0002f);
    text_begin();
    for (i = 0; i < 4; i++) {
        float s = t - cards[i].bar * BAR, out = cards[i].length * BAR, a, zoom;
        int j;
        if (s < 0 || s >= out) continue;
        a = smooth(0, 14, s) * (1 - smooth(out - 16, out, s));
        zoom = 1 + .10f * (s / out) + 1.2f * (1 - smooth(0, 12, s));
        text_colors(mix_rgb(0x201038, 0xffffff, a), mix_rgb(0x201038, 0x080018, a));
        if (a < .04f) continue;
        for (j = 0; j < 2; j++)
            if (cards[i].line[j]) {
                float size = i == 0 ? 3.2f : 1.15f;
                text_centered(0, CX, (cards[i].line[1] ? 200.0f + j * 48 : 200) - (size * zoom - size) * 13,
                              cards[i].line[j], size * zoom, 3 * zoom);
            }
    }
    /* The last bar blows up into the title. */
    if (t > 7.7f * BAR) cover(255, 255, 255, (int)(255 * (t / BAR - 7.7f) * (1 / .3f)));
}

/* --------------------------------------------------------------- title */
static u32 feedback[2];
static int feedback_side, feedback_clear;
static u32 feed_wrap;                   /* C_WRAP: no black comes in from the edges */
#define FEED 256
/* The loop goes round 60 times a second, however many frames are drawn. */
static int feed_now = 1;
static void feed_clock(float frame)
{
    static float last, since;
    since += frame - last; last = frame;
    if (since < 0 || since > 2) since = 1;
    feed_now = !free_running || since >= 1;
    if (feed_now) since = free_running ? since - 1 : 0;
}
static void title_start(void)
{
    static const int list[] = {TX_CLOUD, TX_GLOW, TX_CHROME, -1};
    load_textures(list);
    feedback[0] = tex_alloc(FEED * FEED * 2);
    feedback[1] = tex_alloc(FEED * FEED * 2);
    feedback_clear = 1; feed_wrap = 0;
}
static void start_feed(void)
{
    if (!feedback_clear) return;
    target_texture(feedback[0], FEED, FEED); clear_color(0);
    target_texture(feedback[1], FEED, FEED); clear_color(0);
    feedback_clear = 0;
}
/* Draws the last picture into the other buffer, scaled, turned and dimmed.
 * What follows is drawn on top of it. */
static void feed(float zoom, float angle, float cx, float cy, int r, int g, int b)
{
    float s = zoom * 134217728 / FEED, dx = fcos1(angle) * s, dy = fsin1(angle) * s;
    start_feed();
    feedback_side ^= 1;
    target_texture(feedback[feedback_side], FEED, FEED);
    texture(feedback[feedback_side ^ 1], FEED * 2);
    state(C_LIT | C_MODULATE | C_NOZ | C_BILINEAR | F_1555 | C_SIZE(8) | C_DEST16 | feed_wrap);
    SET3D(S_BORDER, 0);
    flat_color(r, g, b, 255);
    quad(0, 0, FEED, FEED, F2I((cx - cx * fcos1(angle) * zoom + cy * fsin1(angle) * zoom) * 134217728),
         F2I((cy - cx * fsin1(angle) * zoom - cy * fcos1(angle) * zoom) * 134217728), F2I(dx), F2I(dy), F2I(-dy), F2I(dx));
}
/* That picture on the screen, stretched over all of it */
static void show_feed(int alpha, int r, int g, int b)
{
    target_screen();
    texture(feedback[feedback_side], FEED * 2);
    state((alpha == 255 ? C_LIT | C_MODULATE : C_LIT | C_MODULATE | C_ASRC) | C_WRAP | C_NOZ | C_BILINEAR | F_1555 | C_SIZE(8));
    flat_color(r, g, b, alpha);
    quad(0, 0, SW, SH, 0, 0, 134217728 / 640, 0, 0, 134217728 / 480);
}

/* The feedback gets the logo's halves in turns: the trails last much longer. */
#define HALF 6
static int half;
static float apart;                     /* 0 to 1: the letters fly off */
static void draw_half(void)
{
    mesh m = logo;
    if (half) { m.t += logo_letters[HALF].triangle; m.triangles -= logo_letters[HALF].triangle; }
    else m.triangles = logo_letters[HALF].triangle;
    mesh_draw(&m, mesh_twin, 0);
}
static void logo_letters_at(float t, float zoom, mat3 r, float py)
{
    int i;
    if (feed_now) half ^= 1;
    for (i = 0; i < LOGO_LETTERS; i++) {
        /* Each letter flies in on its own sixteenth. */
        float in = 1 - smooth(0, 20, t - i * 3), s = .158f;
        mat3 q;
        rotation(q, in * .8f + apart * (.7f + i * .09f) + .012f * fsin1(t * .006f + i * .09f), in * .5f + apart * (i & 1 ? .6f : -.8f), 0);
        {
            mat3 m;
            int a, b;
            for (a = 0; a < 3; a++)
                for (b = 0; b < 3; b++)
                    m[a][b] = r[a][0] * q[0][b] + r[a][1] * q[1][b] + r[a][2] * q[2][b];
            /* the letter turns about its own centre */
            {
                float cx = logo_letters[i].x * s, lift = .10f * fsin1(t * .0104f - i * .08f);
                float x = r[0][0] * cx + r[0][1] * lift, y = r[1][0] * cx + r[1][1] * lift, z = r[2][0] * cx + r[2][1] * lift;
                x += apart * cx * 1.6f; y += apart * ((i * 7 % 11) * .5f - 2.2f); z -= apart * (i % 3) * 1.4f;
                mesh_transform(&logo, i, m, x, y + py, z + zoom + in * -6 * (i & 1 ? .6f : .8f) + in * 3, s, feed_now && (i >= HALF) == half ? TWIN_SMALL : TWIN_NONE, 0);
            }
        }
    }
}
static void title_draw(float t)
{
    mat3 r;
    float beat = beat_pulse(t), out = smooth(7.3f * BAR, 8 * BAR, t);
    u32 bits;
    static const u32 tint[4] = {0xff9040, 0xff50c0, 0x60a0ff, 0x50ffd0};
    u32 color = mix_rgb(tint[(int)(t / BAR) & 3], tint[((int)(t / BAR) + 1) & 3], smooth(.6f, 1, (float)fmod(t / BAR, 1)));
    /* The large layers first. The card fills them while the CPU turns the
     * letters, so the rays on the screen are the frame before's. */
    start_feed();
    show_feed(255, 255, 255, 255);
    if (t > 20 && out < .4f) {          /* none under the flash, nor behind the huge letters at the end */
        float k = smooth(20, 60, t) * (1 - out * 2.5f);
        bits = use(TX_CLOUD);
        state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_ATEX | C_BILINEAR | bits);
        flat_color((int)(70 * k), (int)(40 * k), (int)(120 * k), 0);
        rotozoom(t * .0006f, .4f, .55f, t * .0002f);
    }
    clear_z();
    rotation(r, .045f * fsin1(t * .0026f), .03f * fsin1(t * .0034f + .2f), .008f * fsin1(t * .005f));
    apart = 0;
    logo_letters_at(t, 8.2f - out * 6.9f - beat * .12f, r, .25f);

    if (feed_now) {
        /* Rays: the letters, small, over the zoomed picture before */
        feed(.965f - .012f * beat, .0012f * fsin1(t * .004f), .5f, .47f, 247, 240, 247);
        bits = use(TX_CHROME);
        state(C_LIT | C_MODULATE | C_NOZ | C_BILINEAR | bits | C_DEST16);
        flat_color((color >> 16 & 255) * (int)(170 + 85 * beat) >> 8, (color >> 8 & 255) * (int)(170 + 85 * beat) >> 8,
                   (color & 255) * (int)(170 + 85 * beat) >> 8, 255);
        if (out < .6f) draw_half();
    }

    target_screen();
    stars(t, .004f, 300, 255);
    bits = use(TX_CHROME);
    state(C_TEX | C_ZLESS | C_BILINEAR | bits);
    mesh_draw(&logo, mesh_point, DRAW_Z);

    if (t > 2 * BAR && out <= 0) {
        float a = smooth(2 * BAR, 2.3f * BAR, t);
        text_begin();
        text_colors(mix_rgb(0x201030, 0xffffff, a), 0x100820);
        text_centered(0, CX, 352, "S3 VIRGE/DX  +  486DX4", .9f, 3 + 24 * (1 - a));
    }
    if (t > 4 * BAR && out <= 0) {
        float a = smooth(4 * BAR, 4.3f * BAR, t);
        text_colors(mix_rgb(0x201030, 0x80e0ff, a), 0x100820);
        text_centered(1, CX, 392, "640 X 480   24 BIT", 1, 2.2f + 9 * (1 - a));
    }
    if (t < 20) cover(255, 255, 255, (int)(255 * (1 - t / 20)));
    if (t > 8 * BAR - 12) cover(255, 255, 255, (int)(255 * (t - 8 * BAR + 12) / 12));
}

/* -------------------------------------------------------------- tunnel */
#define SEGMENTS 20
#define RINGS 21
static void tunnel_start(void)
{
    static const int list[] = {TX_TUNNEL, TX_GLOW, TX_HOOP, TX_CORE, -1};
    load_textures(list);
}
/* The way travelled: faster in the second half */
static float way(float t)
{
    float s = t - 4 * BAR;
    return t * .20f + (s > 0 ? s * s * .00022f : 0);
}
/* Neon hoops, so placed that one leaves the screen on every beat. The
 * tunnel's cross-section is a circle on the screen, so each is one rectangle. */
#define HOOPS 9
static u32 hoop_color(int beat)
{
    static const u32 pair[4][2] = {{0xff8830, 0x3098ff}, {0xff8830, 0x30b8d8}, {0xff5838, 0x3098ff}, {0xffa040, 0x6080ff}};
    return beat & 3 ? pair[(beat >> 3) & 3][beat & 1] : 0xffe0b0;
}
static float path_x(float z) { return 2.1f * fsin1(z * .0131f) + 1.1f * fsin1(z * .0243f + .3f); }
static float path_y(float z) { return 1.7f * fsin1(z * .0157f + .15f) + .8f * fsin1(z * .0291f); }
static void tunnel_draw(float t)
{
    static const u32 mood[4] = {0x201048, 0x002c48, 0x481c10, 0x300c44};
    float kick = beat_pulse(t), cz = way(t) - .12f * kick, wave = since_hit(t) * 1.5f, roll = .12f * fsin1(t * .0021f) + t * .0004f;
    float x0, y0, sx, sy, cr = fcos1(roll), sr = fsin1(roll);
    int i, j, ring, first, part = (int)(t / (2 * BAR)) & 3;
    u32 fog = mix_rgb(mood[part], mood[(part + 1) & 3], smooth(.8f, 1, (float)fmod(t / (2 * BAR), 1)));
    u32 bits;
    static const float ahead[RINGS] = {.42f, .8f, 1.25f, 1.8f, 2.4f, 3.1f, 3.9f, 4.8f, 5.9f, 7.2f, 8.8f, 10.6f, 12.7f, 15.2f,
                                       18, 21.3f, 25, 28.5f, 32, 35.8f, 40};
    float bend[15][2];                      /* the path ahead, every 2 units */
    static s32 circle[SEGMENTS + 1][2];
    static float fade[RINGS];
    int shifts[RINGS];
    int beat = (int)(t / BEAT), hoop;
    float hoop_at[HOOPS];                   /* distances */
    u32 hoops[HOOPS];
    if (!circle[0][0]) {
        for (j = 0; j <= SEGMENTS; j++) {
            circle[j][0] = F2I(4096 * fcos1((float)j / SEGMENTS)); circle[j][1] = F2I(4096 * fsin1((float)j / SEGMENTS));
        }
        for (i = 0; i < RINGS; i++) fade[i] = (float)exp(-ahead[i] * .085f);
    }
    fog = mix_rgb(fog, 0xffffff, kick * .10f);
    SET3D(S_FOG, fog);
    clear_color(fog);
    x0 = path_x(cz); y0 = path_y(cz);
    sx = (path_x(cz + 2) - x0) * .5f; sy = (path_y(cz + 2) - y0) * .5f;
    for (i = 0; i < HOOPS; i++) {
        hoop_at[i] = way((beat + i) * BEAT) + 1.2f - cz;
        hoops[i] = hoop_color(beat + i);
    }
    first = hoop = 0;
    for (i = 0; i < RINGS; i++) {
        float d = ahead[i], z = cz + d, w = 1 / d, px = path_x(z) - x0 - sx * d, py = path_y(z) - y0 - sy * d;
        float k = 16 * 360 * w, tw = z * .012f, f, light, r, g, b, wt, v = z * .25f - (float)floor(cz * .25f);
        s32 ww = F2I(w * .42f * 134217728), fog_here, middle_x, middle_y, cx, cs, lx, ls, u, du, vv, red, green, blue;
        vtx *o = &sv[first];
        wt = ww * .125f;
        /* A wave of light runs ahead from every hit. */
        f = (float)fabs(d - wave);
        light = 50 + 110 * clampf(1 - f * .26f, 0, 1);
        r = light * .8f; g = light; b = light * 1.5f;
        /* The next hoops shine on the wall, further where the corners are far apart. */
        while (hoop < HOOPS - 1 && hoop_at[hoop + 1] < d) hoop++;
        for (j = hoop; j < hoop + 2 && j < HOOPS; j++) {
            f = (hoop_at[j] - d) * (d < 5 ? 1.1f : 5.5f / d);
            f = (300 + 120 * kick) / (255 * (1 + f * f));
            r += f * (hoops[j] >> 16 & 255); g += f * (hoops[j] >> 8 & 255); b += f * (hoops[j] & 255);
        }
        fog_here = F2I(fade[i] * 32640);
        middle_x = 5120 + F2I((px * cr - py * sr) * k); middle_y = 3848 - F2I((px * sr + py * cr) * k);
        cx = F2I(1.5f * k * fcos1(tw + roll)); cs = F2I(1.5f * k * fsin1(tw + roll));
        lx = F2I(.28f * 4096 * fcos1(tw)); ls = F2I(.28f * 4096 * fsin1(tw));     /* lit from above */
        red = F2I(r * 128); green = F2I(g * 128); blue = F2I(b * 128);
        u = 0; du = F2I(wt * 3 / SEGMENTS); vv = F2I(v * wt);
        f = v > 8 ? wt * v : (float)ww;
        for (j = 0; f > 32000; j++) f *= .5f;
        shifts[i] = j;
        for (j = 0; j <= SEGMENTS; j++, o++) {
            s32 c = circle[j][0], s = circle[j][1], shade = 4096 + (lx * s + ls * c >> 12), q;
            o->x = middle_x + (cx * c - cs * s >> 12);
            o->y = middle_y - (cx * s + cs * c >> 12) & ~15;
            o->w = ww;
            o->u = u; u += du;
            o->v = vv;
            q = red * shade >> 12; o->r = q > 32640 ? 32640 : q;
            q = green * shade >> 12; o->g = q > 32640 ? 32640 : q;
            q = blue * shade >> 12; o->b = q > 32640 ? 32640 : q;
            o->a = fog_here;
        }
        first += SEGMENTS + 1;
    }
    for (hoop = HOOPS - 1; hoop >= 0 && hoop_at[hoop] > ahead[RINGS - 1]; hoop--) ;
    bits = 0;
    for (ring = RINGS - 2; ring >= 0; ring--) {
        vtx *n = &sv[ring * (SEGMENTS + 1)], *f = n + SEGMENTS + 1;
        if (!bits) {
            bits = use(TX_TUNNEL);
            state(C_LIT_P | C_MODULATE | C_WRAP | C_NOZ | C_FOG | C_TRILINEAR | bits);
        }
        TRI(T_DS, F2I(clampf((float)log(ahead[ring] * .55f) * 1.4427f, 0, 5) * 134217728));
        for (j = 0; j < SEGMENTS; j++) {
            tri_world_fast(&f[j], &f[j + 1], &n[j], shifts[ring], 0);
            tri_world_fast(&n[j], &f[j + 1], &n[j + 1], shifts[ring], 0);
        }
        /* The hoops in this stretch, before nearer walls hide them */
        for (; hoop >= 0 && hoop_at[hoop] > ahead[ring]; hoop--) {
            float d = hoop_at[hoop], w = 360 / d, x = path_x(cz + d) - x0 - sx * d, y = path_y(cz + d) - y0 - sy * d;
            float size = 2 * 1.5f * w, k = (float)exp(-d * .055f);
            u32 c = mix_rgb(fog, hoops[hoop], k);
            if (d < 1) continue;
            bits = use(TX_HOOP);
            state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_MIP | bits);
            TRI(T_DS, F2I(clampf((float)log(128 / size) * 1.4427f, 0, 5) * 134217728));
            flat_color(c >> 16 & 255, c >> 8 & 255, c & 255, 0);
            sprite(CX + (x * cr - y * sr) * w, CY - (x * sr + y * cr) * w, size);
            if (d < 16) {
                j = (int)(255 * (1 - d * (1 / 16.0f)));
                c = mix_rgb(c, 0xffffff, j * (1 / 255.0f));
                use(TX_CORE);
                flat_color(c >> 16 & 255, c >> 8 & 255, c & 255, 0);
                sprite(CX + (x * cr - y * sr) * w, CY - (x * sr + y * cr) * w, size);
            }
            bits = 0;
        }
    }
    TRI(T_DS, 0);
    /* Sparks fly past along the walls. */
    for (i = 0; i < 15; i++) {
        bend[i][0] = path_x(cz + 2 * i) - x0 - sx * 2 * i;
        bend[i][1] = path_y(cz + 2 * i) - y0 - sy * 2 * i;
    }
    bits = use(TX_GLOW);
    state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits);
    flat_color(255, 220, 160, 0);
    for (i = 0; i < 150; i++) {
        float d = star[i].z * 24 - way(t) * 2.1f, x, y, w, q = star[i].x * .5f;
        d = d - (float)floor(d / 24) * 24 + .3f;
        w = 1 / d;
        j = F2I(d * .5f - .5f);
        x = d * .5f - j;
        y = MIX(bend[j][1], bend[j + 1][1], x) + 1.15f * fsin1(q + d * .02f);
        x = MIX(bend[j][0], bend[j + 1][0], x) + 1.15f * fcos1(q + d * .02f);
        if (i == 75) flat_color(120, 240, 255, 0);
        sprite(CX + (x * cr - y * sr) * 360 * w, CY - (x * sr + y * cr) * 360 * w, clampf(34 * w, 2, 90));
    }
    if (t < 20) cover(255, 255, 255, (int)(255 * (1 - t / 20)));
}

/* ---------------------------------------------------------- the mirror */
static void mirror_start(void)
{
    static const int list[] = {TX_CLOUD, TX_CHROME, TX_GOLD, TX_FLOOR, TX_GLOW, -1};
    load_textures(list);
}
static void floor_plane(float height, float shift, float yaw, float horizon)
{
    /* Strips from the horizon down; each corner of a strip is a ray onto the plane */
    static const float rows[] = {1.5f, 14, 48, 130, 330};
    int i, j;
    vtx p[5][3];
    for (i = 0; i < 5; i++) {
        float d = height * FOCAL / rows[i], w = 1 / d;
        s32 ww = F2I(w * 134217728 * (height * FOCAL / 330));
        for (j = 0; j < 3; j++) {
            float x = (j - 1) * 330 * d / FOCAL, tu, tv;
            tu = (x * fcos1(yaw) + d * fsin1(yaw)) * .22f;
            tv = (-x * fsin1(yaw) + d * fcos1(yaw)) * .22f + shift;
            p[i][j].x = 5120 + (j - 1) * 330 * 16;
            p[i][j].y = F2I((horizon + rows[i]) * 16);
            p[i][j].w = ww;
            p[i][j].z = ZBUF(w);
            p[i][j].u = F2I(tu * ww * .0625f);
            p[i][j].v = F2I(tv * ww * .0625f);
            p[i][j].r = p[i][j].g = p[i][j].b = 255 * 128;
            p[i][j].a = F2I(clampf(1 - d * .035f, 0, 1) * 32640);
        }
    }
    for (i = 0; i < 4; i++)
        for (j = 0; j < 2; j++) {
            tri_worldz(&p[i][j], &p[i][j + 1], &p[i + 1][j]);
            tri_worldz(&p[i + 1][j], &p[i][j + 1], &p[i + 1][j + 1]);
        }
}
static void mirror_draw(float t)
{
    mat3 r;
    int i, map = (int)(t / (2 * BAR)) & 1 ? TX_GOLD : TX_CHROME;
    float horizon = 218, h = .42f * (1 - beat_pulse(t)), py = .95f + .35f * h, z = 6.4f - 1.2f * smooth(6 * BAR, 8 * BAR, t);
    float s = 1.0f + .07f * bar_pulse(t);
    u32 bits;
    rotation(r, t * .0031f, .1f * fsin1(t * .0023f), t * .0021f);

    bits = use(TX_CLOUD);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_BILINEAR | bits);
    flat_color(110, 90, 170, 0);
    rotozoom(t * .0004f, .1f, .6f, 0);
    clear_z();
    bits = use(map);
    mesh_transform(&knot, 0, r, 0, py, z, s, TWIN_MIRROR, -py - 2.7f);
    state(C_TEX | C_ZLESS | C_BILINEAR | bits);
    mesh_draw(&knot, mesh_twin, DRAW_Z | DRAW_FLIPPED);
    bits = use(TX_FLOOR);
    SET3D(S_FOG, 0x281848);
    TRI(T_DS, 0);
    state(C_TEX_P | C_WRAP | C_ZTEST | C_ATEX | C_FOG | C_MIP | bits);
    TRI(T_DS, 0);
    /* The floor lies over the mirror image and hides what is behind neither. */
    state(C_TEX_P | C_WRAP | C_NOZ | C_ATEX | C_FOG | C_MIP | bits);
    floor_plane(1.75f, t * .010f, t * .0009f, horizon);
    clear_z();
    bits = use(map);
    state(C_TEX | C_ZLESS | C_BILINEAR | bits);
    mesh_draw(&knot, mesh_point, DRAW_Z);

    /* A ring of lights around it */
    bits = use(TX_GLOW);
    for (i = 0; i < 48; i++) {
        float a = i / 48.0f + t * .0022f, x = 3.1f * fcos1(a), d = z + 3.1f * fsin1(a), w, y;
        int c = i % 3;
        y = py - .3f + .5f * fsin1(a * 3 + t * .004f);
        if (d < 1) continue;
        w = 1 / d;
        state(C_LIT | C_MODULATE | C_ZTEST | C_ATEX | C_BILINEAR | bits);
        flat_color(c == 0 ? 255 : 90, c == 1 ? 255 : 130, c == 2 ? 255 : 160, 0);
        TRI(T_ZX, 0); TRI(T_ZY, 0); TRI(T_ZS, ZBUF(w));
        sprite(CX + x * w * FOCAL, CY - y * w * FOCAL, (110 + 70 * beat_pulse(t)) * w);
    }
}

/* -------------------------------------------------------------- galaxy */
#define PARTICLES 4000
#define SHAPES 5
/* Places in 1/64 of a table's step; a step is 1/96 of a unit, a pixel in the middle */
#define PLACES 512
#define PLACE_UNIT (96 * 64)
static s16 (*shape[SHAPES])[3];
static u8 *particle_kind;
static void galaxy_start(void)
{
    static const int list[] = {TX_CLOUD, TX_BLUE, TX_AMBER, -1};
    load_textures(list);
}
#define SLOTS 24
#define DISTANCES 2560                  /* in 1/256 */
static void galaxy_draw(float t)
{
    static struct { s16 x, y, next, spare; } dot[PARTICLES];
    static struct { s32 xy, z; } moved[3][PLACES];
    static s16 scale[DISTANCES];
    static u8 slot_of[DISTANCES];
    static s16 head[2][SLOTS];
    float yaw = t * .0016f, tilt = .07f + .05f * fsin1(t * .0011f), cy, sy, cp, sp, step, m, distance = 5.2f, pulse = beat_pulse(t);
    int i, k, from, to, count = PARTICLES * detail >> 8;
    s16 (*a)[3], (*b)[3];
    s32 far_away = F2I(distance * 256), part;
    u32 bits;

    step = t / (1.6f * BAR);
    from = (int)step;
    m = smooth(.62f, 1, step - from);
    to = from + 1;
    if (from >= SHAPES) from = SHAPES - 1;
    if (to >= SHAPES) to = SHAPES - 1;
    if (from == 1 || to == 1 || from == 3 || to == 3) {  /* lettering faces us */
        float f = from == 1 || from == 3 ? 1 - m : m;
        yaw -= (float)floor(yaw + .5f);
        yaw = MIX(yaw, .03f * fsin1(t * .006f), f);
        tilt = MIX(tilt, 0, f);
    }
    a = shape[from]; b = shape[to];
    cy = fcos1(yaw); sy = fsin1(yaw); cp = fcos1(tilt); sp = fsin1(tilt);
    bits = use(TX_CLOUD);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_BILINEAR | bits);
    flat_color(44, 40, 90, 0);
    rotozoom(.2f + t * .0002f, .6f, .8f, t * .0001f);

    if (!scale[0])
        for (i = 0; i < DISTANCES; i++) {
            k = F2I(i * 3 / 256.0f) - 7;
            slot_of[i] = (u8)(k < 0 ? 0 : k >= SLOTS ? SLOTS - 1 : k);
            scale[i] = (s16)(500 * 8 * 256 / (i < 256 ? 256 : i));
        }
    /* What each place adds: x and y in 1/8192 packed in one number, depth */
    for (k = 0; k < 3; k++) {
        /* columns of the turn: x1 = x cy + z sy, z1 = z cy - x sy, y1 = y cp - z1 sp, z2 = y sp + z1 cp */
        float ax = k == 0 ? cy : k == 2 ? sy : 0, az = k == 0 ? -sy : k == 2 ? cy : 0, ay = k == 1 ? cp : -az * sp;
        s32 x, y, z, dx = F2I(ax * (8192 * 256 / 96.0f)), dy = F2I(ay * (8192 * 256 / 96.0f)), dz;
        az = k == 1 ? sp : az * cp;
        dz = F2I(az * (256 * 65536 / 96.0f));
        x = -PLACES / 2 * dx; y = -PLACES / 2 * dy; z = -PLACES / 2 * dz;
        for (i = 0; i < PLACES; i++) {
            moved[k][i].xy = ((x >> 8) << 16) + (y >> 8); moved[k][i].z = z;
            x += dx; y += dy; z += dz;
        }
    }
    far_away = far_away << 16;
    part = F2I(m * 256);
    if (part == 256) { a = b; part = 0; }
    for (i = 0; i < SLOTS; i++) head[0][i] = head[1][i] = -1;
    for (i = 0; i < count; i++) {
        int x = a[i][0], y = a[i][1], z = a[i][2];
        s32 xy, d, w;
        s16 *h;
        if (part) {
            x += (b[i][0] - x) * part >> 8; y += (b[i][1] - y) * part >> 8; z += (b[i][2] - z) * part >> 8;
        }
        x >>= 6; y >>= 6; z >>= 6;
        xy = moved[0][x].xy + moved[1][y].xy + moved[2][z].xy;
        d = (moved[0][x].z + moved[1][y].z + moved[2][z].z + far_away) >> 16;
        w = scale[d];
        y = (s16)xy; x = (xy - y) >> 16;
        dot[i].x = (s16)(320 + (x * w >> 16)); dot[i].y = (s16)(240 - (y * w >> 16));
        h = &head[particle_kind[i]][slot_of[d]];
        dot[i].next = *h; *h = (s16)i;
    }
    /* Far to near. Within a slot only the place changes: four registers. */
    state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | textures[TX_BLUE].bits);
    TRI(T_VX, 0); TRI(T_UY, 0); TRI(T_US, 0); TRI(T_X12, 0); TRI(T_X02, 0);
    for (k = SLOTS - 1; k >= 0; k--) {
        float d = (k + 7) / 3.0f, bright = clampf(1.5f - d * .11f, .4f, 1);
        int kind, size = F2I((52 + 20 * pulse) / d), half = size / 2;
        s32 tstep = (1 << 27) / size;
        TRI(T_UX, tstep); TRI(T_VY, -tstep); TRI(T_VS, tstep * (size - 1));
        for (kind = 0; kind < 2; kind++) {
            i = head[kind][k];
            if (i < 0) continue;
            use(kind ? TX_AMBER : TX_BLUE);
            flat_color((int)(255 * bright), (int)(255 * bright), (int)(255 * bright), 0);
            for (; i >= 0; i = dot[i].next) {
                int x = dot[i].x - half, y = dot[i].y - half;
                if (x < 0 || y < 0 || x >= SW - size || y >= SH - size) continue;
                TRI(T_XE12, (x + size) << 20); TRI(T_XS, x << 20);
                TRI(T_YS, y + size - 1); TRI(T_GO, 0x80000000 | size);
                stat_tris++;
                stat_pixels += size * size;
            }
        }
    }
    if (t < 40) cover(0, 0, 0, (int)(255 * (1 - t / 40)));
}
static int make_shapes(void)
{
    int i, s, k;
    float (*made)[3];
    static const char *const word[2] = {"FP-486", "VIRGE"};
    for (s = 0; s < SHAPES; s++)
        if (!(shape[s] = malloc(PARTICLES * sizeof **shape))) return 1;
    if (!(particle_kind = malloc(PARTICLES)) || !(made = malloc(SHAPES * PARTICLES * sizeof *made))) return 1;
#define MADE(s) (made + (s) * PARTICLES)
    for (i = 0; i < PARTICLES; i++) {
        float u = i / (float)PARTICLES, a, r, h;
        particle_kind[i] = (u8)(rnd() % 100 < 38);
        /* a spiral galaxy */
        r = (float)sqrt((rnd() & 4095) / 4096.0f) * 2.5f;
        a = (float)(rnd() & 1) * .5f + r * .32f + frnd() * frnd() * .13f;
        h = frnd() * frnd() * .5f * (float)exp(-r * 1.1f);
        MADE(0)[i][0] = r * fcos1(a); MADE(0)[i][1] = h; MADE(0)[i][2] = r * fsin1(a);
        if (r < .8f) particle_kind[i] = 1;
        /* a sphere wound from one thread */
        h = 1 - 2 * u;
        r = (float)sqrt(1 - h * h) * 2.0f;
        MADE(2)[i][0] = r * fcos1(u * 40); MADE(2)[i][1] = h * 2.0f; MADE(2)[i][2] = r * fsin1(u * 40);
        /* a torus wound with waves */
        a = u * 60;
        r = 1.55f + .62f * fcos1(a);
        MADE(4)[i][0] = r * fcos1(u); MADE(4)[i][1] = .62f * fsin1(a) + .25f * fsin1(u * 5); MADE(4)[i][2] = r * fsin1(u);
    }
    for (s = 0; s < 2; s++) word_points(word[s], MADE(1 + 2 * s), PARTICLES, 5.0f);
    for (s = 0; s < SHAPES; s++)
        for (i = 0; i < PARTICLES; i++)
            for (k = 0; k < 3; k++) shape[s][i][k] = (s16)(F2I(clampf(MADE(s)[i][k], -2.65f, 2.65f) * PLACE_UNIT) + 32 * PLACES);
    free(made);
    return 0;
}

/* ------------------------------------------------------------- terrain */
#define MAP 64
static float height[MAP][MAP];
static u32 ground[MAP][MAP];
static void terrain_start(void)
{
    static const int list[] = {TX_ROCK, TX_WATER, TX_CLOUD, TX_GLOW, -1};
    load_textures(list);
}
static float land(float x, float z)
{
    int ix = (int)floor(x), iz = (int)floor(z), x1 = (ix + 1) & (MAP - 1), z1 = (iz + 1) & (MAP - 1);
    float fx = x - ix, fz = z - iz, a, b;
    ix &= MAP - 1; iz &= MAP - 1;
    a = MIX(height[iz][ix], height[iz][x1], fx);
    b = MIX(height[z1][ix], height[z1][x1], fx);
    return MIX(a, b, fz);
}
#define T_FOCAL 430.0f
static float cam[3], cam_yaw, cam_pitch, cam_roll;
static mat3 cam_m;
static float left_ray, right_ray;       /* the view's edges: X per Z */
static float land_u, land_v;            /* where the texture starts, near the camera */

/* Colours and fog by distance, in eighths */
#define FAR_STEPS 512
static struct { s16 fog, r, g, b; } far_off[FAR_STEPS];

/* Projects one corner of the ground or the water. d is at least .3. */
static void ground_point(vtx *o, float x, float y, float z, float d, float u, float v)
{
    float w = 1 / d, wt;
    int step = F2I(d * 8);
    o->w = F2I(w * (.3f * 134217000));
    o->z = 0x7fffffff - (o->w << 4);    /* the depth follows from w */
    wt = o->w * .125f;
    o->x = 5120 + F2I((x * cam_m[0][0] + y * cam_m[0][1] + z * cam_m[0][2]) * w * (T_FOCAL * 16));
    o->y = 3848 - F2I((x * cam_m[1][0] + y * cam_m[1][1] + z * cam_m[1][2]) * w * (T_FOCAL * 16)) & ~15;
    o->u = F2I(u * wt); o->v = F2I(v * wt);
    o->a = far_off[step < FAR_STEPS ? step : FAR_STEPS - 1].fog;
}
#define DEPTH(x, y, z) ((x) * cam_m[2][0] + (y) * cam_m[2][1] + (z) * cam_m[2][2])

/* The shift that leaves 16 bits of w, u and v, for tri_world_fast */
static int short_enough(float w, float reach)
{
    float most = (10 + reach) * .375f / 8;
    int shift;
    w *= most < 1 ? 1.5f : 1.5f * most;
    for (shift = 0; w > 32000; shift++) w *= .5f;
    return shift;
}
#define ROW_MAX 40
typedef struct {
    int first, count, shift;
    vtx v[ROW_MAX];
    u8 state[ROW_MAX];                  /* 1 above the water, 2 too close to draw */
} land_row;
static u32 half_way(u32 a, u32 b) { return (a & b) + ((a ^ b) >> 1 & 0x7f7f7f); }
/* One row of corners. Those the next, coarser grid leaves out glide onto its
 * edges (melt goes to 256) before it takes over, so nothing jumps. */
static void land_corners(land_row *q, int gz, int cell, int melt, float rise)
{
    float z = gz - cam[2], reach = z < 3 ? 3 : z, v = (gz - land_v) * .375f, near_z = z < .4f ? .4f : z;
    int x0 = (int)floor((cam[0] + reach * left_ray) / cell - .5f) & ~1, x1 = (int)floor((cam[0] + reach * right_ray) / cell + 1.5f) + 1 | 1;
    int j, zi = gz / cell;
    const float *row = height[gz & (MAP - 1)], *up = height[(gz + cell) & (MAP - 1)], *down = height[(gz - cell) & (MAP - 1)];
    const u32 *color = ground[gz & (MAP - 1)], *cup = ground[(gz + cell) & (MAP - 1)], *cdown = ground[(gz - cell) & (MAP - 1)];
    if (x1 - x0 > ROW_MAX) x1 = x0 + ROW_MAX;
    q->first = x0; q->count = x1 - x0;
    q->shift = short_enough(.3f * 134217728 / near_z, reach);
    for (j = 0; j < q->count; j++) {
        int xi = x0 + j, gx = xi * cell, mx = gx & (MAP - 1);
        float x = gx - cam[0], h = row[mx], d;
        u32 c = color[mx];
        vtx *o = &q->v[j];
        if (near_z != z) h = land((float)gx, cam[2] + near_z);
        else if (melt && ((xi | zi) & 1)) {
            int l = (gx - cell) & (MAP - 1), r = (gx + cell) & (MAP - 1);
            float h2;
            u32 c2;
            if (!(zi & 1)) { h2 = row[l] + row[r]; c2 = half_way(color[l], color[r]); }
            else if (!(xi & 1)) { h2 = up[mx] + down[mx]; c2 = half_way(cup[mx], cdown[mx]); }
            else if (((xi >> 1) ^ (zi >> 1)) & 1) { h2 = down[l] + up[r]; c2 = half_way(cdown[l], cup[r]); }
            else { h2 = up[l] + down[r]; c2 = half_way(cup[l], cdown[r]); }
            h += (h2 * .5f - h) * melt * (1 / 256.0f);
            c = melt > 250 ? c2 : melt < 8 ? c : (((c >> 16) * (256 - melt) + (c2 >> 16) * melt) >> 8 << 16)
                | (((c >> 8 & 255) * (256 - melt) + (c2 >> 8 & 255) * melt) >> 8 << 8) | ((c & 255) * (256 - melt) + (c2 & 255) * melt) >> 8;
        }
        q->state[j] = h > 0;
        h = h * rise - cam[1];
        d = DEPTH(x, h, near_z);
        if (d < .3f) { q->state[j] = 2; continue; }
        ground_point(o, x, h, near_z, d, (gx - land_u) * .375f, v);
        if (o->x > 30000 || o->x < -30000 || o->y > 30000 || o->y < -30000) q->state[j] = 2;
        o->r = c >> 9 & 0x7f80; o->g = c >> 1 & 0x7f80; o->b = (c & 255) << 7;
    }
}
static void land_triangle(const land_row *a, int i, const land_row *b, int j, const land_row *c, int k, int shift)
{
    int s;
    i -= a->first; j -= b->first; k -= c->first;
    if ((u32)i >= a->count || (u32)j >= b->count || (u32)k >= c->count) return;
    s = a->state[i] | b->state[j] | c->state[k];
    if (s != 1) return;                 /* all under water, or too close */
    tri_world_fast(&a->v[i], &b->v[j], &c->v[k], shift, 1);
}
/* The land between two rows of one grid, or, with a coarser far row, the seam */
static void land_strip(const land_row *n, const land_row *f, int zi, int seam)
{
    int x, end = n->first + n->count - 1, shift = n->shift;
    if (!seam)
        for (x = n->first; x < end; x++)
            if ((x ^ zi) & 1) {
                land_triangle(f, x, f, x + 1, n, x, shift);
                land_triangle(n, x, f, x + 1, n, x + 1, shift);
            } else {
                land_triangle(f, x, f, x + 1, n, x + 1, shift);
                land_triangle(f, x, n, x + 1, n, x, shift);
            }
    else
        for (x = n->first; x < end; x += 2) {
            land_triangle(f, x >> 1, n, x + 1, n, x, shift);
            land_triangle(f, x >> 1, f, (x >> 1) + 1, n, x + 1, shift);
            land_triangle(f, (x >> 1) + 1, n, x + 2, n, x + 1, shift);
        }
}

/* The water: a plane to the horizon. The Z buffer finds the shore. */
#define WATER_ROWS 9
#define WATER_COLUMNS 7
static vtx water[WATER_ROWS][WATER_COLUMNS];
/* A second, thinner surface goes over the first one and a little way up the
 * shore. Other ripples move the other way there. */
#define SHALLOWS 5
static vtx shallows[SHALLOWS][WATER_COLUMNS];
static void water_corners(float sun)
{
    static const float at[WATER_ROWS] = {.7f, 1.6f, 2.6f, 4, 6.2f, 10, 17, 32, 63};
    int i, j;
    for (i = 0; i < WATER_ROWS; i++) {
        float z = at[i], reach = z < 2 ? 2 : z, l = reach * left_ray - .3f, r = reach * right_ray + .3f, y = -cam[1];
        for (j = 0; j < WATER_COLUMNS; j++) {
            float x = l + (r - l) * j / (WATER_COLUMNS - 1), d = DEPTH(x, y, z);
            vtx *o = &water[i][j];
            int step, path;
            if (d < .3f) d = .3f;
            ground_point(o, x, y, z, d, (x + cam[0] - land_u) * .375f, (z + cam[2] - land_v) * .375f);
            step = F2I(d * 8);
            if (step >= FAR_STEPS) step = FAR_STEPS - 1;
            /* The sun lays a path on it. */
            path = 256 - abs(o->x - (int)(sun * 16)) / 12;
            path = path < 0 ? 0 : path * (90 + (step > 160 ? 160 : step)) >> 8;
            o->r = far_off[step].r + path * 100; o->g = far_off[step].g + path * 66; o->b = far_off[step].b + path * 20;
            if (o->r > 32640) o->r = 32640;
            if (o->g > 32640) o->g = 32640;
            if (i < SHALLOWS) {
                vtx *q = &shallows[i][j];
                d = DEPTH(x, y + .07f, z);
                if (d < .3f) d = .3f;
                ground_point(q, x, y + .07f, z, d, (z + cam[2] - land_v) * .25f, (x + cam[0] - land_u) * .25f);
                q->r = o->r; q->g = o->g + 1500; q->b = o->b;
                q->a = F2I(clampf(.62f - z * .1f, 0, .5f) * 32640);
            }
        }
    }
}
static void water_strip(const vtx (*rows)[WATER_COLUMNS], int i)
{
    int j, shift;
    const vtx *n = rows[i], *f = rows[i + 1];
    float w = 0;
    for (j = 0; j < WATER_COLUMNS; j++) if (n[j].w > w) w = (float)n[j].w;
    shift = short_enough(w, i < 4 ? 5 : 63);
    TRI(T_DS, F2I(clampf((float)log(clampf(n->z ? (float)(.3f * 134217000) / n->w : 1, 1, 64) * .42f) * 1.4427f, 0, 5) * 134217728));
    for (j = 0; j < WATER_COLUMNS - 1; j++, n++, f++) {
        tri_world_fast(f, f + 1, n, shift, 1);
        tri_world_fast(n, f + 1, n + 1, shift, 1);
    }
}
static void strip(float y0, float y1, u32 c0, u32 c1, float roll_x, float roll_y)
{
    vtx p[4];
    int i;
    for (i = 0; i < 4; i++) {
        float x = i & 1 ? 420.0f : -420.0f, y = i & 2 ? y1 : y0;
        u32 c = i & 2 ? c1 : c0;
        p[i].x = 5120 + F2I((x * roll_x - y * roll_y) * 16);
        p[i].y = 3840 + F2I((x * roll_y + y * roll_x) * 16);
        p[i].r = (c >> 16 & 255) << 7; p[i].g = (c >> 8 & 255) << 7; p[i].b = (c & 255) << 7; p[i].a = 32640;
    }
    tri_rgba(&p[0], &p[1], &p[2]);
    tri_rgba(&p[1], &p[2], &p[3]);
}
static land_row land_rows[32];
static int row_z[32], row_cell[32], land_count, land_done;
/* Some rows of corners, to be called while the card is busy */
static void land_work(int rows)
{
    for (; rows > 0 && land_done < land_count; rows--, land_done++) {
        float d = row_z[land_done] - cam[2];
        int cell = row_cell[land_done];
        float melt = cell == 1 ? (d - 5) / 3 : cell == 2 ? (d - 11) / 5 : 0;
        land_corners(&land_rows[land_done], row_z[land_done], cell, F2I(clampf(melt, 0, 1) * 256), clampf((31 - d) / 9, 0, 1));
    }
}
static void terrain_draw(float t)
{
    float z = t * .085f, look = 3.5f, h, hz, cr, sr, sun_x, sun_y, horizon;
    int near_z, band1, band2, i, rows;
    u32 bits;
    clear_z();
    cam[2] = z;
    cam[0] = 32 + 5 * fsin1(z * .0125f) + 1.2f * fsin1(z * .031f);
    h = land(cam[0], z + 1); hz = land(cam[0], z + look);
    if (hz > h) h = hz;
    hz = land(cam[0], z + look * 2);
    if (hz > h) h = hz;
    if (h < 0) h = 0;
    /* smoothed over a stretch of the way */
    {
        float s = 0;
        int i;
        for (i = -3; i <= 6; i++) { hz = land(cam[0], z + i * 1.2f); s += hz > 0 ? hz : 0; }
        cam[1] = s * .1f + 1.55f + .35f * fsin1(t * .003f);
        if (cam[1] < h + .55f) cam[1] = h + .55f;
    }
    cam_yaw = .038f * fcos1(z * .0125f) + .022f * fcos1(z * .031f);
    cam_roll = -.022f * fsin1(z * .012f) - .024f * fsin1(z * .031f);
    cam_pitch = -.032f;
    left_ray = fsin1(cam_yaw - .121f) / fcos1(cam_yaw - .121f);
    right_ray = fsin1(cam_yaw + .121f) / fcos1(cam_yaw + .121f);
    {
        /* Rows: right, up, forward */
        float cy = fcos1(cam_yaw), sy = fsin1(cam_yaw), cp = fcos1(cam_pitch), sp = fsin1(cam_pitch);
        float r0[3], u0[3];
        int i;
        r0[0] = cy; r0[1] = 0; r0[2] = -sy;
        u0[0] = -sp * sy; u0[1] = cp; u0[2] = -sp * cy;
        cr = fcos1(cam_roll); sr = fsin1(cam_roll);
        for (i = 0; i < 3; i++) {
            cam_m[0][i] = cr * r0[i] + sr * u0[i];
            cam_m[1][i] = -sr * r0[i] + cr * u0[i];
        }
        cam_m[2][0] = cp * sy; cam_m[2][1] = sp; cam_m[2][2] = cp * cy;
        horizon = T_FOCAL * sp / cp;            /* below the centre when looking up */
    }
    land_u = (float)(((int)cam[0] >> 3) << 3); land_v = (float)(((int)z >> 3) << 3);
    /* Three grids, each twice as coarse as the one before */
    near_z = (int)floor(z);
    band1 = (near_z + 10) & ~1;
    band2 = (band1 + 8 + 3) & ~3;
    for (rows = 0, i = near_z; i <= near_z + 35 && rows < 32; rows++) {
        row_z[rows] = i;
        row_cell[rows] = i < band1 ? 1 : i < band2 ? 2 : 4;
        i += row_cell[rows];
    }
    land_count = rows; land_done = 0;
    /* The sky, in the camera's roll. While the card fills it, the CPU works on the ground. */
    state(C_GOURAUD | C_NOZ);
    strip(-420, horizon - 190, 0x060a30, 0x241a60, cr, sr);
    land_work(3);
    strip(horizon - 190, horizon - 70, 0x241a60, 0x90305c, cr, sr);
    land_work(3);
    strip(horizon - 70, horizon - 12, 0x90305c, 0xff8c3c, cr, sr);
    strip(horizon - 12, horizon + 10, 0xff8c3c, 0xffb060, cr, sr);
    strip(horizon + 10, horizon + 60, 0xffb060, 0xd06848, cr, sr);
    water_corners(CX - cam_yaw * 6.2832f * T_FOCAL);
    /* Clouds on a ceiling: strips of the plane above */
    bits = use(TX_CLOUD);
    SET3D(S_FOG, 0xe07850);
    state(C_TEX_P | C_WRAP | C_NOZ | C_ATEX | C_FOG | C_BILINEAR | bits);
    {
        static const float up[] = {9, 30, 90, 400};
        vtx p[4][2];
        int i, j;
        for (i = 0; i < 4; i++)
            for (j = 0; j < 2; j++) {
                float d = 1200 / up[i], x = (j ? 1 : -1) * 430.0f, wx = x * d / T_FOCAL, tu, tv, sy = horizon - up[i];
                s32 ww = F2I(up[i] / 400 * 100000000);
                tu = wx * fcos1(cam_yaw) + d * fsin1(cam_yaw) + cam[0];
                tv = d * fcos1(cam_yaw) - wx * fsin1(cam_yaw) + z * 1.0f;
                p[i][j].x = 5120 + F2I((x * cr - sy * sr) * 16);
                p[i][j].y = 3840 + F2I((x * sr + sy * cr) * 16);
                p[i][j].w = ww;
                p[i][j].u = F2I(tu * .021f * ww * .125f);
                p[i][j].v = F2I((tv * .021f - (float)floor(z * .021f)) * ww * .125f);
                p[i][j].r = p[i][j].g = p[i][j].b = 32640;
                p[i][j].a = F2I(clampf(up[i] / 75, 0, 1) * 32640);
            }
        for (i = 0; i < 3; i++) {
            tri_world(&p[i][0], &p[i][1], &p[i + 1][0]);
            tri_world(&p[i][1], &p[i + 1][0], &p[i + 1][1]);
            land_work(1 + i);
        }
    }
    /* The sun */
    sun_x = -cam_yaw * 6.2832f * T_FOCAL; sun_y = horizon - 22;
    h = CX + sun_x * cr - sun_y * sr; hz = CY + sun_x * sr + sun_y * cr;
    bits = use(TX_GLOW);
    state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits);
    flat_color(255, 130, 60, 0); sprite(h, hz, 360);
    land_work(5);
    flat_color(255, 200, 110, 0); sprite(h, hz, 190);
    flat_color(255, 250, 220, 0); sprite(h, hz, 90 + 12 * beat_pulse(t));
    land_work(40);

    SET3D(S_FOG, 0xf08c50);
    bits = use(TX_WATER);
    state(C_LIT_P | C_MODULATE | C_WRAP | C_ZLESS | C_FOG | C_TRILINEAR | bits);
    TRI(T_BU, (int)(t * 320) & 0xffff); TRI(T_BV, (int)(t * 130) & 0xffff);
    for (i = 0; i < WATER_ROWS - 1; i++) water_strip(water, i);
    TRI(T_BU, 0); TRI(T_BV, 0);
    bits = use(TX_ROCK);
    state(C_LIT_P | C_MODULATE | C_WRAP | C_ZLESS | C_FOG | C_TRILINEAR | bits);
    for (i = 0; i < rows - 1; i++) {
        float d = row_z[i] - cam[2];
        TRI(T_DS, F2I(clampf((float)log((d < 1 ? 1 : d) * .22f) * 1.4427f, 0, 5) * 134217728));
        land_strip(&land_rows[i], &land_rows[i + 1], row_z[i] / row_cell[i], row_cell[i] != row_cell[i + 1]);
    }
    bits = use(TX_WATER);
    state(C_LIT_P | C_MODULATE | C_WRAP | C_ZTEST | C_ASRC | C_TRILINEAR | bits);
    TRI(T_BU, -(int)(t * 260) & 0xffff); TRI(T_BV, (int)(t * 90) & 0xffff);
    for (i = 0; i < SHALLOWS - 1; i++) water_strip(shallows, i);
    TRI(T_BU, 0); TRI(T_BV, 0); TRI(T_DS, 0);
    /* The lens */
    bits = use(TX_GLOW);
    if (h > -50 && h < SW + 50) {
        static const float at[] = {.35f, .62f, 1.25f, 1.6f}, size[] = {60, 26, 90, 40};
        int i;
        state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits);
        for (i = 0; i < 4; i++) {
            flat_color(255, 200 - i * 12, 120, 0);
            sprite(MIX(h, CX, at[i]), MIX(hz, CY, at[i]), size[i] * .8f);
        }
    }
    if (t < 24) cover(255, 255, 255, (int)(255 * (1 - t / 24)));
}
static void make_land(void)
{
    static float rough[MAP][MAP];
    int x, z, i;
    for (i = 0; i < FAR_STEPS; i++) {
        /* Steeply seen the water is deep blue, far off it takes the sky's colour. */
        float d = i / 8.0f, k = clampf(d * .055f - .10f, 0, 1);
        far_off[i].fog = (s16)F2I(clampf(1.12f - d * d * .00125f, 0, 1) * 32640);
        far_off[i].r = (s16)F2I((38 + 190 * k) * 128); far_off[i].g = (s16)F2I((62 + 62 * k) * 128); far_off[i].b = (s16)F2I((128 + 10 * k) * 128);
    }
    for (z = 0; z < MAP; z++)
        for (x = 0; x < MAP; x++) {
            float u = x / 64.0f, v = z / 64.0f, h, ridge;
            h = fbm(u, v, 4, 4);
            ridge = 1 - (float)fabs(fbm(v + .37f, u + .11f, 8, 3) * 2 - 1);
            h = (h - .43f) * 9 + (ridge - .6f) * 3.2f * smooth(.42f, .62f, h);
            /* a fjord down the middle, where the camera flies */
            {
                float d = (float)fabs(x - 32 - 5 * fsin1(v)) / 32;
                h += 5.2f * smooth(.10f, .55f, d) - 1.5f;
            }
            height[z][x] = h;
        }
    /* A gentle blur takes away spits and pools of a single cell. */
    for (z = 0; z < MAP; z++)
        for (x = 0; x < MAP; x++) {
            int l = (x - 1) & 63, r = (x + 1) & 63, u = (z - 1) & 63, d = (z + 1) & 63;
            rough[z][x] = height[z][x] * .4f + (height[z][l] + height[z][r] + height[u][x] + height[d][x]) * .15f;
        }
    memcpy(height, rough, sizeof height);
    for (z = 0; z < MAP; z++)
        for (x = 0; x < MAP; x++) {
            float h = height[z][x], dx = height[z][(x + 1) & 63] - height[z][(x + 63) & 63];
            float dz = height[(z + 1) & 63][x] - height[(z + 63) & 63][x], l = 1 / (float)sqrt(dx * dx + dz * dz + 4), light;
            u32 made = 0;
            u32 low = mix_rgb(0x6a5a50, h < .35f ? 0xc89c74 : 0x60804c, smooth(-.15f, .3f, h)), top = 0x8a6a58;
            /* the low sun ahead lights slopes that face it, the sky the rest */
            light = clampf((-dz * .85f + -dx * .1f + 1.1f) * l, 0, 1);
            low = mix_rgb(low, top, smooth(1.2f, 3.0f, h + (float)fabs(dx) * .3f));
            low = mix_rgb(low, 0xffffff, smooth(4.2f, 5.4f, h));
            for (i = 0; i < 3; i++) {
                static const float sun[3] = {1.55f, 1.05f, .72f}, sky[3] = {.30f, .30f, .52f};
                made = made << 8 | (u32)clampf((low >> (16 - 8 * i) & 255) * (sky[i] + sun[i] * light), 0, 255);
            }
            ground[z][x] = made;
        }
}

/* --------------------------------------------------------------- storm */
#define PACKETS 420
#define COPIES 160
static packet packets[2][PACKETS];
/* How much of a square around a copy is on the screen */
static float on_screen(float x, float y, float r)
{
    return clampf((SW / 2 + r - (float)fabs(x)) / (2 * r), 0, 1) * clampf((SH / 2 + r - (float)fabs(y)) / (2 * r), 0, 1);
}
/* The end of the scene: knots rain in four layers, then they wind
 * themselves into two ropes that go round each other. The card reads each
 * layer's knot from memory as often as it is seen (ring.c). While it draws,
 * the CPU turns the knots for the next frame. */
#define RAIN (4 * BAR)                  /* with the cymbal */
#define EVEN .25f                       /* the knots' size in the braid */
#define DROPS 32                        /* two in each of 16 columns, 48 pixels wide */
static packet poses[RING_OBJECTS][RING_TRIANGLES];
static int pose_count[RING_OBJECTS], pose_shift[RING_OBJECTS];
static u32 pose_area[RING_OBJECTS];
static struct { s16 x, y; } drop[RING_OBJECTS * DROPS];
static int drops, dropped;
static const struct { float zoom; int speed, depth, map; } layer[RING_OBJECTS] = {     /* speed: pixels in 256 frames */
    {.16f, 380, 2600, TX_NEON}, {.21f, 610, 600, TX_GOLD}, {.28f, 950, -1800, TX_CHROME}, {.40f, 1430, -4600, TX_GOLD},
};
static float wound(float t) { return smooth(RAIN + 1.2f * BAR, RAIN + 1.95f * BAR, t); }
static void let_fall(void)
{
    while (dropped < drops && ring_room()) {
        ring_draw(dropped & RING_OBJECTS - 1, drop[dropped].x, drop[dropped].y);
        dropped++;
    }
}
static void turn_knots(float t)
{
    int k, i;
    float even = wound(t), swell = 1.12f * (1 + .12f * beat_pulse(t));
    for (k = 0; k < RING_OBJECTS; k++) {
        /* Whole steps of 8 pixels go to the copies, the rest into the knot. */
        float wind = t * .8f, rest;
        s32 depth;
        mat3 r;
        pose_shift[k] = (int)floor(wind * .125f);
        rest = wind - pose_shift[k] * 8;
        let_fall();
        rotation(r, (k & 1 ? -1 : 1) * t * .0062f, t * .0039f + k * .3f, t * .0021f);
        mesh_transform(&small_knot, 0, r, rest * (9 / FOCAL), 0, 9.0f, swell * MIX(layer[k].zoom, EVEN, even), TWIN_NONE, 0);
        let_fall();
        pose_count[k] = mesh_pack(&small_knot, mesh_point, poses[k], RING_TRIANGLES, &pose_area[k]);
        depth = F2I(layer[k].depth * (1 - even)) << 15;
        for (i = 0; i < pose_count[k]; i++) poses[k][i].r[9] += depth;
    }
}
static void rain(float t)
{
    static const int each[3] = {16, 24, DROPS};
    int tube = F2I(256 * wound(t)), swing = F2I(140 + 14 * beat_pulse(t)), turn = F2I(t * 5), fallen = F2I(t * 16);
    int k, i, n = each[t < RAIN + BAR ? 0 : t < RAIN + 2 * BAR ? 1 : 2] * detail / 256 * RING_OBJECTS, size[RING_OBJECTS];
    float half_wide[RING_OBJECTS];
    for (k = 0; k < RING_OBJECTS; k++) {
        float zoom = MIX(layer[k].zoom, EVEN, tube * (1 / 256.0f));
        const tex *m = &textures[layer[k].map];
        ring_object(k, poses[k], pose_count[k], C_TEX | C_ZLESS | C_BILINEAR | m->bits, m->base, m->row);
        size[k] = (int)(200 * zoom) + 8; half_wide[k] = 95 * zoom;
    }
    for (i = 0; i < n; i++) {
        /* the columns in leaps, so that they fill evenly */
        int column = i / RING_OBJECTS * 5 & 15, strand = i / RING_OBJECTS >> 4, high, y;
        k = i & RING_OBJECTS - 1;
        /* Rain: each column at its own pace, its two knots half the way apart */
        high = SH + size[k];
        y = (fallen * (layer[k].speed + (column * 7 & 15) * 24) >> 12) + ((column * 158 + strand * 128 + k * 77 & 255) * high >> 8);
        y = y % high - (size[k] + SH) / 2;
        y += (F2I(swing * SIN(column * 64 + (k & 1) * 32 + strand * 512 + k * 38 + turn)) - 46 - y) * tube >> 8;
        drop[i].y = (s16)y;
        drop[i].x = (s16)((column * 6 + (k & 1) * 3 + pose_shift[k]) % 96 - 48);
        stat_tris += pose_count[k];
        stat_pixels += F2I(pose_area[k] * on_screen((float)(drop[i].x * 8), (float)drop[i].y, half_wide[k]));
    }
    drops = n; dropped = 0;
    mesh_meanwhile = let_fall;
    turn_knots(t + 1);
    mesh_meanwhile = 0;
    while (dropped < drops) let_fall();
    ring_end();
    target_screen();
}
static void storm_start(void)
{
    static const int list[] = {TX_CLOUD, TX_CHROME, TX_GOLD, TX_NEON, TX_GLOW, -1};
    load_textures(list);
    drops = dropped = milestone = 0;
    if (ring_ready) turn_knots(RAIN);
}
static void storm_draw(float t)
{
    /* The CPU sets up two small knots. The card gets every triangle once and
     * then draws it for all the copies, each moved by five additions. They
     * start as one cloud, then part into three rings, one of each metal. */
    static const int maps[3] = {TX_CHROME, TX_GOLD, TX_NEON};
    static const u8 steps[9] = {1, 7, 24, 72, 72, 72, 72, 72, 72};
    static const float zooms[9] = {1.25f, 1.1f, .55f, .40f, .37f, .37f, .37f, .37f, .37f};
    u32 area[2];
    static copy place[2][COPIES];
    int count[2], i, k, n, bar = (int)(t / BAR), left;
    static float root[COPIES];
    float rings = smooth(1.9f * BAR, 2.5f * BAR, t), swell = 1 + .05f * beat_pulse(t);
    mat3 ring;
    float in = (float)fmod(t, BAR), zoom, burst = 112 * (float)(1 - smooth(0, 20, in));
    u32 bits;
    clear_z();
    bits = use(TX_CLOUD);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_BILINEAR | bits);
    flat_color(50 + (int)(60 * beat_pulse(t)), 60, 130, 0);
    rotozoom(t * .001f, t * .0007f, .7f, t * .0006f);
    if (ring_ready && t >= RAIN) {
        rain(t);
        now_detail = "THE CARD READS EACH KNOT FROM RAM";
        if (t < RAIN + 12) cover(255, 255, 255, (int)(20 * (RAIN + 12 - t)));
        return;
    }
    /* While the card fills the screen, the knots */
    if (bar > 8) bar = 8;
    if (!root[0]) for (i = 0; i < COPIES; i++) root[i] = (float)sqrt(i + .3f);
    zoom = bar ? MIX(zooms[bar - 1], zooms[bar], smooth(0, 30, in)) : zooms[0];
    for (k = 0; k < 2; k++) {
        mat3 r;
        rotation(r, (k ? -1 : 1) * t * .0062f, t * .0039f + k * .3f, t * .0021f);
        mesh_transform(&small_knot, 0, r, 0, 0, 9.0f, 1.12f * zoom, TWIN_NONE, 0);
        count[k] = mesh_pack(&small_knot, mesh_point, packets[k], PACKETS, &area[k]);
    }
    n = steps[bar] * detail >> 8;
    if (n < 1) n = 1;
    left = bar ? steps[bar - 1] : 0;
    for (k = 0; k < 3; k++) {
        int side, copies[2];
        copies[0] = copies[1] = 0;
        if (rings > 0) rotation(ring, .15f * fsin1(t * .0032f + k * .33f), .14f * fsin1(t * .0025f + k * .37f + .2f), 0);
        bits = use(maps[k]);
        state(C_TEX | C_ZLESS | C_BILINEAR | bits);
        for (i = k; i < n; i += 3) {
            /* seeds on a sunflower's spiral, breathing and turning */
            float a = i * .381966f + t * .0011f, q = root[i], spread = 40 + 6 * fsin1(t * .0104f + i * .02f), x, y, depth, part;
            copy *c;
            side = i & 1;
            if (i >= left) spread += burst;
            spread *= zoom;
            x = q * spread * fcos1(a) * 1.18f; y = q * spread * fsin1(a) * .84f;
            if (n == 1) x = y = 0;
            depth = q * .7f - 3.5f + fsin1(a * 2 + t * .005f);
            if (rings > 0) {
                /* 24 places on each ring, taken in leaps so that they fill evenly */
                float at = (i / 3 * 11 % 24) * (1 / 24.0f) + t * (k & 1 ? -.0014f : .0012f), u = fcos1(at), v = fsin1(at);
                float size = (186 - 56 * k) * swell + (i >= left ? burst * 2 : 0);
                x += ((ring[0][0] * u + ring[0][1] * v) * size * 1.36f - x) * rings;
                y += ((ring[1][0] * u + ring[1][1] * v) * size - y) * rings;
                depth += ((ring[2][0] * u + ring[2][1] * v) * (4.5f - 1.2f * k) - depth) * rings;
            }
            part = on_screen(x, y, 95 * zoom);
            if (part <= 0) continue;
            c = &place[side][copies[side]++];
            c->x = F2I(x * 1048576);
            c->z = -(F2I(depth * 700) << 15);
            c->y = F2I(y);
            stat_pixels += F2I(area[side] * part);
        }
        for (side = 0; side < 2; side++) draw_copies(packets[side], count[side], place[side], copies[side], 0);
    }
    if (t < 16) cover(255, 255, 255, (int)(255 * (1 - t / 16)));
}

/* ---------------------------------------------------------------- city */
static void city_scene(float t)
{
    /* From the street to the skyline */
    float far_off = smooth(1.5f * BAR, 9.5f * BAR, t), unit = 5.0f * (float)exp(-1.375f * far_off);
    float turn = .095f + t * .00020f + .16f * far_off, tilt = .100f + .012f * far_off - .012f * fsin1(t * .0011f);
    float x = MIX(890 + t * .16f, 1050, far_off), z = MIX(900 + t * .20f, 1030, far_off);
    city_draw(x, z, unit, turn, tilt, t, (int)(255 * beat_pulse(t)));
    if (t < 24) cover(255, 255, 255, (int)(255 * (1 - t / 24)));
}

/* ------------------------------------------------------------ feedback */
static void echo_start(void)
{
    static const int list[] = {TX_GLOW, TX_NEON, -1};
    load_textures(list);
    feedback[0] = tex_alloc(FEED * FEED * 2);
    feedback[1] = tex_alloc(FEED * FEED * 2);
    feedback_clear = 1; feed_wrap = C_WRAP;
}
#define SATELLITES 12                   /* in two orbits */
static void echo_cube(mat3 r, float at_x, float at_y, float at_z, float big, float kick)
{
    static const u8 face[6][4] = {{0, 1, 3, 2}, {5, 4, 6, 7}, {4, 0, 2, 6}, {1, 5, 7, 3}, {4, 5, 1, 0}, {2, 3, 7, 6}};
    int i, j;
    vtx c[8];
    float depth[8], edge = big > .6f ? 20.0f : 10.0f, glow = (120 + 160 * kick) * (big > .6f ? 1 : big);
    u8 seen[8] = {0, 0, 0, 0, 0, 0, 0, 0};     /* corners of the faces in front */
    u32 bits;
    for (i = 0; i < 8; i++) {
        float x = i & 1 ? big : -big, y = i & 2 ? -big : big, q = i & 4 ? big : -big, w;
        depth[i] = r[2][0] * x + r[2][1] * y + r[2][2] * q + at_z;
        w = 1 / depth[i];
        c[i].x = 5120 + F2I((r[0][0] * x + r[0][1] * y + r[0][2] * q + at_x) * w * 460 * 16);
        c[i].y = 3840 - F2I((r[1][0] * x + r[1][1] * y + r[1][2] * q + at_y) * w * 460 * 16);
        c[i].w = F2I(w * 134217728);
    }
    texture(feedback[feedback_side], FEED * 2);
    state(C_LIT_P | C_MODULATE | C_NOZ | C_BILINEAR | F_1555 | C_SIZE(8));
    for (i = 0; i < 6; i++) {
        vtx p[4];
        static const u8 axis[6] = {2, 2, 0, 0, 1, 1};
        int light, n = axis[i];
        float facing = -.30f * r[0][n] + .62f * r[1][n] - .72f * r[2][n];
        for (j = 0; j < 4; j++) p[j] = c[face[i][j]];
        if ((p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[2].x - p[0].x) * (p[1].y - p[0].y) <= 0) continue;
        if (i == 0 || i == 2 || i == 5) facing = -facing;
        light = (int)clampf(95 + 185 * facing, 95, 255) * 128;
        for (j = 0; j < 4; j++) seen[face[i][j]] = 1;
        for (j = 0; j < 4; j++) {
            float wt = p[j].w * .125f;
            p[j].u = F2I((j == 1 || j == 2 ? .97f : .03f) * wt);
            p[j].v = F2I((j >= 2 ? .97f : .03f) * wt);
            p[j].r = p[j].g = p[j].b = light; p[j].a = 32640;
        }
        tri_world(&p[0], &p[1], &p[2]);
        tri_world(&p[0], &p[2], &p[3]);
    }
    /* Its edges, as thin rectangles */
    state(C_GOURAUD | C_NOZ);
    for (i = 0; i < 6; i++) {
        const u8 *f = face[i];
        if ((c[f[1]].x - c[f[0]].x) * (c[f[2]].y - c[f[0]].y) - (c[f[2]].x - c[f[0]].x) * (c[f[1]].y - c[f[0]].y) <= 0) continue;
        for (j = 0; j < 4; j++) {
            const vtx *a0 = &c[f[j]], *a1 = &c[f[(j + 1) & 3]];
            float dx = (float)(a1->x - a0->x), dy = (float)(a1->y - a0->y), q = edge / (float)sqrt(dx * dx + dy * dy + 1);
            int ox = F2I(-dy * q), oy = F2I(dx * q), k;
            vtx p[4];
            for (k = 0; k < 4; k++) {
                const vtx *e = k & 2 ? a1 : a0;
                p[k].x = e->x + (k & 1 ? ox : -ox); p[k].y = e->y + (k & 1 ? oy : -oy);
                p[k].r = F2I((110 + 145 * kick) * 128); p[k].g = F2I((145 + 110 * kick) * 128); p[k].b = F2I((200 + 55 * kick) * 128); p[k].a = 32640;
            }
            tri_rgba(&p[0], &p[1], &p[2]);
            tri_rgba(&p[1], &p[2], &p[3]);
        }
    }
    bits = use(TX_GLOW);
    state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits);
    for (i = 0; i < 8; i++) {
        if (!seen[i]) continue;
        flat_color(255, 255, 255, 0);
        sprite(c[i].x * .0625f, c[i].y * .0625f, glow / depth[i]);
    }
}
static void echo_draw(float t)
{
    float kick = beat_pulse(t), a = t * .004f;
    int i, j;
    mat3 r;
    u32 bits;
    if (feed_now) {
        feed(.957f - .018f * kick, .010f * fsin1(t * .0026f), .5f + .06f * fsin1(t * .0031f), .5f + .06f * fcos1(t * .0023f), 250, 249, 252);
        /* Sparks in sixfold symmetry, thrown into the loop, and thin blades */
        state(C_GOURAUD | C_NOZ | C_ASRC | C_DEST16);
        for (i = 0; i < 6; i++) {
            float q = i / 6.0f - a * 1.5f, h = t * .0031f + i * .1667f;
            vtx p[3];
            for (j = 0; j < 3; j++) {
                float ang = q + (j == 2 ? .022f : j == 0 ? .1f : 0), rad = j == 0 ? 16 : 118;
                p[j].x = F2I((128 + rad * fcos1(ang)) * 16); p[j].y = F2I((128 + rad * fsin1(ang)) * 16);
                p[j].r = F2I((140 + 115 * fsin1(h)) * 128);
                p[j].g = F2I((85 + 50 * fsin1(h + .333f)) * 128);
                p[j].b = F2I((140 + 115 * fsin1(h + .667f)) * 128);
                p[j].a = F2I((j == 0 ? 0 : 20 + 190 * kick) * 128);
            }
            tri_rgba(&p[0], &p[1], &p[2]);
        }
        bits = use(TX_GLOW);
        state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits | C_DEST16);
        for (j = 0; j < 4; j++) {
            float h = t * .0024f + j * .23f, rad = 62 + 44 * fsin1(t * (.0051f + j * .0013f) + j * .3f), ang = a * (j & 1 ? -2 : 2) + j * .1f;
            flat_color((int)(150 + 105 * fsin1(h)), (int)(105 + 55 * fsin1(h + .4f)), (int)(165 + 90 * fsin1(h + .7f)), 0);
            for (i = 0; i < 6; i++) {
                sprite(128 + rad * fcos1(ang + i / 6.0f), 128 + rad * fsin1(ang + i / 6.0f), 15 + 14 * kick + 3 * j);
                sprite(128 + rad * fcos1(-ang + i / 6.0f), 128 + rad * fsin1(-ang + i / 6.0f), 15 + 14 * kick + 3 * j);
            }
        }
    }
    show_feed(255, 72, 64, 112);

    /* Cubes that wear the same picture: small ones come into orbit
     * one by one. The far ones are drawn first. */
    {
        struct { float x, y, z, big; } at[SATELLITES + 1];
        int sorted[SATELLITES + 1], n = 1;
        rotation(r, .07f + t * .0043f, -.065f - .025f * fsin1(t * .0021f), .03f * fsin1(t * .0017f));     /* always seen from a corner */
        at[0].x = at[0].y = 0; at[0].z = 4.3f; at[0].big = 1 + .07f * kick;
        for (i = 0; i < SATELLITES; i++) {
            /* One comes in on every second beat. */
            float in = smooth(0, 20, t - (i + 2) * 2 * BEAT), a = (i < 6 ? t * .0036f : -t * .0031f) + i * (1 / 6.0f), u = fcos1(a), v = fsin1(a);
            float lean = .11f * fsin1(t * .0013f);
            if (in <= .02f) continue;
            if (i < 6) { at[n].x = 2.4f * u; at[n].y = 2.15f * v * fsin1(.06f + lean) + .47f * u; at[n].z = 4.3f + 2.05f * v; }
            else { at[n].x = .75f * u - .5f * v; at[n].y = 1.72f * u; at[n].z = 4.3f + 1.9f * v; }
            at[n].big = (.24f + .05f * kick) * in;
            n++;
        }
        for (i = 0; i < n; i++) {
            for (j = i; j && at[sorted[j - 1]].z < at[i].z; j--) sorted[j] = sorted[j - 1];
            sorted[j] = i;
        }
        for (i = 0; i < n; i++) {
            mat3 q;
            j = sorted[i];
            if (j) rotation(q, -t * .0071f + j * .17f, t * .0053f + j * .11f, 0);
            echo_cube(j ? q : r, at[j].x, at[j].y, at[j].z, at[j].big, kick);
        }
    }
    if (t < 16) cover(255, 255, 255, (int)(255 * (1 - t / 16)));
}

/* -------------------------------------------------------------- finale */
static void finale_start(void)
{
    static const int list[] = {TX_CLOUD, TX_GLOW, TX_GOLD, -1};
    load_textures(list);
    feedback[0] = tex_alloc(FEED * FEED * 2);
    feedback[1] = tex_alloc(FEED * FEED * 2);
    feedback_clear = 1; feed_wrap = 0;
}
static const char *const credits[] = {
    "THE CPU", "A REAL 486DX4 AT 100 MHZ", "",
    "THE CARD", "A FAST VIRGE/DX IN AN FPGA", "",
    "THE BAND", "ROLAND MT-32, SAME FPGA", "",
    "GREETINGS", "TO EVERYONE WHO KEPT THEIR VIRGE", 0
};
static void finale_draw(float t)
{
    mat3 r;
    int i, burst;
    float beat = beat_pulse(t), fade = smooth(14.6f * BAR, 16 * BAR, t);
    u32 bits;
    rotation(r, .05f * fsin1(t * .0031f), .035f * fsin1(t * .0027f + .2f), 0);
    /* The last chord blows the logo up into one more firework. */
    apart = clampf((t - 14 * BAR) / (1.7f * BAR), 0, 1);
    apart = apart * (2 - apart);
    logo_letters_at(t + 100, 8.6f - beat * .1f, r, 1.45f);
    if (feed_now) {
        feed(.968f, -.0015f * fsin1(t * .004f), .5f, .30f, 247, 241, 236);
        bits = use(TX_GOLD);
        state(C_LIT | C_MODULATE | C_NOZ | C_BILINEAR | bits | C_DEST16);
        flat_color((int)(110 + 145 * beat), (int)(70 + 100 * beat), (int)(60 + 60 * beat), 255);
        draw_half();
        /* Fireworks into the loop: sparks leave trails there. */
        bits = use(TX_GLOW);
        state(C_LIT | C_MODULATE | C_NOZ | C_ATEX | C_BILINEAR | bits | C_DEST16);
        for (burst = 0; burst < 3; burst++) {
            float period = 2 * BEAT * 3, s = t + burst * 2 * BEAT, age = (float)fmod(s, period);
            int id = (int)(s / period) * 3 + burst;
            float ox = 40 + (id * 73 % 176), oy = 70 + (id * 41 % 110);
            flat_color(id % 3 == 0 ? 255 : 110, id % 3 == 1 ? 255 : 130, id % 3 == 2 ? 255 : 120, 0);
            for (i = 0; i < 90; i++) {
                float k = 1 - (float)exp(-age * .05f), x = star[i].x, y = star[i].y;
                if (age > 70) break;
                sprite(ox + x * k * 62, oy + y * k * 74 + age * age * .008f, 5 - age * .05f);
            }
        }
        if (apart > 0) {
            float age = t - 14 * BAR, k = 1 - (float)exp(-age * .045f);
            for (i = 0; i < 150; i++) {
                if (age > 80) break;
                flat_color(255, 150 + i % 3 * 40, i % 3 * 90, 0);
                sprite(128 + star[i].x * k * 120, 77 + star[i].y * k * 95 + age * age * .008f, 7 - age * .06f);
            }
        }
    }
    show_feed(255, 255, 255, 255);
    bits = use(TX_CLOUD);
    state(C_LIT | C_MODULATE | C_WRAP | C_NOZ | C_ATEX | C_BILINEAR | bits);
    flat_color(60, 44, 110, 0);
    rotozoom(t * .0005f, .4f, .6f, -t * .0002f);
    stars(t, .003f, 250, 255);
    clear_z();
    bits = use(TX_GOLD);
    state(C_TEX | C_ZLESS | C_BILINEAR | bits);
    mesh_draw(&logo, mesh_point, DRAW_Z);
    text_begin();
    set_clip(0, 215, SW - 1, 438);
    for (i = 0; credits[i]; i++) {
        float y = 440 + i * 34 - t * .52f;
        float a = smooth(212, 262, y) * (1 - smooth(395, 435, y));
        if (y < 190 || y > SH || !*credits[i] || a < .05f) continue;
        text_colors(mix_rgb(0x140c28, i % 3 == 0 ? 0xffb050 : 0xffffff, a), 0x100820);
        text_centered(i % 3 == 0 ? 1 : 0, CX, y, credits[i], i % 3 == 0 ? 1.0f : .72f, 2.5f);
    }
    set_clip(0, 0, SW - 1, SH - 1);
    if (t > 11.6f * BAR) {
        float a = smooth(11.6f * BAR, 12.2f * BAR, t);
        text_colors(mix_rgb(0x140c28, 0xffffff, a), 0x100820);
        text_centered(0, CX, 292, "KEEP THE", 1.2f, 4 + 30 * (1 - a));
        text_centered(0, CX, 340, "FIFO FULL", 1.8f, 6 + 40 * (1 - a));
    }
    if (t < 16) cover(255, 255, 255, (int)(255 * (1 - t / 16)));
    if (fade > 0) cover(0, 0, 0, (int)(255 * fade));
}

/* ------------------------------------------------------------ the show */
const scene scenes[] = {
    {0, intro_start, intro_draw, 0, 0, 1},
    {8, title_start, title_draw, 0, 0, 1},
    {16, tunnel_start, tunnel_draw, "TRILINEAR FILTERING", "UP TO EIGHT TEXELS PER PIXEL", 1},
    {24, mirror_start, mirror_draw, "THE KNOT IS DRAWN TWICE", "THE FLOOR BLENDS OVER THE REFLECTION", 1},
    {32, galaxy_start, galaxy_draw, "BLENDED, FILTERED PARTICLES", "FOUR REGISTER WRITES EACH", 1},
    {40, terrain_start, terrain_draw, "A 64 X 64 HEIGHT MAP", "THE GRID GETS COARSER WITH DISTANCE", 1},
    {52, storm_start, storm_draw, "TRIANGLE STORM", "FIVE ADDITIONS PER COPIED TRIANGLE", 1},
    {60, city_start, city_scene, "EIGHT BLOCK DESIGNS", "SET UP EACH ONCE, DRAW IT MANY TIMES", 2},
    {72, echo_start, echo_draw, "TEXTURE FEEDBACK", "TWO 256 X 256 BUFFERS TAKE TURNS", 1},
    {80, finale_start, finale_draw, 0, 0, 1},
};
const int scene_count = sizeof scenes / sizeof *scenes, demo_bars = 97;      /* the last one is black, for the echo */

int build_scenes(void)
{
    int i, range[LOGO_LETTERS][2];
    mesh_tables();
    make_stars();
    if (make_knot(&knot, 2, 3, 72, 7, 1.25f, .5f, .30f)) return 1;
    if (make_knot(&small_knot, 2, 3, 32, 5, 1.15f, .48f, .30f)) return 1;
    logo.t = (u16 (*)[3])logo_triangles;
    for (i = 0; i < LOGO_LETTERS; i++) { range[i][0] = logo_letters[i].vertex; range[i][1] = logo_letters[i].vertices; }
    if (mesh_make(&logo, (const vert *)logo_vertices, LOGO_VERTICES, LOGO_TRIANGLES, LOGO_LETTERS, range, 0)) return 1;
    if (make_shapes()) return 1;
    make_land();
    return make_city();
}

static void caption(const scene *s, float t)
{
    /* Steadied, so that the digits can be read */
    static float tris, pixels;
    static const scene *of;
    char line[40];
    float a = smooth(4, 24, t), k = .06f;
    int i, large = s->draw == storm_draw && milestone && t >= milestone - 1, shade = large ? 385 : 415;
    vtx p[4];
    if (of != s) { of = s; k = 1; stat_fps = 60.0f / s->step; }     /* not the last scene's rate */
    tris += (stat_tris * stat_fps - tris) * k;
    pixels += ((stat_pixels + stat_clipped) * stat_fps / 1000000 - pixels) * k;
    /* Shade under the lettering */
    for (i = 0; i < 4; i++) {
        p[i].x = i & 1 ? SW * 16 : 0; p[i].y = (i & 2 ? SH : shade) * 16;
        p[i].r = p[i].b = 6 << 7; p[i].g = 0; p[i].a = i & 2 ? 215 << 7 : 0;
    }
    state(C_GOURAUD | C_NOZ | C_ASRC);
    tri_rgba(&p[0], &p[1], &p[2]);
    tri_rgba(&p[1], &p[2], &p[3]);
    text_begin();
    i = (int)tris;
    if (i >= 1000000) sprintf(line, "%d,%03d,%03d", i / 1000000, i / 1000 % 1000, i % 1000);
    else sprintf(line, "%d,%03d", i / 1000, i % 1000);
    if (large) {
        /* It changes five times a second. Every digit is as wide as a 0, so that nothing moves. */
        static char held[40];
        static int tick;
        float x = CX - text_width(0, "0,000,000 TRIANGLES/S", .92f, 2) * .5f;
        char one[2] = {0, 0};
        i = (int)(t / 12);
        if (i != tick || !*held) { tick = i; strcpy(held, line); }
        text_colors(0xffffff, 0x080410);
        for (i = 0; held[i]; i++) {
            float wide = text_width(0, held[i] == ',' ? "," : "0", .92f, 2);
            *one = held[i];
            text(0, x + (wide - text_width(0, one, .92f, 2)) * .5f, 425, one, .92f, 2);
            x += wide + 4 * .92f + 2;
        }
        text(0, x, 425, " TRIANGLES/S", .92f, 2);
        return;
    }
    text_colors(mix_rgb(0x302040, 0xffffff, a), 0x080410);
    text(1, 18 - 30 * (1 - a), 438, s->title, 1, 1);
    text_colors(mix_rgb(0x302040, 0x80d8ff, a), 0x080410);
    text(1, 18 - 60 * (1 - a), 455, now_detail ? now_detail : s->detail, 1, 1);
    if (!show_stats) return;
    strcat(line, " TRIANGLES/S");
    text_colors(0xffffff, 0x080410);
    text(1, SW - 18 - text_width(1, line, 1, 1), 438, line, 1, 1);
    sprintf(line, "%d.%d MPIXELS/S   %d FPS", (int)pixels, (int)(pixels * 10) % 10, (int)(stat_fps + .5f));
    text_colors(0x80d8ff, 0x080410);
    text(1, SW - 18 - text_width(1, line, 1, 1), 455, line, 1, 1);
    /* From the next beat on, the braid stands over its own number. */
    if (s->draw == storm_draw && !milestone && t > RAIN + 1.9f * BAR && tris >= 1000000)
        milestone = 1 + ((int)(t / BEAT) + 1) * BEAT;
}

static int current = -1;
void demo_frame_prepare(float frame)
{
    int i = scene_count - 1;
    while (i > 0 && frame < scenes[i].bar * BAR) i--;
    if (i != current) {
        current = i;
        scenes[i].start();
    }
}

void demo_frame(float frame)
{
    int i;
    float t;
    demo_frame_prepare(frame);
    feed_clock(frame);
    i = current;
    scene_start = (float)(scenes[i].bar * BAR);
    t = frame - scene_start;
    now_detail = 0;
    scenes[i].draw(t);
    if (scenes[i].title) caption(&scenes[i], t);
}
