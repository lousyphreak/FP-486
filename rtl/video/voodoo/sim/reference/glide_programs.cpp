// Small drawing programs on 3dfx' own Glide 2.x, each recorded as a trace from
// the detection of the card to its shutdown.
//   glide-programs directory [name...]
#include "glide_card.h"
#undef GLIDE_LIB                                                        // this is a program, not Glide
extern "C" {
#include <3dfx.h>
#include <glide.h>
#include <glideutl.h>
}
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

static const float PI = 3.14159265f;
static int width, height;

// Starts Glide the way games do: detection first, then the window
static void start(GrScreenResolution_t size, int buffers = 2, int depth = 1, GrOriginLocation_t origin = GR_ORIGIN_UPPER_LEFT) {
    grGlideInit();
    GrHwConfiguration found;
    if (!grSstQueryHardware(&found)) { printf("Glide finds no card\n"); exit(1); }
    const GrVoodooConfig_t &card = found.SSTs[0].sstBoard.VoodooConfig;
    printf("Glide finds %d card: frame buffer %d MB, revision %d, %d texture unit(s) of %d MB, revision %d%s\n", found.num_sst, card.fbRam, card.fbiRev,
           card.nTexelfx, card.tmuConfig[0].tmuRam, card.tmuConfig[0].tmuRev, card.sliDetect ? ", two cards" : "");
    grSstSelect(0);
    if (!grSstWinOpen(0, size, GR_REFRESH_60Hz, GR_COLORFORMAT_ARGB, origin, buffers, depth)) { printf("grSstWinOpen fails\n"); exit(1); }
    width = grSstScreenWidth();
    height = grSstScreenHeight();
}
static void check(bool depth = true) {
    grSstIdle();
    card_check(1);
    if (depth) card_check(2);
}
static void end() {
    grSstIdle();
    grGlideShutdown();
}

// A texture with its smaller pictures behind it
struct Texture { std::vector<uint8_t> data; GrTexInfo info; FxU32 address; };
static FxU32 free_memory;
using Paint = uint32_t (*)(float s, float t, int level);                // argb
static uint32_t argb(float a, float r, float g, float b) {
    auto byte = [](float v) { return uint32_t(v <= 0 ? 0 : v >= 1 ? 255 : v * 255 + .5f); };
    return byte(a) << 24 | byte(r) << 16 | byte(g) << 8 | byte(b);
}
static uint32_t convert(uint32_t c, int format) {
    uint32_t a = c >> 24, r = c >> 16 & 255, g = c >> 8 & 255, b = c & 255, i = (r + 2 * g + b) / 4;
    switch (format) {
        case GR_TEXFMT_RGB_332: return (r >> 5) << 5 | (g >> 5) << 2 | b >> 6;
        case GR_TEXFMT_ALPHA_8: return a;
        case GR_TEXFMT_INTENSITY_8: case GR_TEXFMT_P_8: return i;
        case GR_TEXFMT_ALPHA_INTENSITY_44: return (a >> 4) << 4 | i >> 4;
        case GR_TEXFMT_ARGB_8332: return a << 8 | (r >> 5) << 5 | (g >> 5) << 2 | b >> 6;
        case GR_TEXFMT_RGB_565: return (r >> 3) << 11 | (g >> 2) << 5 | b >> 3;
        case GR_TEXFMT_ARGB_1555: return (a >> 7) << 15 | (r >> 3) << 10 | (g >> 3) << 5 | b >> 3;
        case GR_TEXFMT_ARGB_4444: return (a >> 4) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | b >> 4;
        default: return a << 8 | i;                                     // AI88, AP88
    }
}
static std::vector<uint8_t> pictures(GrLOD_t large, GrLOD_t small, GrAspectRatio_t aspect, int format, Paint paint) {
    std::vector<uint8_t> data;
    for (int lod = large; lod <= small; lod++) {
        int w = 256 >> lod, h = w;
        if (aspect < GR_ASPECT_1x1) h = std::max(1, h >> (GR_ASPECT_1x1 - aspect));
        if (aspect > GR_ASPECT_1x1) w = std::max(1, w >> (aspect - GR_ASPECT_1x1));
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                uint32_t v = convert(paint((x + .5f) / w, (y + .5f) / h, lod), format);
                data.push_back(v);
                if (format >= GR_TEXFMT_16BIT) data.push_back(v >> 8);
            }
    }
    return data;
}
static Texture texture(GrLOD_t large, GrLOD_t small, GrAspectRatio_t aspect, int format, Paint paint) {
    Texture t;
    t.data = pictures(large, small, aspect, format, paint);
    t.info = {small, large, aspect, format, nullptr};
    FxU32 size = grTexTextureMemRequired(GR_MIPMAPLEVELMASK_BOTH, &t.info);
    if (!free_memory) free_memory = grTexMinAddress(GR_TMU0);
    if (free_memory >> 21 != (free_memory + size - 1) >> 21) free_memory = ((free_memory >> 21) + 1) << 21;   // not across 2 MB
    t.address = free_memory;
    free_memory += size;
    t.info.data = t.data.data();
    grTexDownloadMipMap(GR_TMU0, t.address, GR_MIPMAPLEVELMASK_BOTH, &t.info);
    return t;
}
static void use(Texture &t) { grTexSource(GR_TMU0, t.address, GR_MIPMAPLEVELMASK_BOTH, &t.info); }
static uint32_t bricks(float s, float t, int) {
    float row = floorf(t * 8), x = s * 4 + (int(row) & 1) * .5f, y = t * 8 - row;
    x -= floorf(x);
    if (x < .06f || y < .12f) return argb(1, .55f, .55f, .5f);
    float shade = .75f + .25f * sinf(row * 5 + floorf(s * 4 + (int(row) & 1) * .5f) * 3);
    return argb(1, .75f * shade, .28f * shade, .18f * shade);
}
static uint32_t marble(float s, float t, int) {
    float v = .5f + .5f * sinf(2 * PI * (s + 2 * t) + 2 * sinf(2 * PI * t) + sinf(4 * PI * s));
    return argb(1, v, v, v);
}
static uint32_t grating(float s, float t, int) {
    float x = s * 4 - floorf(s * 4) - .5f, y = t * 4 - floorf(t * 4) - .5f, d = sqrtf(x * x + y * y);
    return argb(d < .32f ? 0 : 1, .9f, .75f - .5f * d, .2f);
}
static uint32_t spot(float s, float t, int) {
    float v = 1 - 2 * sqrtf((s - .5f) * (s - .5f) + (t - .5f) * (t - .5f));
    return argb(v, v * 1.2f, v, v * .7f);
}
static uint32_t levels(float s, float t, int level) {                   // a colour for each size
    static const uint32_t colors[] = {0xffe04040, 0xff40d040, 0xff4060f0, 0xffe0d040, 0xffd040d0, 0xff40d0d0, 0xffffffff, 0xff808080, 0xff202020};
    return (int(s * 8) ^ int(t * 8)) & 1 ? colors[level] : 0xff000000 | (colors[level] & 0xfefefe) >> 1;
}
static uint32_t sprite(float s, float t, int) {                         // on blue, which is the colour key
    float x = 2 * s - 1, y = 2 * t - 1, d = x * x + y * y;
    return d > .8f || (fabsf(x) < .15f && fabsf(y) < .5f) ? 0xff0000ff : argb(1, 1 - d, .9f, .3f + d / 2);
}

