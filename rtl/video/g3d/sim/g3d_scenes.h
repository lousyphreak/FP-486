// Command streams for the model and the core: pictures that use the features
// and random state for the comparison. Each scene writes its textures and
// meshes into memory and returns the stream.
#pragma once
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <random>
#include <string>
#include <vector>
#include "../lib/g3d.h"
#include "g3d_voodoo_tex.h"
#include "g3d_voodoo_combine.h"

struct Scene {
    std::vector<uint32_t> cmd;
    uint8_t *mem;
    int w = 640, h = 480, bpp = 16;
    uint32_t color = 0xf800000, depth = 0xe400000, heap = 0xe600000;
    g3d_out out;
    uint32_t buffer[256];
    explicit Scene(uint8_t *m) : mem(m) {
        out.start = out.p = buffer; out.end = buffer + 256; out.user = this;
        out.flush = [](g3d_out *o) { Scene *s = (Scene *)o->user; s->cmd.insert(s->cmd.end(), o->start, o->p); o->p = o->start; };
    }
    Scene(const Scene &) = delete;
    g3d_out *o() { return &out; }
    int pitch() const { return w * (bpp == 32 ? 4 : 2); }
    uint32_t alloc(uint32_t n, uint32_t align = 128) { heap = (heap + align - 1) & ~(align - 1); uint32_t a = heap; heap += n; return a; }
    void begin(uint32_t clear = 0x31a631a6, bool hiz = true) {
        g3d_init(o());
        g3d_target(o(), color, pitch(), bpp, depth, w, h);
        g3d_viewport(o(), 0, 0, w, h);
        g3d_reg(o(), G3D_RASTER, hiz ? G3D_HIZ : 0);
        g3d_reg(o(), G3D_CLEAR_COLOR, clear);
        g3d_reg(o(), G3D_CLEAR_Z, 0x00ffffff);
        g3d_clear(o(), 1, 2, 0, 0, w, h);
    }
    const std::vector<uint32_t> &end() { g3d_expand_depth(o(), 0, 0, w, h); g3d_fence(o(), 1); out.flush(&out); return cmd; }
};

struct Mesh { uint32_t vertices, indices, count, nv; uint32_t format; };

// Interleaved vertices: position, normal, colour, two sets of coordinates
inline Mesh grid_mesh(Scene &s, int nu, int nv, uint32_t format, const std::function<void(float, float, float *, float *, float *)> &f) {
    std::vector<uint32_t> v;
    auto put = [&](float x) { uint32_t u; memcpy(&u, &x, 4); v.push_back(u); };
    for (int j = 0; j <= nv; j++) for (int i = 0; i <= nu; i++) {
        float p[3], n[3], t[2]; f((float)i / nu, (float)j / nv, p, n, t);
        for (float x : p) put(x);
        if (format & G3D_FMT_NORMAL) for (float x : n) put(x);
        if (format & G3D_FMT_COLOR) v.push_back(0xff000000 | (uint32_t)(255 * i / nu) << 16 | (uint32_t)(255 * j / nv) << 8 | 128);
        if (format & (3 << 4)) { put(t[0]); put(t[1]); }
        if (format & (3 << 6)) { put(t[0] * 0.25f); put(t[1] * 0.25f); }
    }
    std::vector<uint16_t> ix;
    // Strips of 8 columns, so that a row's vertices are still cached for the next
    for (int c = 0; c < nu; c += 8) for (int j = 0; j < nv; j++) for (int i = c; i < std::min(nu, c + 8); i++) {
        int a = j * (nu + 1) + i, b = a + 1, d = a + nu + 1, e = d + 1;
        for (int k : {a, d, b, b, d, e}) ix.push_back(k);
    }
    Mesh m; m.nv = (nu + 1) * (nv + 1); m.count = ix.size(); m.format = format | (uint32_t)(v.size() / m.nv) << 16;
    m.vertices = s.alloc(v.size() * 4, 16); memcpy(s.mem + m.vertices, v.data(), v.size() * 4);
    m.indices = s.alloc(ix.size() * 2, 16); memcpy(s.mem + m.indices, ix.data(), ix.size() * 2);
    return m;
}
inline Mesh torus(Scene &s, int nu, int nv, float R, float r, uint32_t format, float ru = 4, float rv = 2) {
    return grid_mesh(s, nu, nv, format, [=](float u, float v, float *p, float *n, float *t) {
        float a = u * 6.2831853f, b = v * 6.2831853f;
        n[0] = cosf(a) * cosf(b); n[1] = sinf(b); n[2] = sinf(a) * cosf(b);
        p[0] = cosf(a) * (R + r * cosf(b)); p[1] = r * sinf(b); p[2] = sinf(a) * (R + r * cosf(b));
        t[0] = u * ru; t[1] = v * rv;
    });
}
inline void draw_mesh(Scene &s, const Mesh &m) {
    g3d_reg(s.o(), G3D_VTX_BASE, m.vertices);
    g3d_reg(s.o(), G3D_VTX_FORMAT, m.format);
    g3d_draw_indexed(s.o(), G3D_LIST, m.indices, m.count);
}

// A mipmapped texture from a function of texel coordinates (0 to 1)
inline uint32_t make_texture(Scene &s, int fmt, int lw, int lh, const std::function<uint32_t(float, float, int)> &f, int faces = 1) {
    uint32_t a = s.alloc(g3d_texture_bytes(fmt, lw, lh, faces == 6));
    for (int face = 0; face < faces; face++) for (int l = 0; l <= g3d_max_level(lw, lh); l++) {
        int w = std::max(1, (1 << lw) >> l), h = std::max(1, (1 << lh) >> l);
        std::vector<uint32_t> px(w * h);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            uint32_t sum[4] = {};
            for (int k = 0; k < 4; k++) { uint32_t c = f((x + 0.25f + 0.5f * (k & 1)) / w, (y + 0.25f + 0.5f * (k >> 1)) / h, face); for (int b = 0; b < 4; b++) sum[b] += c >> (8 * b) & 255; }
            px[y * w + x] = sum[0] / 4 | sum[1] / 4 << 8 | sum[2] / 4 << 16 | sum[3] / 4 << 24;
        }
        uint8_t *dst = s.mem + a + g3d_level_offset(fmt, lw, lh, l, face);
        std::vector<uint8_t> raw;
        auto p16 = [&](uint32_t v) { raw.push_back(v); raw.push_back(v >> 8); };
        if (fmt == G3D_DXT1 || fmt == G3D_DXT5 || fmt == G3D_DXT3) {  // a plain min/max encoder
            int bw = std::max(1, w / 4), bh = std::max(1, h / 4);
            for (int by = 0; by < bh; by++) for (int bx = 0; bx < bw; bx++) {
                uint32_t t[16]; int lo = 0, hi = 0;
                auto lum = [](uint32_t c) { return (int)((c >> 16 & 255) * 2 + (c >> 8 & 255) * 5 + (c & 255)); };
                for (int i = 0; i < 16; i++) { t[i] = px[std::min(h - 1, by * 4 + i / 4) * w + std::min(w - 1, bx * 4 + i % 4)]; if (lum(t[i]) < lum(t[lo])) lo = i; if (lum(t[i]) > lum(t[hi])) hi = i; }
                auto c565 = [](uint32_t c) { return (c >> 19 & 31) << 11 | (c >> 10 & 63) << 5 | (c >> 3 & 31); };
                uint32_t c0 = c565(t[hi]), c1 = c565(t[lo]), bits = 0;
                bool sw = c0 < c1; if (sw) std::swap(c0, c1);
                int l0 = lum(t[hi]), l1 = lum(t[lo]);
                for (int i = 0; i < 16; i++) { int q = l0 == l1 ? 0 : (l0 - lum(t[i])) * 3 / (l0 - l1), code = q == 0 ? 0 : q == 1 ? 2 : q == 2 ? 3 : 1; if (sw) code ^= 1; bits |= (uint32_t)code << (2 * i); }
                if (fmt == G3D_DXT3) for (int i = 0; i < 4; i++) p16((t[4 * i] >> 28) | (t[4 * i + 1] >> 28) << 4 | (t[4 * i + 2] >> 28) << 8 | (t[4 * i + 3] >> 28) << 12);
                if (fmt == G3D_DXT5) { int a0 = 0, a1 = 255; for (uint32_t c : t) { a0 = std::max<int>(a0, c >> 24); a1 = std::min<int>(a1, c >> 24); } raw.push_back(a0); raw.push_back(a1); uint64_t m = 0;
                    for (int i = 0; i < 16; i++) { int q = a0 == a1 ? 0 : (a0 - (int)(t[i] >> 24)) * 7 / (a0 - a1); m |= (uint64_t)(q == 0 ? 0 : q == 7 ? 1 : q + 1) << (3 * i); } for (int i = 0; i < 6; i++) raw.push_back(m >> (8 * i)); }
                p16(c0); p16(c1); p16(bits); p16(bits >> 16);
            }
            memcpy(dst, raw.data(), raw.size());
            continue;
        }
        for (uint32_t c : px) {
            uint32_t A = c >> 24, R = c >> 16 & 255, G = c >> 8 & 255, B = c & 255, L = (R * 2 + G * 5 + B) / 8;
            switch (fmt) {
            case G3D_ARGB8888: p16(c); p16(c >> 16); break;
            case G3D_RGB565: p16((R >> 3) << 11 | (G >> 2) << 5 | B >> 3); break;
            case G3D_ARGB1555: p16((A >> 7) << 15 | (R >> 3) << 10 | (G >> 3) << 5 | B >> 3); break;
            case G3D_ARGB4444: p16((A >> 4) << 12 | (R >> 4) << 8 | (G >> 4) << 4 | B >> 4); break;
            case G3D_AL88: p16(A << 8 | L); break;
            case G3D_A8: raw.push_back(A); break;
            default: raw.push_back(L);
            }
        }
        g3d_tile_level(dst, raw.data(), fmt, w, h);
    }
    return a;
}
inline uint32_t bricks(float u, float v, int) {
    float y = v * 8, x = u * 4 + (((int)y & 1) ? 0.5f : 0); x -= floorf(x); y -= floorf(y);
    float n = 0.85f + 0.15f * sinf(u * 97) * sinf(v * 113);
    bool m = x < 0.06f || y < 0.1f;
    return 0xff000000 | (uint32_t)((m ? 170 : 190) * n) << 16 | (uint32_t)((m ? 165 : 80) * n) << 8 | (uint32_t)((m ? 155 : 55) * n);
}
inline uint32_t checker(float u, float v, int) { return ((int)(u * 8) + (int)(v * 8)) & 1 ? 0xffe8e8e0 : 0xff303848; }
inline uint32_t spot(float u, float v, int) { float d = 4 * ((u - .5f) * (u - .5f) + (v - .5f) * (v - .5f)); int c = d < 1 ? (int)(255 * (1 - d)) : 0; return (uint32_t)c << 24 | c * 0x10101; }
inline uint32_t leaves(float u, float v, int) { float d = sinf(u * 25) * sinf(v * 25); return (d > 0 ? 0xff000000 : 0) | 0x208030 + (int)(d * 60) * 0x100; }
inline uint32_t sky(float u, float v, int face) {
    static const uint32_t base[6] = {0xc04040, 0x40c040, 0x80b0ff, 0x604020, 0x4040c0, 0xc0c040};
    float g = 0.6f + 0.4f * v; bool line = u < .04f || v < .04f || u > .96f || v > .96f || fabsf(u - v) < .02f;
    uint32_t b = base[face]; return 0xff000000 | (line ? 0xffffff : (uint32_t)((b >> 16) * g) << 16 | (uint32_t)((b >> 8 & 255) * g) << 8 | (uint32_t)((b & 255) * g));
}

struct Camera {
    float proj[16], mv[16], eye[3];
    void set(Scene &s, float yaw, float pitch, float dist, float x = 0, float y = 0, float z = 0, float fov = 1.0f) {
        float cy = cosf(yaw), sy = sinf(yaw), cp = cosf(pitch), sp = sinf(pitch);
        float r[16] = {cy, 0, sy, x, sp * sy, cp, -sp * cy, y, -cp * sy, sp, cp * cy, z - dist, 0, 0, 0, 1};
        memcpy(mv, r, sizeof r);
        g3d_perspective(proj, fov, (float)s.w / s.h, 0.5f, 100.0f);
        float m[16]; g3d_mul(m, proj, mv);
        g3d_constants(s.o(), 0, 4, m);
        for (int i = 0; i < 3; i++) eye[i] = -(r[i] * r[3] + r[4 + i] * r[7] + r[8 + i] * r[11]);
        float c[8] = {eye[0], eye[1], eye[2], 24, .15f, .15f, .2f, 1};
        g3d_constants(s.o(), 14, 2, c);
    }
};
inline void light(Scene &s, int n, float x, float y, float z, bool directional, uint32_t rgb) {
    float l = directional ? sqrtf(x * x + y * y + z * z) : 1, r = (rgb >> 16) / 255.f, g = (rgb >> 8 & 255) / 255.f, b = (rgb & 255) / 255.f;
    float c[16] = {x / l, y / l, z / l, 0, r, g, b, 0, r, g, b, 0, directional ? 0 : .3f, 0, 0, 0};
    g3d_constants(s.o(), 32 + 4 * n, 4, c);
}