// Points in space and what the lens makes of them
struct Point { float x, y, z, s, t, r, g, b, a; };
struct Camera { float turn, tilt, distance; };
static GrVertex see(const Point &p, const Camera &c) {
    float x = p.x * cosf(c.turn) + p.z * sinf(c.turn), z = p.z * cosf(c.turn) - p.x * sinf(c.turn);
    float y = p.y * cosf(c.tilt) - z * sinf(c.tilt);
    z = z * cosf(c.tilt) + p.y * sinf(c.tilt) + c.distance;
    GrVertex v = {};
    v.oow = 1 / z;
    v.x = width / 2 + x * v.oow * width * .8f;
    v.y = height / 2 - y * v.oow * width * .8f;
    v.ooz = 65535 * v.oow;                                              // the nearest plane is at 1
    v.r = p.r; v.g = p.g; v.b = p.b; v.a = p.a;
    v.tmuvtx[0].sow = p.s * 256 * v.oow;
    v.tmuvtx[0].tow = p.t * 256 * v.oow;
    return v;
}
static void quad(const Point p[4], const Camera &c) {
    GrVertex v[4];
    for (int i = 0; i < 4; i++) v[i] = see(p[i], c);
    grDrawTriangle(&v[0], &v[1], &v[2]);
    grDrawTriangle(&v[0], &v[2], &v[3]);
}
// A surface over a grid, lit from one side; `where` gives the place for 0..1, 0..1
template <class Where> static void surface(int n, int m, float s, float t, const Camera &c, Where where, float alpha = 255) {
    std::vector<GrVertex> v;
    for (int i = 0; i <= n; i++)
        for (int j = 0; j <= m; j++) {
            float p[3], q[3], r[3];
            where(float(i) / n, float(j) / m, p);
            where((i + .1f) / n, float(j) / m, q);
            where(float(i) / n, (j + .1f) / m, r);
            for (int k = 0; k < 3; k++) q[k] -= p[k], r[k] -= p[k];
            float a[3] = {q[1] * r[2] - q[2] * r[1], q[2] * r[0] - q[0] * r[2], q[0] * r[1] - q[1] * r[0]};
            float light = (a[0] * .5f + a[1] * .7f - a[2] * .5f) / (sqrtf(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]) + 1e-9f);
            light = 60 + 190 * std::max(0.f, light);
            v.push_back(see({p[0], p[1], p[2], s * i / n, t * j / m, light, light, light * .9f, alpha}, c));
        }
    for (int i = 0; i < n; i++)
        for (int j = 0; j < m; j++) {
            GrVertex *a = &v[i * (m + 1) + j], *b = a + m + 1;
            grDrawTriangle(a, b, b + 1);
            grDrawTriangle(a, b + 1, a + 1);
        }
}
static auto torus(float x, float y, float z, float big, float small) {
    return [=](float i, float j, float *p) {
        float a = 2 * PI * i, b = 2 * PI * j, d = big + small * cosf(b);
        p[0] = x + d * cosf(a), p[1] = y + d * sinf(a), p[2] = z + small * sinf(b);
    };
}
static auto ball(float x, float y, float z, float radius) {
    return [=](float i, float j, float *p) {
        float a = 2 * PI * i, b = PI * (j * .98f + .01f);
        p[0] = x + radius * sinf(b) * cosf(a), p[1] = y - radius * cosf(b), p[2] = z + radius * sinf(b) * sinf(a);
    };
}
static void box(float x, float y, float z, float size, const Camera &c) {
    for (int face = 0; face < 6; face++) {
        Point p[4];
        for (int i = 0; i < 4; i++) {
            float u = i == 1 || i == 2 ? 1 : -1, v = i >= 2 ? 1 : -1, w = face & 1 ? 1 : -1, l = 110 + 25 * face;
            float at[3] = {face < 2 ? w : u, face / 2 == 1 ? w : v, face >= 4 ? w : face < 2 ? u : v};
            p[i] = {x + at[0] * size, y + at[1] * size, z + at[2] * size, (u + 1) / 2, (v + 1) / 2, l, l, l, 255};
        }
        quad(p, c);
    }
}
static GrVertex flat(float x, float y, float s = 0, float t = 0, uint32_t color = 0xffffffff, float depth = 2) {
    GrVertex v = {};
    v.x = x; v.y = y; v.oow = 1 / depth; v.ooz = 65535 / depth;
    v.a = color >> 24; v.r = color >> 16 & 255; v.g = color >> 8 & 255; v.b = color & 255;
    v.tmuvtx[0].sow = s / depth; v.tmuvtx[0].tow = t / depth;
    return v;
}
static void rectangle(float x, float y, float w, float h, float s, float t, uint32_t color = 0xffffffff, float depth = 2) {
    GrVertex a = flat(x, y, 0, 0, color, depth), b = flat(x + w, y, s, 0, color, depth), c = flat(x + w, y + h, s, t, color, depth), d = flat(x, y + h, 0, t, color, depth);
    grDrawTriangle(&a, &b, &c);
    grDrawTriangle(&a, &c, &d);
}