// ------------------------------------------------------------------ scenes
inline void scene_lit(Scene &s) {               // smooth lit tori, no texture
    s.begin();
    Mesh m = torus(s, 48, 24, 1.6f, .7f, G3D_FMT_NORMAL | G3D_FMT_TEX0(2));
    g3d_ff f = {}; f.lights = 2; f.specular = 1; f.positional = 2;
    g3d_fixed_function(s.o(), &f, 0); g3d_reg(s.o(), G3D_VS_PC, 0);
    light(s, 0, .5f, .8f, .6f, true, 0xd0a080); light(s, 1, 2, 2, 0, false, 0x4080ff);
    g3d_combine(s.o(), 0, 0, 1, 0);
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_CULL_CW);
    Camera c; c.set(s, .5f, .7f, 6); draw_mesh(s, m);
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_CULL_CW | G3D_FLAT);
    c.set(s, 1.5f, 1.2f, 6, 1.5f, 1.2f); draw_mesh(s, m);
}
inline void scene_textured(Scene &s) {          // ground through the near plane, light map, trilinear, fog
    s.begin(0x9cd39cd3);
    uint32_t t = make_texture(s, G3D_RGB565, 8, 8, bricks), l = make_texture(s, G3D_L8, 6, 6, [](float u, float v, int) { float d = .55f + .45f * sinf(u * 6.283f) * sinf(v * 6.283f); return 0xff000000 | (uint32_t)(255 * d) * 0x10101; });
    Mesh ground = grid_mesh(s, 4, 4, G3D_FMT_NORMAL | G3D_FMT_TEX0(2) | G3D_FMT_TEX1(2), [](float u, float v, float *p, float *n, float *t) {
        p[0] = (u - .5f) * 80; p[1] = -1.5f; p[2] = (v - .5f) * -80; n[0] = n[2] = 0; n[1] = 1; t[0] = u * 40; t[1] = v * 40; });
    Mesh m = torus(s, 32, 16, 1.4f, .6f, G3D_FMT_NORMAL | G3D_FMT_TEX0(2) | G3D_FMT_TEX1(2));
    g3d_texture(s.o(), 0, t, G3D_TEX_MODE(G3D_RGB565, 8, 8) | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(6), 0);
    g3d_texture(s.o(), 1, l, G3D_TEX_MODE(G3D_L8, 6, 6) | G3D_LINEAR | G3D_MIP_NEAREST | G3D_MAXLEVEL(4), 0);
    g3d_ff f = {}; f.lights = 1; f.texture0 = f.texture1 = 1; f.fog = 1;
    g3d_fixed_function(s.o(), &f, 0); g3d_reg(s.o(), G3D_VS_PC, 0);
    light(s, 0, .5f, .8f, .6f, true, 0xffffff);
    float fog[4] = {-1 / 35.f, 40 / 35.f, 0, 0}; g3d_constants(s.o(), 8, 1, fog);
    g3d_reg(s.o(), G3D_FOG, 0x9c9a9c);
    g3d_combine(s.o(), G3D_TEX_MODULATE, G3D_TEX_MODULATE2, 0, 1);
    g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL | G3D_DITHER);
    Camera c; c.set(s, .3f, .25f, 5); draw_mesh(s, ground); draw_mesh(s, m);
}
inline void scene_effects(Scene &s) {           // cube map, alpha test, blending, stencil mirror, bump mapping
    s.begin(0x10821082);
    uint32_t cube = make_texture(s, G3D_ARGB8888, 6, 6, sky, 6), leaf = make_texture(s, G3D_ARGB1555, 6, 6, leaves), glow = make_texture(s, G3D_ARGB4444, 5, 5, spot),
             dxt = make_texture(s, G3D_DXT1, 7, 7, checker);
    uint32_t bump = make_texture(s, G3D_ARGB8888, 7, 7, [](float u, float v, int) {
        float x = u * 8 - floorf(u * 8) - .5f, y = v * 8 - floorf(v * 8) - .5f, r = x * x + y * y, z;
        if (r < .16f) z = sqrtf(.25f - r); else x = y = 0, z = 1;
        float l = sqrtf(x * x + y * y + z * z); auto e = [&](float n) { return (uint32_t)(127.5f + 127.5f * n / l); };
        return 0xff000000 | e(x) << 16 | e(y) << 8 | e(z); });
    auto quad = [&](float z, float x0, float y0, float x1, float y1, float r) { return grid_mesh(s, 2, 2, G3D_FMT_NORMAL | G3D_FMT_TEX0(2), [=](float u, float v, float *p, float *n, float *t) {
        p[0] = x0 + (x1 - x0) * u; p[1] = y1 + (y0 - y1) * v; p[2] = z; n[0] = n[1] = 0; n[2] = 1; t[0] = u * r; t[1] = v * r; }); };
    g3d_ff f = {}; f.texture0 = 1;
    g3d_fixed_function(s.o(), &f, 0); g3d_reg(s.o(), G3D_VS_PC, 0);
    Camera c; c.set(s, 0, 0, 5);
    g3d_combine(s.o(), G3D_TEX_REPLACE, 0, 0, 0);
    g3d_texture(s.o(), 0, dxt, G3D_TEX_MODE(G3D_DXT1, 7, 7) | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(5), 0);
    draw_mesh(s, quad(-3, -5, -4, 5, 4, 3));
    // Bump mapped panel: texture . light, squared for a highlight
    g3d_texture(s.o(), 0, bump, G3D_TEX_MODE(G3D_ARGB8888, 7, 7) | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(5), 0);
    g3d_reg(s.o(), G3D_CONST0, 0xffb8c0e0); g3d_reg(s.o(), G3D_CONST1, 0xffd0a060);
    g3d_stage(s.o(), 0, G3D_IN(G3D_T0 | G3D_EXPAND, G3D_C0 | G3D_EXPAND, 0, 0), 0, G3D_OUT(G3D_SPARE0, 0, 0) | G3D_AB_DOT, 0);
    g3d_stage(s.o(), 1, G3D_IN(G3D_SPARE0, G3D_SPARE0, 0, 0), 0, G3D_OUT(G3D_SPARE1, 0, 0), 0);
    g3d_final(s.o(), G3D_IN(G3D_SPARE0, G3D_C1, 0, G3D_EF), G3D_SPARE1, G3D_SPARE1, G3D_ONE, 2);
    draw_mesh(s, quad(-.5f, -3.2f, .3f, -.8f, 2.3f, 1));
    // Alpha tested leaves, both depth and colour
    g3d_combine(s.o(), G3D_TEX_REPLACE, 0, 0, 0);
    g3d_texture(s.o(), 0, leaf, G3D_TEX_MODE(G3D_ARGB1555, 6, 6) | G3D_MIP_NEAREST | G3D_MAXLEVEL(4), 0);
    g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL | G3D_ALPHA_TEST(G3D_GEQUAL, 128));
    draw_mesh(s, quad(0, .8f, .3f, 3.2f, 2.3f, 2)); draw_mesh(s, quad(-.3f, 1, .1f, 3.4f, 2.1f, 1));
    // Stencil: a frame that is only drawn where the first quad was not
    g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL);
    g3d_reg(s.o(), G3D_STENCIL0, 1 | G3D_ALWAYS << 1 | 2 << 10 | 1 << 16);
    g3d_combine(s.o(), 0, 0, 0, 0); g3d_reg(s.o(), G3D_TEX0 + 1, 0);
    draw_mesh(s, quad(.2f, -3, -2.2f, -1, -.3f, 1));
    g3d_reg(s.o(), G3D_STENCIL0, 1 | G3D_NOTEQUAL << 1 | 5 << 10 | 1 << 16);
    g3d_reg(s.o(), G3D_CONST0, 0xffff8020);
    g3d_stage(s.o(), 0, G3D_IN(G3D_C0, G3D_ONE, 0, 0), 0, G3D_OUT(0, 0, G3D_SPARE0), 0);
    draw_mesh(s, quad(.1f, -3.2f, -2.4f, -.8f, -.1f, 1));
    g3d_reg(s.o(), G3D_STENCIL0, 0);
    // Reflective torus
    f = {}; f.reflect0 = 1; g3d_fixed_function(s.o(), &f, 64); g3d_reg(s.o(), G3D_VS_PC, 64);
    g3d_combine(s.o(), G3D_TEX_REPLACE, 0, 0, 0);
    g3d_texture(s.o(), 0, cube, G3D_TEX_MODE(G3D_ARGB8888, 6, 6) | G3D_CUBE | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(4), 0);
    c.set(s, .4f, .9f, 5, 1.2f, -.9f, 0);
    draw_mesh(s, torus(s, 40, 20, .8f, .35f, G3D_FMT_NORMAL | G3D_FMT_TEX0(2)));
    // Additive glows as screen space vertices in the stream
    g3d_reg(s.o(), G3D_VS_PC, 480); g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP);
    g3d_reg(s.o(), G3D_ZMODE, 1 | G3D_LESS << 1); g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL | G3D_BLENDING(G3D_BLEND_SRCA, G3D_BLEND_ONE));
    g3d_texture(s.o(), 0, glow, G3D_TEX_MODE(G3D_ARGB4444, 5, 5) | G3D_LINEAR | G3D_CLAMP_S | G3D_CLAMP_T, 0);
    g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0);
    g3d_reg(s.o(), G3D_VTX_FORMAT, G3D_FMT_W | G3D_FMT_COLOR | G3D_FMT_TEX0(2) | 7 << 16);
    std::mt19937 rng(7);
    for (int i = 0; i < 40; i++) {
        float x = rng() % 600, y = rng() % 440, r = 10 + rng() % 40;
        g3d_draw_immediate(s.o(), G3D_FAN, 4);
        for (int k = 0; k < 4; k++) {
            int a = k == 1 || k == 2, b = k >> 1;
            g3d_f(s.o(), x + a * r); g3d_f(s.o(), y + b * r); g3d_f(s.o(), .5f); g3d_f(s.o(), 1);
            g3d_dw(s.o(), 0xc0000000 | (rng() & 0xffffff)); g3d_f(s.o(), a); g3d_f(s.o(), b);
        }
    }
}