static void modulate() {
    grColorCombine(GR_COMBINE_FUNCTION_SCALE_OTHER, GR_COMBINE_FACTOR_LOCAL, GR_COMBINE_LOCAL_ITERATED, GR_COMBINE_OTHER_TEXTURE, FXFALSE);
    grAlphaCombine(GR_COMBINE_FUNCTION_SCALE_OTHER, GR_COMBINE_FACTOR_LOCAL, GR_COMBINE_LOCAL_ITERATED, GR_COMBINE_OTHER_TEXTURE, FXFALSE);
    grTexCombine(GR_TMU0, GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, FXFALSE, FXFALSE);
}
static void decal() {
    modulate();
    grColorCombine(GR_COMBINE_FUNCTION_SCALE_OTHER, GR_COMBINE_FACTOR_ONE, GR_COMBINE_LOCAL_NONE, GR_COMBINE_OTHER_TEXTURE, FXFALSE);
}
static void untextured() {
    grColorCombine(GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, GR_COMBINE_LOCAL_ITERATED, GR_COMBINE_OTHER_NONE, FXFALSE);
    grAlphaCombine(GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, GR_COMBINE_LOCAL_ITERATED, GR_COMBINE_OTHER_NONE, FXFALSE);
}
static void smooth(GrMipMapMode_t mode = GR_MIPMAP_NEAREST) {
    grTexFilterMode(GR_TMU0, GR_TEXTUREFILTER_BILINEAR, GR_TEXTUREFILTER_BILINEAR);
    grTexMipMapMode(GR_TMU0, mode, FXFALSE);
    grTexClampMode(GR_TMU0, GR_TEXTURECLAMP_WRAP, GR_TEXTURECLAMP_WRAP);
}
static void blending(bool on, bool add = false) {
    if (on) grAlphaBlendFunction(GR_BLEND_SRC_ALPHA, add ? GR_BLEND_ONE : GR_BLEND_ONE_MINUS_SRC_ALPHA, GR_BLEND_ZERO, GR_BLEND_ZERO);
    else grAlphaBlendFunction(GR_BLEND_ONE, GR_BLEND_ZERO, GR_BLEND_ONE, GR_BLEND_ZERO);
}
static void depth(GrDepthBufferMode_t mode, bool write = true) {
    grDepthBufferMode(mode);
    grDepthBufferFunction(mode == GR_DEPTHBUFFER_WBUFFER ? GR_CMP_LEQUAL : GR_CMP_GEQUAL);
    grDepthMask(write);
}

static void detect() {
    start(GR_RESOLUTION_640x480);
    char version[80];
    grGlideGetVersion(version);
    printf("%s, %d x %d\n", version, width, height);
    grBufferClear(0x00804020, 0, GR_ZDEPTHVALUE_FARTHEST);
    untextured();
    GrVertex a = flat(320, 40, 0, 0, 0xffff0000), b = flat(600, 440, 0, 0, 0xff00ff00), c = flat(40, 440, 0, 0, 0xff0000ff);
    grDrawTriangle(&a, &b, &c);
    check();
    grBufferSwap(1);
    grSstIdle();
    card_check(0);
    end();
}
static void splash() {                                                  // 3dfx' turning logo
    start(GR_RESOLUTION_640x480);
    for (int frame : {4, 24, 40, 58}) {
        grBufferClear(0x00203040, 0, GR_WDEPTHVALUE_FARTHEST);
        grSplash(0, 0, 640, 480, frame);
        check();
        grBufferSwap(1);
    }
    end();
}
static void objects() {
    start(GR_RESOLUTION_640x480);
    Texture brick = texture(GR_LOD_128, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_RGB_565, bricks);
    Texture stone = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_P_8, marble);
    Texture grate = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_ARGB_1555, grating);
    Texture wall = texture(GR_LOD_256, GR_LOD_1, GR_ASPECT_2x1, GR_TEXFMT_RGB_332, bricks);
    GuTexPalette palette;
    for (int i = 0; i < 256; i++) palette.data[i] = argb(0, i / 400.f, i / 255.f, .4f + i / 500.f);
    grTexDownloadTable(GR_TMU0, GR_TEXTABLE_PALETTE, &palette);
    smooth();
    modulate();
    depth(GR_DEPTHBUFFER_ZBUFFER);
    for (int frame = 0; frame < 3; frame++) {
        Camera c = {.5f + frame * .4f, -.45f, 9};
        grBufferClear(0x00302818, 0, GR_ZDEPTHVALUE_FARTHEST);
        use(wall);
        Point floor[4] = {{-5, -2, -5, 0, 0, 255, 255, 255, 255}, {5, -2, -5, 4, 0, 200, 200, 255, 255}, {5, -2, 5, 4, 4, 90, 90, 90, 255}, {-5, -2, 5, 0, 4, 255, 200, 200, 255}};
        quad(floor, c);
        use(brick);
        box(-2, -.8f, 1, 1.1f, c);
        use(stone);
        surface(24, 12, 4, 1, c, torus(1.5f, .4f, 0, 1.4f, .5f));
        surface(16, 10, 2, 1, c, ball(-1.8f, 1.3f, 1, .9f));
        use(grate);
        grAlphaTestFunction(GR_CMP_GREATER);
        grAlphaTestReferenceValue(128);
        surface(12, 8, 2, 1, c, ball(1, -1.1f, -2.5f, .9f));
        grAlphaTestFunction(GR_CMP_ALWAYS);
        check();
        grBufferSwap(1);
    }
    end();
}
static void fog() {
    start(GR_RESOLUTION_512x384);
    Texture tiles = texture(GR_LOD_256, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_RGB_565, levels);
    Texture brick = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_ARGB_4444, bricks);
    depth(GR_DEPTHBUFFER_WBUFFER);
    GrFog_t table[GR_FOG_TABLE_SIZE];
    grFogColorValue(0x00a0b0c0);
    for (int frame = 0; frame < 5; frame++) {
        grBufferClear(0x00a0b0c0, 0, GR_WDEPTHVALUE_FARTHEST);
        smooth(frame == 4 ? GR_MIPMAP_NEAREST_DITHER : frame == 3 ? GR_MIPMAP_DISABLE : GR_MIPMAP_NEAREST);
        grTexLodBiasValue(GR_TMU0, frame == 2 ? .75f : 0);
        if (frame == 0) guFogGenerateExp(table, .02f);
        if (frame == 1) guFogGenerateExp2(table, .03f);
        if (frame == 2) guFogGenerateLinear(table, 5, 80);
        grFogTable(table);
        grFogMode(frame < 3 ? GR_FOG_WITH_TABLE : frame == 3 ? GR_FOG_WITH_ITERATED_ALPHA : GR_FOG_DISABLE);
        modulate();
        use(tiles);
        for (int i = 0; i < 20; i++)
            for (int j = -4; j < 4; j++) {
                float x = j * 8, z = 1.5f + i * i * .25f, next = 1.5f + (i + 1) * (i + 1) * .25f;
                Point p[4] = {{x, -1.5f, z, j / 1.f, z / 8, 255, 255, 255, z * 2.5f}, {x + 8, -1.5f, z, j + 1.f, z / 8, 255, 255, 255, z * 2.5f},
                              {x + 8, -1.5f, next, j + 1.f, next / 8, 255, 255, 255, next * 2.5f}, {x, -1.5f, next, j / 1.f, next / 8, 255, 255, 255, next * 2.5f}};
                if (x * .8f / z < 4 && (x + 8) * .8f / z > -4) quad(p, {0, 0, 0});
            }
        use(brick);
        for (int i = 0; i < 6; i++) box((i & 1 ? 3 : -3), 0, 6 + i * 7, 1.4f, {0, 0, 0});
        check();
        grBufferSwap(0);
    }
    end();
}
static void blend() {
    start(GR_RESOLUTION_640x480);
    Texture brick = texture(GR_LOD_128, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_RGB_565, bricks);
    Texture light = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_ALPHA_INTENSITY_44, spot);
    Texture glow = texture(GR_LOD_32, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_ALPHA_8, spot);
    Texture face = texture(GR_LOD_64, GR_LOD_64, GR_ASPECT_1x1, GR_TEXFMT_RGB_565, sprite);
    smooth();
    for (int frame = 0; frame < 2; frame++) {
        grDitherMode(frame ? GR_DITHER_2x2 : GR_DITHER_4x4);
        grBufferClear(0, 0, GR_ZDEPTHVALUE_FARTHEST);
        modulate();
        use(brick);
        depth(GR_DEPTHBUFFER_ZBUFFER);
        rectangle(0, 0, 640, 480, 1024, 768, 0xffb0b0c0, 8);
        Camera c = {.4f, -.3f, 6};
        depth(GR_DEPTHBUFFER_ZBUFFER, false);
        blending(true);
        use(light);
        srand(frame);
        for (int i = 0; i < 60; i++) {
            float size = 30 + rand() % 100;
            rectangle(rand() % 600, rand() % 440, size, size, 256, 256, 0x80000000 | (rand() & 0xffff) << 8 | (rand() & 255), 3 + (i & 3));
        }
        blending(true, true);
        use(glow);
        for (int i = 0; i < 40; i++) rectangle(rand() % 600, rand() % 440, 64, 64, 256, 256, 0xc0404040 | (rand() & 0x7f7f7f), 2);
        // glass in front, its back first
        blending(true);
        untextured();
        for (GrCullMode_t side : {GR_CULL_POSITIVE, GR_CULL_NEGATIVE}) {
            grCullMode(side);
            surface(20, 12, 1, 1, c, torus(0, 0, 0, 1.5f, .5f), 110);
        }
        grCullMode(GR_CULL_DISABLE);
        // sprites with a colour key, and a shadow by multiplying
        blending(false);
        decal();
        use(face);
        grTexFilterMode(GR_TMU0, GR_TEXTUREFILTER_POINT_SAMPLED, GR_TEXTUREFILTER_POINT_SAMPLED);
        grChromakeyValue(0x000000ff);
        grChromakeyMode(GR_CHROMAKEY_ENABLE);
        for (int i = 0; i < 6; i++) rectangle(20 + i * 104, 360, 80, 80, 256, 256);
        grChromakeyMode(GR_CHROMAKEY_DISABLE);
        smooth();
        untextured();
        grAlphaBlendFunction(GR_BLEND_DST_COLOR, GR_BLEND_ZERO, GR_BLEND_ZERO, GR_BLEND_ZERO);
        rectangle(400, 20, 200, 120, 0, 0, 0xff8080ff);
        grAlphaBlendFunction(GR_BLEND_ONE_MINUS_DST_COLOR, GR_BLEND_ONE_MINUS_SRC_COLOR, GR_BLEND_ZERO, GR_BLEND_ZERO);
        rectangle(40, 20, 200, 120, 0, 0, 0xff804020);
        blending(false);
        check();
        grBufferSwap(1);
    }
    end();
}
static void lfb() {
    start(GR_RESOLUTION_640x480);
    const int w = 157, h = 100;
    static const struct { GrLfbSrcFmt_t format; int bytes; } formats[] = {
        {GR_LFB_SRC_FMT_565, 2}, {GR_LFB_SRC_FMT_555, 2}, {GR_LFB_SRC_FMT_1555, 2}, {GR_LFB_SRC_FMT_888, 4},
        {GR_LFB_SRC_FMT_8888, 4}, {GR_LFB_SRC_FMT_565_DEPTH, 4}, {GR_LFB_SRC_FMT_555_DEPTH, 4}, {GR_LFB_SRC_FMT_1555_DEPTH, 4}};
    auto pixel = [](int format, int x, int y) -> uint32_t {
        uint32_t c = argb(1, x / 156.f, y / 99.f, (x ^ y) / 128.f), depth = (x * 400) << 16;
        switch (format) {
            case GR_LFB_SRC_FMT_565: return convert(c, GR_TEXFMT_RGB_565);
            case GR_LFB_SRC_FMT_555: case GR_LFB_SRC_FMT_1555: return convert(c, GR_TEXFMT_ARGB_1555);
            case GR_LFB_SRC_FMT_565_DEPTH: return depth | convert(c, GR_TEXFMT_RGB_565);
            case GR_LFB_SRC_FMT_555_DEPTH: case GR_LFB_SRC_FMT_1555_DEPTH: return depth | convert(c, GR_TEXFMT_ARGB_1555);
            default: return c;
        }
    };
    grBufferClear(0x00203040, 0, 0x1234);
    // the copies that Glide does itself
    for (int i = 0; i < 8; i++) {
        std::vector<uint8_t> data(w * h * formats[i].bytes);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                uint32_t v = pixel(formats[i].format, x, y);
                memcpy(&data[(y * w + x) * formats[i].bytes], &v, formats[i].bytes);
            }
        grLfbWriteRegion(GR_BUFFER_BACKBUFFER, 1 + (i & 3) * 159, 5 + (i >> 2) * 110, formats[i].format, w, h, w * formats[i].bytes, data.data());
    }
    check();
    // reading back, and putting it elsewhere
    std::vector<uint16_t> area(200 * 120);
    grLfbReadRegion(GR_BUFFER_BACKBUFFER, 101, 60, 200, 120, 400, area.data());
    grLfbWriteRegion(GR_BUFFER_BACKBUFFER, 20, 240, GR_LFB_SRC_FMT_565, 200, 120, 400, area.data());
    // a program's own writes through the pointer, with and without the pixel pipeline
    GrLfbInfo_t info;
    info.size = sizeof info;
    depth(GR_DEPTHBUFFER_ZBUFFER);
    grLfbConstantAlpha(0x90);
    grLfbConstantDepth(0x4000);
    int at = 0;
    for (GrLfbWriteMode_t mode : {GR_LFBWRITEMODE_565, GR_LFBWRITEMODE_1555, GR_LFBWRITEMODE_8888, GR_LFBWRITEMODE_565_DEPTH, GR_LFBWRITEMODE_888}) {
        if (at == 1) grFogColorValue(0x00ff8000), grFogMode(GR_FOG_DISABLE), blending(true);
        if (!grLfbLock(GR_LFB_WRITE_ONLY, GR_BUFFER_BACKBUFFER, mode, GR_ORIGIN_UPPER_LEFT, FXTRUE, &info)) printf("grLfbLock fails for mode %d\n", mode);
        bool words = mode < GR_LFBWRITEMODE_888;
        for (int y = 0; y < 80; y++)
            for (int x = 0; x < 80; x++) {
                uint8_t *to = (uint8_t *) info.lfbPtr + (250 + y) * info.strideInBytes;
                uint32_t v = pixel(mode, x * 2, y);
                if (mode == GR_LFBWRITEMODE_8888) v = (v & 0xffffff) | (x * 3) << 24;
                if (words) put((uint16_t *) to + 240 + at * 80 + x, v);
                else put((uint32_t *) to + 240 + at * 80 + x, v);
            }
        grLfbUnlock(GR_LFB_WRITE_ONLY, GR_BUFFER_BACKBUFFER);
        at++;
    }
    blending(false);
    // the depth buffer through the pointer, then a triangle against it
    if (!grLfbLock(GR_LFB_WRITE_ONLY, GR_BUFFER_AUXBUFFER, GR_LFBWRITEMODE_ZA16, GR_ORIGIN_UPPER_LEFT, FXFALSE, &info)) printf("no lock of the depth buffer\n");
    for (int y = 0; y < 100; y++)
        for (int x = 0; x < 200; x += 2)
            put((uint32_t *) ((uint8_t *) info.lfbPtr + (370 + y) * info.strideInBytes + (20 + x) * 2), (x + 1) * 300 << 16 | (x * 300 & 0xffff));
    grLfbUnlock(GR_LFB_WRITE_ONLY, GR_BUFFER_AUXBUFFER);
    untextured();
    rectangle(10, 365, 300, 110, 0, 0, 0xffffe040, 2);
    check();
    // and both read
    uint32_t sum = 0;
    for (GrBuffer_t buffer : {GR_BUFFER_BACKBUFFER, GR_BUFFER_AUXBUFFER}) {
        if (!grLfbLock(GR_LFB_READ_ONLY, buffer, GR_LFBWRITEMODE_ANY, GR_ORIGIN_UPPER_LEFT, FXFALSE, &info)) printf("no lock for reading\n");
        for (int y = 200; y < 470; y += 9)
            for (int x = 0; x < 640; x += 14) sum += take((const uint16_t *) ((uint8_t *) info.lfbPtr + y * info.strideInBytes) + x);
        grLfbUnlock(GR_LFB_READ_ONLY, buffer);
    }
    end();
}
static void triple() {                                                  // needs 4 MB
    setenv("SST_TRIPLE_BUFFER", "1", 1);                                // this Glide refuses to open three, but its start-up code can do it
    start(GR_RESOLUTION_640x480);
    Texture stone = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_INTENSITY_8, marble);
    smooth();
    modulate();
    use(stone);
    depth(GR_DEPTHBUFFER_ZBUFFER);
    for (int frame = 0; frame < 6; frame++) {
        grBufferClear(0x00100000 * frame + 0x20, 0, GR_ZDEPTHVALUE_FARTHEST);
        surface(24, 12, 4, 1, {frame * .5f, -.6f, 7}, torus(0, 0, 0, 1.8f, .7f));
        check(false);
        grBufferSwap(frame < 4 ? 1 : 0);
        while (grBufferNumPending() > 2);
        if (frame & 1) { grSstIdle(); card_retrace(); card_check(0); }
    }
    end();
}
static void primitives() {                                              // 800 x 600 leaves no room for depth in 2 MB
    start(GR_RESOLUTION_800x600, 2, 0, GR_ORIGIN_LOWER_LEFT);
    untextured();
    grDisableAllEffects();
    grBufferClear(0x00202020, 0, 0);
    srand(1);
    for (int i = 0; i < 400; i++) {
        GrVertex v = flat(rand() % 3200 / 8.f, rand() % 2400 / 8.f, 0, 0, 0xff000000 | (rand() & 0xffffff));
        grDrawPoint(&v);
    }
    for (int i = 0; i < 60; i++) {
        GrVertex a = flat(600, 150, 0, 0, 0xffffffff), b = flat(600 + 180 * cosf(i * PI / 30), 150 + 140 * sinf(i * PI / 30), 0, 0, 0xffff0000 + i * 4);
        if (i & 1) grDrawLine(&a, &b);
        else { blending(true); grAADrawLine(&a, &b); blending(false); }
    }
    GrVertex fan[9];
    int order[9];
    for (int i = 0; i < 9; i++) {
        order[i] = 8 - i;
        fan[i] = flat(150 + 110 * cosf(i * PI / 4.5f), 450 + 110 * sinf(i * PI / 4.5f), 0, 0, 0xff000000 | (i * 28) << 16 | (255 - i * 28) << 8 | (i & 1) * 255);
    }
    grCullMode(GR_CULL_NEGATIVE);
    grDrawPolygonVertexList(9, fan);
    grCullMode(GR_CULL_POSITIVE);
    for (GrVertex &v : fan) v.x += 230;
    grDrawPolygon(9, order, fan);
    grCullMode(GR_CULL_DISABLE);
    blending(true);
    for (GrVertex &v : fan) v.x += 230;
    grAADrawPolygonVertexList(9, fan);
    blending(false);
    grClipWindow(420, 20, 780, 580);
    GrVertex a = flat(300, 250, 0, 0, 0xffff00ff), b = flat(900, 300, 0, 0, 0xffffff00), c = flat(700, 700, 0, 0, 0xff00ffff);
    guDrawTriangleWithClip(&a, &b, &c);                                 // clipped by the program library
    for (GrVertex *v : {&a, &b, &c}) v->y -= 500, v->r *= .5f;
    grDrawTriangle(&a, &b, &c);                                         // by the card
    grClipWindow(0, 0, 800, 600);
    check(false);
    grBufferSwap(1);
    // each colour combination of the older interface
    grBufferClear(0x00000000, 0, 0);
    Texture light = texture(GR_LOD_64, GR_LOD_1, GR_ASPECT_1x1, GR_TEXFMT_ARGB_4444, spot);
    Texture brick = texture(GR_LOD_128, GR_LOD_1, GR_ASPECT_1x2, GR_TEXFMT_ARGB_8332, bricks);
    smooth();
    grTexCombine(GR_TMU0, GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, GR_COMBINE_FUNCTION_LOCAL, GR_COMBINE_FACTOR_NONE, FXFALSE, FXFALSE);
    grConstantColorValue(0xc040a0e0);
    for (int i = 0; i <= GR_COLORCOMBINE_ONE; i++) {
        guColorCombineFunction(i);
        guAlphaSource(i & 1 ? GR_ALPHASOURCE_TEXTURE_ALPHA : GR_ALPHASOURCE_ITERATED_ALPHA);
        use(i & 2 ? brick : light);
        blending(i % 3 == 2);
        float x = 10 + i % 5 * 158, y = 10 + i / 5 * 146;
        GrVertex p[4] = {flat(x, y, 0, 0, 0xffff0000), flat(x + 150, y, 256, 0, 0x80ffff00), flat(x + 150, y + 138, 256, 256, 0xff00ff80), flat(x, y + 138, 0, 256, 0x402020ff)};
        grDrawPlanarPolygonVertexList(4, p);
        grDrawTriangle(&p[0], &p[1], &p[2]);
    }
    check(false);
    end();
}
static void memory() {                                                  // textures managed by Glide: gu calls, compressed colours, shapes
    start(GR_RESOLUTION_640x480);
    static const GrAspectRatio_t aspects[] = {GR_ASPECT_8x1, GR_ASPECT_4x1, GR_ASPECT_2x1, GR_ASPECT_1x1, GR_ASPECT_1x2, GR_ASPECT_1x4, GR_ASPECT_1x8};
    static const float wide[] = {1, 1, 1, 1, .5f, .25f, .125f}, high[] = {.125f, .25f, .5f, 1, 1, 1, 1};
    grBufferClear(0x00404040, 0, GR_ZDEPTHVALUE_FARTHEST);
    decal();
    GuNccTable colors;                                                  // brightness by the upper four bits, two colour axes
    memset(&colors, 0, sizeof colors);
    for (int i = 0; i < 16; i++) colors.yRGB[i] = i * 17;
    for (int i = 0; i < 4; i++) {
        colors.iRGB[i][0] = (i - 1) * 60; colors.iRGB[i][1] = 0; colors.iRGB[i][2] = -(i - 1) * 60;
        colors.qRGB[i][0] = 0; colors.qRGB[i][1] = (i - 1) * 60; colors.qRGB[i][2] = (i - 1) * 20;
    }
    for (int i = 0; i < 4; i++) {
        colors.packed_data[i] = colors.yRGB[4 * i] | colors.yRGB[4 * i + 1] << 8 | colors.yRGB[4 * i + 2] << 16 | uint32_t(colors.yRGB[4 * i + 3]) << 24;
        colors.packed_data[4 + i] = (colors.iRGB[i][0] & 511) << 18 | (colors.iRGB[i][1] & 511) << 9 | (colors.iRGB[i][2] & 511);
        colors.packed_data[8 + i] = (colors.qRGB[i][0] & 511) << 18 | (colors.qRGB[i][1] & 511) << 9 | (colors.qRGB[i][2] & 511);
    }
    for (int row = 0; row < 3; row++)
        for (int i = 0; i < 7; i++) {
            int format = row == 0 ? GR_TEXFMT_YIQ_422 : row == 1 ? GR_TEXFMT_RGB_565 : GR_TEXFMT_AYIQ_8422;
            GrLOD_t large = row == 1 ? GR_LOD_256 : GR_LOD_64;
            std::vector<uint8_t> data = pictures(large, GR_LOD_1, aspects[i], row == 1 ? format : row == 0 ? GR_TEXFMT_RGB_332 : GR_TEXFMT_ARGB_8332, row == 1 ? levels : spot);
            int size = 256 >> large;
            GrMipMapId_t id = guTexAllocateMemory(GR_TMU0, GR_MIPMAPLEVELMASK_BOTH, size * wide[i], size * high[i], format, GR_MIPMAP_NEAREST, GR_LOD_1, large, aspects[i],
                                                  GR_TEXTURECLAMP_WRAP, GR_TEXTURECLAMP_CLAMP, GR_TEXTUREFILTER_BILINEAR, GR_TEXTUREFILTER_BILINEAR, 0, FXFALSE);
            if (id == GR_NULL_MIPMAP_HANDLE) { printf("no texture memory\n"); continue; }
            guTexDownloadMipMap(id, data.data(), row == 1 ? nullptr : &colors);
            guTexSource(id);
            float shrink = row == 1 ? 1 << i % 4 : 1;
            rectangle(5 + i * 90, 5 + row * 160, 85, 150, 384 * wide[i] / wide[i] * (row == 1 ? shrink : 1), 256 * high[i] * (row == 1 ? shrink : 1));
        }
    check();
    end();
}