#include "g3d_gradients.h"

// Random triangles with random state: every field of every register. Seeds
// from 10000 on have large surfaces and textures.
// `more`: 1 triangles with gradients and pixels among them, 2 the Voodoo's depth and stipple.
inline void scene_random(Scene &s, unsigned seed, int batches, int per, int more = 0) {
    std::mt19937 rng(seed);
    auto r = [&](int n) { return (int)(rng() % n); };
    auto rf = [&](float a, float b) { return a + (b - a) * (rng() & 0xffff) / 65535.f; };
    s.w = 128 + 8 * r(8); s.h = 96; s.bpp = r(3) ? 16 : r(2) ? 32 : 15;
    const bool hiz = r(3), large = seed >= 10000;
    if (large) { s.w = 8 * (5 + r(252)); s.h = std::min(32 + r(2017), 0x7e000 / s.w & ~3); }
    s.begin(rng(), hiz);
    uint32_t tex[2], lw[2], lh[2], fmt[2]; bool cube[2];
    std::vector<uint32_t> pal(256); for (auto &p : pal) p = rng();
    g3d_dw(s.o(), 0xb1000000); for (auto p : pal) g3d_dw(s.o(), p);
    for (int b = 0; b < batches; b++) {
        if (b == 0 || (r(4) == 0 && !large)) for (int k = 0; k < 2; k++) {
            fmt[k] = r(12); cube[k] = r(6) == 0; lw[k] = r(9); lh[k] = cube[k] ? lw[k] : r(9);
            if (large) { lw[k] = r(cube[k] ? 10 : 12); lh[k] = cube[k] ? lw[k] : std::min(r(12), 20 - (int)lw[k]); }
            uint32_t n = g3d_texture_bytes(fmt[k], lw[k], lh[k], cube[k]);
            tex[k] = s.alloc(n, 8 << r(3)); if (g3d_block_bytes(fmt[k]) > 8) tex[k] = s.alloc(n, 64);
            for (uint32_t i = 0; i < n; i++) s.mem[tex[k] + i] = rng();
        }
        if (r(3) == 0) { g3d_reg(s.o(), G3D_SCISSOR0, r(30) | r(30) << 16); g3d_reg(s.o(), G3D_SCISSOR1, (s.w - r(30)) | (s.h - r(30)) << 16); }
        uint32_t raster = (r(3) ? 0 : r(3)) | r(4) << 2 | (hiz ? G3D_HIZ : 0);
        g3d_reg(s.o(), G3D_ZMODE, (r(5) ? 1 : 0) | (r(3) ? G3D_LESS + 2 * r(2) : r(8)) << 1 | (r(4) ? 16 : 0));
        g3d_reg(s.o(), G3D_STENCIL0, r(4) ? 0 : (rng() & 0xff1ffe) | 1);
        g3d_reg(s.o(), G3D_STENCIL1, r(2) ? 0xffff : rng() & 0xffff);
        g3d_reg(s.o(), G3D_BLEND, (r(2) ? 0 : G3D_BLENDING(r(10), r(10))) | r(2) << 12 | (r(3) ? 15 : r(16)) << 16 | (r(4) ? 0 : 1 << 20 | r(8) << 21 | (rng() & 255) << 24));
        g3d_reg(s.o(), G3D_ZOFFSET, r(3) ? 0 : (r(2001) - 1000) & 0xffffff);
        for (int k = 0; k < 2; k++) {
            uint32_t mode = G3D_TEX_MODE(fmt[k], lw[k], lh[k]) | (rng() & 0xff000);
            mode |= G3D_MAXLEVEL(g3d_max_level(lw[k], lh[k])) | (cube[k] ? G3D_CUBE : r(8) == 0 ? G3D_PROJECTED : 0);
            if (r(3) == 0) mode &= ~(1u << 24);
            g3d_texture(s.o(), k, tex[k], mode, r(3) ? 0 : r(64) - 32);
        }
        for (int k = 0; k < 2; k++) {
            auto in = [&]() { static const int src[] = {0, 1, 2, 3, 4, 5, 8, 9, 12, 13}; uint32_t v = 0; for (int i = 0; i < 4; i++) v |= (uint32_t)(src[r(10)] | r(2) << 4 | r(8) << 5) << (8 * i); return v; };
            auto out = [&](bool rgb) { static const int dst[] = {0, 4, 5, 8, 9, 12, 13}; int a = r(7), c = (a + 1 + r(6)) % 7, d; do d = r(7); while (d == a || d == c);
                return G3D_OUT(dst[a], dst[c], r(2) ? 12 : dst[d]) | (uint32_t)r(16) << 12 | (rgb && r(3) == 0 ? (uint32_t)r(4) << 16 : 0); };
            if (r(2)) g3d_stage(s.o(), k, in(), in(), out(true), out(false));
            else g3d_stage(s.o(), k, G3D_IN(4 + r(2), 8 + r(2), 12, 0x20), G3D_IN(0x14, 0x18, 0x1c, 0x20), 0xc00, 0xc00);
        }
        if (r(2)) { static const int src[] = {0, 1, 2, 3, 4, 5, 8, 9, 12, 13, 14, 15}; auto f = [&](int n) { return (uint32_t)(src[r(n)] | r(4) << 4); };
            g3d_final(s.o(), G3D_IN(f(12), f(12), f(12), f(12)), f(10), f(10), f(10), 1 + r(2)); }
        else g3d_final(s.o(), G3D_IN(0x20, 12, 0, 0), 0, 0, 0x1c, 1 + r(2));
        g3d_reg(s.o(), G3D_CONST0, rng()); g3d_reg(s.o(), G3D_CONST1, rng()); g3d_reg(s.o(), G3D_FOG, rng() & 0xffffff);
        if (more & 1) random_fog(s, rng);
        if (more & 2) raster |= random_depth(s, rng);
        // Vertices: in the stream as lists, strips, fans or indexed from memory
        bool screen = r(3) != 0;
        uint32_t f = r(16) | (uint32_t)r(4) << 4 | (uint32_t)r(4) << 6;
        if (screen) f |= 1;
        if (b % 3 == 0) {
            g3d_ff ff = {}; ff.lights = r(4); ff.positional = r(8); ff.specular = r(2); ff.texture0 = ff.texture1 = 1; ff.fog = r(2); ff.color = r(2);
            if (ff.specular && ff.lights) ff.fog = 1; else ff.secondary = 1;     // the combiners may read all of it
            g3d_fixed_function(s.o(), &ff, 0);
            Camera c; c.set(s, rf(-3, 3), rf(-1, 1), rf(1, 6));
            for (int i = 0; i < 4; i++) light(s, i, rf(-1, 1), rf(-1, 1), rf(-1, 1), !(ff.positional >> i & 1), rng() & 0xffffff);
        }
        g3d_reg(s.o(), G3D_RASTER, raster | (screen ? G3D_NO_CLIP : 0));
        g3d_reg(s.o(), G3D_VS_PC, screen ? 480 : 0);
        f |= g3d_vtx_dwords(f) << 16;
        g3d_reg(s.o(), G3D_VTX_FORMAT, f);
        int n = 3 + r(per), nv = n, kind = r(4);
        float span = r(3) ? 40 : r(2) ? 8 : 200, cx = rf(0, s.w), cy = rf(0, s.h);
        std::vector<uint32_t> v;
        auto put = [&](float x) { uint32_t u; memcpy(&u, &x, 4); v.push_back(u); };
        for (int i = 0; i < nv; i++) {
            if (r(12) == 0) { cx = rf(0, s.w); cy = rf(0, s.h); }
            if (screen) { put(cx + rf(-span, span)); put(cy + rf(-span, span)); put(r(20) ? rf(0, 1) : rf(-.1f, 1.1f)); put(r(3) ? rf(.05f, 1) : 1); }
            else { put(rf(-3, 3)); put(rf(-3, 3)); put(rf(-3, 3)); if (f & 1) put(1); }
            if (f & 2) { float x = rf(-1, 1), y = rf(-1, 1), z = rf(-1, 1), l = sqrtf(x * x + y * y + z * z) + 1e-3f; put(x / l); put(y / l); put(z / l); }
            if (f & 4) v.push_back(rng());
            if (f & 8) v.push_back(rng());
            float scale = r(3) ? 1 : 6;
            for (int k = 0; k < 2; k++) if (f >> (4 + 2 * k) & 3) for (unsigned l = 0; l < (f >> (4 + 2 * k) & 3) + 1; l++) put(l == 3 ? rf(.2f, 1) : rf(-scale, scale));
        }
        std::vector<uint16_t> ix; for (int i = 0; i < n * 2; i++) ix.push_back(r(3) ? std::max(0, std::min(nv - 1, i / 2 + r(5) - 2)) : r(nv));
        int prim = r(3);
        if (kind == 0) { g3d_draw_immediate(s.o(), prim, n); for (auto x : v) g3d_dw(s.o(), x); }
        else {
            uint32_t a = s.alloc(v.size() * 4, 4 << r(3)); memcpy(s.mem + a, v.data(), v.size() * 4);
            g3d_reg(s.o(), G3D_VTX_BASE, a);
            if (kind == 1) g3d_draw_array(s.o(), prim, 0, n);
            else if (kind == 2) { uint32_t i = s.alloc(ix.size() * 2, 16); memcpy(s.mem + i, ix.data(), ix.size() * 2); g3d_draw_indexed(s.o(), prim, i, ix.size()); }
            else g3d_draw_elements(s.o(), prim, ix.data(), ix.size());
        }
        if (more & 1) random_gradients(s, rng, per, cx, cy, span);
        if (r(10) == 0) { g3d_reg(s.o(), G3D_CLEAR_Z, r(2) ? 0xffffff : rng()); g3d_clear(s.o(), r(2), r(2), 8 * r(6), 4 * r(6), s.w - 8 * r(4), s.h - 4 * r(4)); }
        if (r(8) == 0) g3d_fence(s.o(), b + 2);
    }
}

// Textures as the Voodoo has them. `mode` has the flags of TEXn + 1 besides format and size, `more` those of TEXn + 3.
struct VoodooTexture {
    g3d_voodoo::Texture x;
    int fmt = G3D_RGB565;
    uint32_t base = 0;
    static bool wide(int f) { return f == G3D_RGB565 || f == G3D_ARGB1555 || f == G3D_ARGB4444 || f == G3D_AL88 || f >= G3D_ARGB8332; }
    void fill(Scene &s, const std::function<uint32_t(int, int, int)> &texel) const {
        for (int l = 0; l <= 9; l++) {
            if ((x.split && (l & 1) != x.odd) || (l == 9 && !(x.split && x.odd))) continue;
            for (int v = 0; v < 1 << g3d_voodoo::log_height(x, l); v++) for (int u = 0; u < 1 << g3d_voodoo::log_width(x, l); u++) {
                const uint32_t a = g3d_voodoo::texel_address(x, base, l, u, v), c = texel(l, u, v);
                s.mem[a] = c;
                if (x.wide) s.mem[a + 1] = c >> 8;
            }
        }
    }
    void use(Scene &s, int unit, uint32_t mode, uint32_t more, int bias16, uint32_t detail = 0) const {
        const int lw = x.s_wider ? 8 : 8 - x.aspect, lh = x.s_wider ? 8 - x.aspect : 8;
        g3d_reg(s.o(), G3D_DETAIL0 + unit, detail);
        g3d_dw(s.o(), 0x10040000u | (G3D_TEX0 + 4 * unit));
        g3d_dw(s.o(), base); g3d_dw(s.o(), G3D_TEX_MODE(fmt & 15, lw, lh) | mode); g3d_dw(s.o(), bias16 & 255);
        g3d_dw(s.o(), G3D_VT_ON | (fmt >> 4) | (x.split ? G3D_VT_SPLIT : 0) | (x.odd ? G3D_VT_ODD : 0) | more);
    }
};
inline void voodoo_palette(Scene &s, int unit, int bank, const std::function<uint32_t(int)> &colour) {
    g3d_dw(s.o(), 0xb1000000u | (uint32_t)(4 + 4 * unit + bank) << 12);
    for (int i = 0; i < 256; i++) g3d_dw(s.o(), colour(i));
}