static const struct { const char *name; void (*run)(); int frame, units; } programs[] = {
    {"glide-detect", detect, 2, 1}, {"glide-splash", splash, 2, 1}, {"glide-objects", objects, 2, 1}, {"glide-fog", fog, 2, 1}, {"glide-blend", blend, 2, 1},
    {"glide-lfb", lfb, 2, 1}, {"glide-triple.fb4", triple, 4, 1}, {"glide-primitives", primitives, 2, 1}, {"glide-memory", memory, 2, 1},
    {"glide-detect.fb4.tmu2", detect, 4, 2},
};
int main(int argc, char **argv) {
    if (argc < 2) return 1;
    setenv("FX_GLIDE_NO_SPLASH", "1", 1);                               // else each start shows it for seconds
    int bad = 0;
    for (auto &p : programs) {
        bool wanted = argc == 2;
        for (int i = 2; i < argc; i++) wanted |= !strcmp(argv[i], p.name);
        if (!wanted) continue;
        fflush(stdout);
        pid_t child = fork();                                           // a new card and a new Glide
        if (!child) {
            printf("%s\n", p.name);
            card_open(p.frame, p.units);
            p.run();
            card_store((std::string(argv[1]) + "/" + p.name + ".trace").c_str());
            fflush(stdout);
            _exit(0);
        }
        int status;
        waitpid(child, &status, 0);
        if (status) { bad = 1; printf("%s: failed, status %x\n", p.name, status); }
    }
    return bad;
}