// All formats side by side in all shapes: a disc on a ramp, tilted so that several levels are seen
inline void scene_voodootex(Scene &s) {
    static const int formats[12] = {G3D_RGB332, G3D_YIQ422, G3D_I8, G3D_L8, G3D_AI44, G3D_P8, G3D_ARGB8332, G3D_AYIQ8422, G3D_RGB565, G3D_ARGB1555, G3D_ARGB4444, G3D_AP88};
    s.begin(0x18e318e3);
    auto colour = [](int i) { return 0xff000000u | (uint32_t)(i & 0xe0) << 16 | (uint32_t)(i & 0x1c) << 11 | (uint32_t)(i & 3) << 6; };
    for (int b = 0; b < 3; b++) voodoo_palette(s, 0, b, colour);
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP); g3d_reg(s.o(), G3D_VS_PC, 480);
    g3d_reg(s.o(), G3D_ZMODE, 0);
    g3d_combine(s.o(), G3D_TEX_REPLACE, 0, 0, 0);
    g3d_reg(s.o(), G3D_VTX_FORMAT, G3D_FMT_W | G3D_FMT_TEX0(2) | 6 << 16);
    uint32_t at = 0xe900000;
    for (int f = 0; f < 12; f++) for (int a = 0; a < 7; a++) {
        VoodooTexture t;
        t.x.aspect = a < 4 ? a : a - 3; t.x.s_wider = a < 4; t.x.split = f % 3 != 0; t.x.odd = f % 3 == 2;
        t.fmt = formats[f]; t.x.wide = t.wide(t.fmt); t.base = at;
        at += (g3d_voodoo::level_start(t.x, 10) * (t.x.wide ? 2 : 1) + 7) & ~7u;
        t.fill(s, [&](int l, int u, int v) {
            const int w = 1 << g3d_voodoo::log_width(t.x, l), h = 1 << g3d_voodoo::log_height(t.x, l);
            const float x = (u + .5f) / w - .5f, y = (v + .5f) / h - .5f;
            const bool in = x * x + y * y < .16f;
            const int r = in ? 255 : 255 * u / w, g = in ? 40 * l : 255 * v / h, b = in ? 0 : 128;
            const uint32_t i332 = (r >> 5) << 5 | (g >> 5) << 2 | b >> 6;
            switch (t.fmt) {
            case G3D_I8: case G3D_L8: return (uint32_t)(r + g) / 2;
            case G3D_AI44: return (uint32_t)(r + g) / 32;
            case G3D_RGB565: return (uint32_t)(r >> 3) << 11 | (g >> 2) << 5 | b >> 3;
            case G3D_ARGB1555: return (uint32_t)(r >> 3) << 10 | (g >> 3) << 5 | b >> 3;
            case G3D_ARGB4444: return (uint32_t)(r >> 4) << 8 | (g >> 4) << 4 | b >> 4;
            default: return i332;
            }
        });
        t.use(s, 0, G3D_LINEAR | G3D_MIP_NEAREST, G3D_VT_LOD(0, 32) | G3D_VT_BANK(t.fmt == G3D_YIQ422 ? 1 : t.fmt == G3D_AYIQ8422 ? 2 : 0), 0);
        const float x0 = 4 + 53 * f, y0 = 4 + 68 * a, su = 1.5f * (t.x.s_wider ? 256 : 256 >> t.x.aspect), sv = 1.5f * (t.x.s_wider ? 256 >> t.x.aspect : 256);
        g3d_draw_immediate(s.o(), G3D_FAN, 4);
        for (int k = 0; k < 4; k++) {
            const int i = k == 1 || k == 2, j = k >> 1;
            const float w = j ? 1 : .4f;
            g3d_f(s.o(), x0 + 24.5f + 49 * (i - .5f) * w); g3d_f(s.o(), y0 + 64 * j); g3d_f(s.o(), .5f); g3d_f(s.o(), w); g3d_f(s.o(), i * su); g3d_f(s.o(), j * sv);
        }
    }
}

// The same with random state, sometimes with one of the core's own textures beside it;
// with `gradients`, q is far from s and t: exponents of its own
inline void scene_vtex(Scene &s, unsigned seed, int batches, int per, bool gradients = false) {
    static const int formats[] = {G3D_RGB565, G3D_ARGB1555, G3D_ARGB4444, G3D_L8, G3D_A8, G3D_AL88, G3D_P8, G3D_I8, 16, 17, 18, 19, 20, 21};
    std::mt19937 rng(seed + 77777);
    auto r = [&](int n) { return (int)(rng() % n); };
    auto rf = [&](float a, float b) { return a + (b - a) * (rng() & 0xffff) / 65535.f; };
    s.w = 128; s.h = 96; s.bpp = 32;
    s.begin(rng());
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP); g3d_reg(s.o(), G3D_VS_PC, 480);
    g3d_reg(s.o(), G3D_ZMODE, 0);
    for (int u = 0; u < 2; u++) for (int b = 0; b < 4; b++) voodoo_palette(s, u, b, [&](int) { return rng(); });
    // Four textures a unit: as many as may be in the caches at once
    VoodooTexture tex[2][4];
    uint32_t own[2] = {s.alloc(0x2000, 64), s.alloc(0x2000, 64)};
    for (uint32_t i = 0; i < 0x4000; i++) s.mem[own[0] + i] = rng();
    for (int u = 0; u < 2; u++) for (int i = 0; i < 4; i++) {
        VoodooTexture &t = tex[u][i];
        t.fmt = formats[r(14)];
        t.x.aspect = r(4); t.x.s_wider = r(2); t.x.split = r(2); t.x.odd = t.x.split && r(2); t.x.wide = t.wide(t.fmt);
        const uint32_t window = u ? 0xf000000 : 0xec00000;
        t.base = r(4) ? window + 0x40000 * i + 8 * r(0x2000) : window + 0x3c0000 + 8 * r(0x8000);     // or beyond the window's end
        t.fill(s, [&](int, int, int) { return rng(); });
    }
    for (int b = 0; b < batches; b++) {
        if (r(12) == 0) voodoo_palette(s, r(2), r(3), [&](int) { return rng(); });
        g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL | (r(4) ? 0 : G3D_BLENDING(4, 5)));
        bool own_q[2] = {};
        const int kind = r(4);              // which units are on
        for (int u = 0; u < 2; u++) {
            if (kind == u) { g3d_reg(s.o(), G3D_TEX0 + 4 * u + 1, 0); continue; }
            const uint32_t flags = (uint32_t)r(4) << 16 | (uint32_t)r(3) << 18 | (uint32_t)r(3) << 12 | (uint32_t)r(3) << 14;
            if (r(8) == 0) {
                const int f = r(2) ? formats[r(14)] : r(4) + 7;
                g3d_dw(s.o(), 0x10040000u | (G3D_TEX0 + 4 * u));
                g3d_dw(s.o(), own[u] + 8 * r(8)); g3d_dw(s.o(), G3D_TEX_MODE(f & 15, 5, 4) | G3D_MAXLEVEL(r(4)) | flags); g3d_dw(s.o(), r(256)); g3d_dw(s.o(), f >> 4 | G3D_VT_BANK(r(4)));
                continue;
            }
            const int lo = r(2) ? 0 : r(40), hi = r(2) ? 32 : r(64);
            own_q[u] = r(2);
            tex[u][r(4)].use(s, u, flags, G3D_VT_LOD(lo, hi) | G3D_VT_BANK(r(4)) | (own_q[u] ? G3D_VT_OWN_Q : 0) | (r(2) ? G3D_VT_FLIP : 0) | (r(2) ? G3D_VT_DETAIL : 0)
                             | (r(2) ? G3D_VT_POSITIVE : 0), r(2) ? 0 : 4 * (r(64) - 32), rng() & 0x1ffff);
        }
        if (kind < 2) g3d_stage(s.o(), 0, G3D_IN(8 + 1 - kind, G3D_ONE, 0, 0), G3D_IN(0x18 + 1 - kind, G3D_ONE, 0, 0), G3D_OUT(0, 0, G3D_SPARE0), G3D_OUT(0, 0, G3D_SPARE0));
        else g3d_stage(s.o(), 0, G3D_IN(G3D_T0, G3D_ONE, G3D_T1, G3D_ONE), G3D_IN(0x18, G3D_ONE, 0x19, G3D_ONE), G3D_OUT(0, 0, G3D_SPARE0) | 3 << 12, G3D_OUT(0, 0, G3D_SPARE0) | 3 << 12);
        if (gradients) {
            const float cx = rf(0, s.w), cy = rf(0, s.h), ds = exp2f(rf(-4, 6)), far = exp2f(rf(-12, 12));
            for (int i = r(per); i >= 0; i--) {
                float t[3][18] = {};
                for (auto &v : t) {
                    v[0] = cx + rf(-40, 40); v[1] = cy + rf(-40, 40); v[2] = .5f; v[3] = rf(.05f, 1);
                    for (int u = 0; u < 2; u++) {
                        const float q = own_q[u] ? rf(.02f, 1) * far : v[3];
                        v[12 + 3 * u] = v[0] * ds * q; v[13 + 3 * u] = v[1] * ds * q; v[14 + 3 * u] = q;
                    }
                }
                gradient_triangle(s, G3D_GRAD_TEX0 | G3D_GRAD_TEX1, t);
            }
            continue;
        }
        const uint32_t f = G3D_FMT_W | G3D_FMT_TEX0(4) | G3D_FMT_TEX1(4);
        g3d_reg(s.o(), G3D_VTX_FORMAT, f | g3d_vtx_dwords(f) << 16);
        const int n = 3 + r(per);
        g3d_draw_immediate(s.o(), r(3), n);
        const float span = r(3) ? 30 : 100, cx = rf(0, s.w), cy = rf(0, s.h);
        // From a texel for 16 pixels to a whole picture for one
        const float ds = exp2f(rf(-4, 9)), dt = r(3) ? ds : exp2f(rf(-4, 9)), os = r(3) ? 0 : rf(-3000, 3000), ot = r(3) ? 0 : rf(-300, 300);
        const bool flat = r(2);
        for (int i = 0; i < n; i++) {
            const float x = cx + rf(-span, span), y = cy + rf(-span, span), w = flat ? 1 : rf(.1f, 1);
            g3d_f(s.o(), x); g3d_f(s.o(), y); g3d_f(s.o(), .5f); g3d_f(s.o(), w);
            for (int u = 0; u < 2; u++) {
                const float q = own_q[u] ? (flat ? 1 : rf(-.2f, 1)) : 1;
                g3d_f(s.o(), (x * ds + os) * q); g3d_f(s.o(), (y * dt + ot) * q); g3d_f(s.o(), 0); g3d_f(s.o(), q);
            }
        }
    }
}

// ------------------------------------------- the Voodoo's combine modes
inline void voodoo_state(Scene &s, const g3d_voodoo_pixel &v) {
    for (int k = 0; k < 3; k++) g3d_stage(s.o(), k, v.comb[k][0], v.comb[k][1], v.comb[k][2], v.comb[k][3]);
    g3d_reg(s.o(), G3D_FINAL0, v.final0); g3d_reg(s.o(), G3D_FINAL1, v.final1);
    g3d_reg(s.o(), G3D_CONST0, v.const0); g3d_reg(s.o(), G3D_CONST1, v.const1);
    g3d_reg(s.o(), G3D_FOG, v.fog); g3d_reg(s.o(), G3D_KEY, v.key); g3d_reg(s.o(), G3D_BLEND, v.blend);
}
// A rectangle of the screen with a colour for each corner: they become the
// interpolated colour and, in reverse order, the secondary one with the fog
inline void panel(Scene &s, float x, float y, float w, float h, float z, const uint32_t c[4], float rs = 1, float rt = 1) {
    g3d_draw_immediate(s.o(), G3D_FAN, 4);
    for (int k = 0; k < 4; k++) {
        const int a = k == 1 || k == 2, b = k >> 1;
        g3d_f(s.o(), x + a * w); g3d_f(s.o(), y + b * h); g3d_f(s.o(), z); g3d_f(s.o(), 1);
        g3d_dw(s.o(), c[k]); g3d_dw(s.o(), c[3 - k]); g3d_f(s.o(), a * rs); g3d_f(s.o(), b * rt);
    }
}
#define VCOMB_FORMAT (G3D_FMT_W | G3D_FMT_COLOR | G3D_FMT_COLOR2 | G3D_FMT_TEX0(2) | 8u << 16)
inline void vcomb_begin(Scene &s, uint32_t clear) {
    s.begin(clear);
    g3d_reg(s.o(), G3D_VS_PC, 480); g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP); g3d_reg(s.o(), G3D_VTX_FORMAT, VCOMB_FORMAT);
}
inline void scene_vcomb(Scene &s) {             // what games use most, a panel for each
    vcomb_begin(s, 0x39e739e7);
    const uint32_t t = make_texture(s, G3D_ARGB4444, 6, 6, [](float u, float v, int f) { return (spot(u, v, f) & 0xff000000) | (checker(u, v, f) & 0xffffff); }),
                   keyed = make_texture(s, G3D_RGB565, 6, 6, [](float u, float v, int f) { return checker(u, v, f) == 0xff303848 ? 0xff00f8f8 : bricks(u, v, f); });
    const uint32_t c[4] = {0xffff4020, 0xc020ff40, 0x404060ff, 0x00ffff80};
    const unsigned tex = 1u << 27, local = 1u << 12 | 1u << 18 | 1u << 21 | 1u << 27, rev = 1u << 13, arev = 1u << 22, wr = 1u << 9 | 1u << 8;
    static const struct { unsigned cp, tm, fm, am, fz; } mode[] = {
        {1u << 8 | rev | 1u << 14 | 1u << 17 | arev | 1u << 23, 0, 0, 0, 0},             // interpolated: 0 * 0 + local
        {tex | 1 | 1 << 2, 0, 0, 0, 0},                                                  // the texture as it is
        {tex | 1 | 1 << 2 | 1 << 10 | rev | 1 << 19 | arev, 0, 0, 0, 0},                 // texture * interpolated
        {tex | 1 | 1 << 2 | 1 << 10 | rev, 0, 0, 1u << 4 | 1 << 8 | 5 << 12, 0},         // ... blended by the texture's alpha
        {tex | 1 | 1 << 9 | 4 << 10 | rev | 1 << 14, 0, 0, 0, 0},                        // decal: (texture - local) * its alpha + local
        {tex | 1 | 1 << 14, 0, 0, 0, 0},                                                 // texture + local
        {tex | 1 | 1 << 10 | rev, 0, 1 | 1 << 3, 0, 0},                                  // fog by the interpolated alpha
        {tex | 1 | 1 << 10 | rev, 0, 1, 0, 0},                                           // ... by the fog alpha
        {tex | 1 | 1 << 10 | rev, 0, 1 | 1 << 5, 0, 1 << 11},                            // a constant added, 2x2 dither
        {tex | 1, 0, 0, 0, 1 << 1},                                                      // colour key
        {tex | 1 | 1 << 2, 0, 0, 1 | 6 << 1 | 0x60u << 24, 0},                           // alpha test
        {tex | 1 | 1 << 2, 0, 0, 0, 1 << 13},                                            // alpha mask
        {tex | 1 | 1 << 7 | 1 << 10 | rev, 0, 0, 0, 0},                                  // the constant colour where the texture's alpha says so
        {tex | 1 | 1 << 10 | rev, 1u << 13 | 1u << 18 | 1u << 14 | 1u << 17 | 1u << 21 | 1u << 27, 0, 0, 0},     // local * (1 - local) in the texture unit first
        {tex | 1 | 1 << 16, 0, 0, 0, 0},                                                 // inverted
        {tex | 1 | 1 << 2, 1u << 20 | 1u << 29, 0, 1u << 4 | 4 << 8 | 4 << 12, 0},       // ... in the texture unit, added to the picture
        {2 | 2 << 2 | 1 << 9 | 3 << 10 | rev | 1 << 14, 0, 0, 0, 0},                     // interpolated to constant by alpha
        {tex | 1 | 1 << 10 | rev | 2 << 5 | 1 << 17 | 1 << 23, 0, 1 | 2 << 3 | 1 << 1, 0, 0},                    // darker with Z
        {tex | 1 | 1 << 10 | rev, 0, 1 | 1 << 3 | 1 << 2, 1u << 4 | 4 << 8 | 4 << 12, 0},                        // the second pass of fog
        {tex | 1 | 1 << 2 | 1 << 10 | rev, 0, 0, 1u << 4 | 2 << 8, 0},                   // times the picture
    };
    int n = 0;
    for (const auto &m : mode) {
        g3d_voodoo_regs v = {};
        v.fbzColorPath = m.cp; v.textureMode = m.tm & (3u << 20 | 1u << 29) && !(m.tm & 1u << 13) ? m.tm | local : m.tm ? m.tm : local;
        v.fogMode = m.fm; v.alphaMode = m.am; v.fbzMode = m.fz | wr; v.color0 = 0x80ff8000; v.color1 = 0x8020c0ff; v.fogColor = 0x908898; v.chromaKey = 0x00fbff;
        const float x = 8 + 126 * (n % 5), y = 8 + 118 * (n / 5);
        g3d_texture(s.o(), 0, n % 5 == 4 && n / 5 == 1 ? keyed : t, G3D_TEX_MODE(n == 9 ? G3D_RGB565 : G3D_ARGB4444, 6, 6) | (n == 9 ? 0 : G3D_LINEAR), 0);
        voodoo_state(s, g3d_voodoo_map(&v));
        panel(s, x, y, 118, 110, .5f, c, 2, 2);
        n++;
    }
}
// Random modes of the Voodoo and random state of what they use
inline void scene_vcomb_random(Scene &s, unsigned seed, int batches) {
    std::mt19937 rng(seed + 77777);
    auto r = [&](int n) { return (int)(rng() % n); };
    s.w = 128; s.h = 96; s.bpp = r(4) ? 16 : r(2) ? 32 : 15;
    vcomb_begin(s, rng());
    static const uint32_t few[6] = {0, 0xffffff, 0x00fffb, 0x7f8180, 0x80807f, 0xffff00};
    auto color = [&]() -> uint32_t { return r(3) ? rng() : few[r(6)] | (rng() & 0xff000000); };
    uint32_t tex[2] = {};
    for (int b = 0; b < batches; b++) {
        if (b % 8 == 0) for (auto &t : tex) {       // some colours come often, so that keys meet them
            t = s.alloc(g3d_texture_bytes(G3D_ARGB8888, 5, 5, 0), 64);
            for (int i = 0; i < (int)g3d_texture_bytes(G3D_ARGB8888, 5, 5, 0); i += 4) { uint32_t v = color(); memcpy(s.mem + t + i, &v, 4); }
        }
        for (int k = 0; k < 2; k++) {
            uint32_t mode = G3D_TEX_MODE(G3D_ARGB8888, 5, 5) | (r(2) ? G3D_LINEAR : 0);
            if (r(5) == 0) mode &= ~(1u << 24);
            g3d_texture(s.o(), k, tex[k], mode, 0);
        }
        const bool native = r(2);
        if (!native) {
            g3d_voodoo_regs v = {};
            v.fbzColorPath = (rng() & 0x3ffffff) | 1u << 27; v.textureMode = r(2) ? rng() & 0x3ffff000 : 1u << 18 | 1u << 27;
            v.fogMode = r(2) ? 0 : 1 | r(32) << 1; v.alphaMode = (r(2) ? 0 : 1 | (rng() & 0xff00000e)) | (r(2) ? 0 : 1 << 4 | (rng() & 0xff00));
            v.fbzMode = (rng() & 0x2902) | 1 << 9;
            v.color0 = color(); v.color1 = color(); v.fogColor = rng(); v.chromaKey = few[r(6)]; v.texture_id = r(16) == 0; v.tmuConfig = r(256); v.cpu_pixels = r(8) == 0;
            voodoo_state(s, g3d_voodoo_map(&v));
        } else {
            static const int src[] = {0, 1, 2, 3, 4, 5, 8, 9, 12, 13}, dst[] = {0, 4, 5, 8, 9, 12, 13};
            auto one = [&] { return (uint32_t)(src[r(10)] | r(2) << 4 | r(8) << 5); };
            auto in = [&] { uint32_t v = 0; for (int i = 0; i < 4; i++) v |= one() << (8 * i); return v; };
            auto out = [&](bool rgb) { int a = r(7), c = (a + 1 + r(6)) % 7, d; do d = r(7); while (d == a || d == c);
                return G3D_OUT(dst[a], dst[c], r(2) ? 12 : dst[d]) | (uint32_t)(r(3) ? 0 : r(16)) << 12 | (rgb && r(4) == 0 ? (uint32_t)r(4) << 16 : 0) | G3D_PLUS(one()); };
            for (int k = 0; k < 3; k++) g3d_stage(s.o(), k, in(), in(), out(true), out(false));
            auto fin = [&](int n) { static const int f[] = {0, 1, 2, 3, 4, 5, 8, 9, 12, 13, 14, 15}; return (uint32_t)(f[r(n)] | r(4) << 4); };
            g3d_reg(s.o(), G3D_FINAL0, G3D_IN(fin(12), fin(12), fin(12), fin(12)));
            g3d_reg(s.o(), G3D_FINAL1, fin(10) | fin(10) << 8 | fin(10) << 16 | (uint32_t)r(3) << 24 | (uint32_t)r(4) << 26);
            g3d_reg(s.o(), G3D_CONST0, color()); g3d_reg(s.o(), G3D_CONST1, color()); g3d_reg(s.o(), G3D_FOG, rng() & 0xffffff);
            g3d_reg(s.o(), G3D_KEY, few[r(6)] | (uint32_t)(r(4) | r(3) << 2 | r(3) << 4) << 24);
            g3d_reg(s.o(), G3D_BLEND, (r(2) ? 0 : G3D_BLENDING(r(10), r(10))) | r(8) << 1 | r(2) << 12 | 15 << 16);
        }
        // Some panels have the same colour in all corners
        for (int k = 0; k < 4; k++) {
            uint32_t c[4] = {color(), color(), color(), color()};
            if (r(2)) c[1] = c[2] = c[3] = c[0];
            panel(s, r(120), r(90), 4 + r(60), 4 + r(60), r(100) / 100.f, c, 1 + r(2), 1);
        }
    }
}
