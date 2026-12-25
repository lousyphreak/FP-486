// What g3d_perf measures and the board repeats (g3d_record.cpp): each has a
// part that sets up and one whose time counts.
#pragma once
#include "g3d_model.h"
#include "g3d_scenes.h"
using g3d::u32;
typedef std::function<void(Scene &)> Draw;
struct Bench { const char *name; int bpp; Draw setup, draw; };

static void quad(Scene &s, float z, float scale, u32 color, float shift = 0) {
    g3d_draw_immediate(s.o(), G3D_STRIP, 4);
    for (int k = 0; k < 4; k++) {
        float x = k & 1 ? s.w : 0, y = k & 2 ? s.h : 0;
        g3d_f(s.o(), x); g3d_f(s.o(), y); g3d_f(s.o(), z); g3d_f(s.o(), 1); g3d_dw(s.o(), color);
        for (int t = 0; t < 2; t++) { g3d_f(s.o(), (x + shift) * scale / 256); g3d_f(s.o(), y * scale / 256); }
    }
}
static void screen(Scene &s, u32 zmode, u32 blend) {
    s.begin();
    g3d_reg(s.o(), G3D_VS_PC, 480);
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP);
    u32 f = G3D_FMT_W | G3D_FMT_COLOR | G3D_FMT_TEX0(2) | G3D_FMT_TEX1(2);
    g3d_reg(s.o(), G3D_VTX_FORMAT, f | g3d_vtx_dwords(f) << 16);
    g3d_reg(s.o(), G3D_ZMODE, zmode);
    g3d_reg(s.o(), G3D_BLEND, G3D_WRITE_ALL | blend);
}
static u32 tex(Scene &s, int fmt, int lw = 8) { return make_texture(s, fmt, lw, lw, bricks); }
static void texture(Scene &s, int unit, int fmt, u32 mip) {
    g3d_texture(s.o(), unit, tex(s, fmt), G3D_TEX_MODE(fmt, 8, 8) | G3D_LINEAR | mip | G3D_MAXLEVEL(6), 0);
}
static const u32 ZW = 1 | G3D_LESS << 1 | 16;

// A grid in front of the camera whose triangles have `size` pixels
static Mesh wall(Scene &s, int nu, int nv, u32 format) {
    return grid_mesh(s, nu, nv, format, [](float u, float v, float *p, float *n, float *t) {
        p[0] = (u - .5f) * 6.6f; p[1] = (.5f - v) * 5; p[2] = .3f * sinf(u * 20) * sinf(v * 17); n[0] = n[1] = 0; n[2] = 1; t[0] = u * 4; t[1] = v * 4; });
}
static void geometry(Scene &s, int lights, bool specular, u32 raster) {
    s.begin();
    g3d_ff f = {}; f.lights = lights; f.specular = specular; f.texture0 = 1; f.fog = 1;
    g3d_fixed_function(s.o(), &f, 0); g3d_reg(s.o(), G3D_VS_PC, 0);
    for (int i = 0; i < lights; i++) light(s, i, .5f + i, .8f, .6f, true, 0xd0a080);
    g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | raster);
    texture(s, 0, G3D_RGB565, G3D_MIP_NEAREST);
    g3d_combine(s.o(), G3D_TEX_MODULATE, 0, specular, 0);
    Camera c; c.set(s, 0, 0, 5);
}

static void gradient_grid(Scene &s, u32 groups) {
    for (int y = 0; y < 400; y += 5) for (int x = 0; x < 600; x += 5) for (int half = 0; half < 2; half++) {
        const float p[3][2] = {{half ? 5.f : 0.f, 0}, {5.f * !half, 5.f * half}, {0, 5}};
        float v[3][18];
        for (int k = 0; k < 3; k++) {
            float px = x + p[k][0], py = y + p[k][1], w = .3f + py / 1000;
            const float u[18] = {px, py, .3f + py / 2000, w, px / 640, py / 480, .5f, 1, 0, 0, 0, 0, px / 256 * w, py / 256 * w, w, 0, 0, 1};
            memcpy(v[k], u, sizeof u);
        }
        gradient_triangle(s, groups, v);
    }
}

static Mesh m, m2;
static Camera cam;
static u32 t0, t1;
static std::vector<Bench> benchmarks() {
    auto layers = [](int n, float z0, float dz, float scale) { return [=](Scene &s) { for (int i = 0; i < n; i++) quad(s, z0 + i * dz, scale, 0x80c0a080, 13 * i); }; };
    const u32 NT = G3D_FMT_NORMAL | G3D_FMT_TEX0(2);
    std::vector<Bench> b = {
        {"clear", 16, [](Scene &s) { s.begin(); }, [](Scene &s) { for (int i = 0; i < 4; i++) g3d_clear(s.o(), 1, 2, 0, 0, s.w, s.h); }},
        {"flat", 16, [](Scene &s) { screen(s, 0, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, layers(6, .5f, 0, 1)},
        {"flat32", 32, [](Scene &s) { screen(s, 0, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, layers(4, .5f, 0, 1)},
        {"flat z pass", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, layers(6, .9f, -.1f, 1)},
        {"flat z fail", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), 0, 0, 0, 0); quad(s, .1f, 1, 0); }, layers(12, .5f, .01f, 1)},
        {"depth only", 16, [](Scene &s) { screen(s, ZW, 0); g3d_reg(s.o(), G3D_BLEND, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, layers(6, .9f, -.1f, 1)},
        {"tex", 16, [](Scene &s) { screen(s, 0, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_RGB565, G3D_MIP_NEAREST); }, layers(6, .5f, 0, .9f)},
        {"tex z", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_RGB565, G3D_MIP_NEAREST); }, layers(6, .9f, -.1f, .9f)},
        {"dxt z", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_DXT1, G3D_MIP_NEAREST); }, layers(6, .9f, -.1f, .9f)},
        {"trilinear z", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_RGB565, G3D_MIP_LINEAR); }, layers(4, .9f, -.1f, 1.4f)},
        {"dual z", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, G3D_TEX_MODULATE2, 0, 0); texture(s, 0, G3D_RGB565, G3D_MIP_NEAREST); texture(s, 1, G3D_L8, G3D_MIP_NEAREST); }, layers(6, .9f, -.1f, .9f)},
        {"blend", 16, [](Scene &s) { screen(s, 0, G3D_BLENDING(G3D_BLEND_SRCA, G3D_BLEND_INV_SRCA)); g3d_combine(s.o(), 0, 0, 0, 0); }, layers(6, .5f, 0, 1)},
        {"blend tex z", 16, [](Scene &s) { screen(s, 1 | G3D_LESS << 1, G3D_BLENDING(G3D_BLEND_SRCA, G3D_BLEND_INV_SRCA)); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_ARGB4444, G3D_MIP_NEAREST); }, layers(6, .5f, 0, .9f)},
        {"dual z 32", 32, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, G3D_TEX_MODULATE2, 0, 0); texture(s, 0, G3D_ARGB8888, G3D_MIP_NEAREST); texture(s, 1, G3D_L8, G3D_MIP_NEAREST); }, layers(4, .9f, -.1f, .9f)},
        {"culled", 16, [](Scene &s) { geometry(s, 0, false, G3D_CULL_CCW); m = wall(s, 160, 120, NT); draw_mesh(s, {m.vertices, m.indices, 6, 0, m.format}); }, [](Scene &s) { draw_mesh(s, m); }},
        {"tiny", 16, [](Scene &s) { geometry(s, 0, false, G3D_CULL_CW); m = wall(s, 200, 160, NT); }, [](Scene &s) { draw_mesh(s, m); }},
        {"tiny lit", 16, [](Scene &s) { geometry(s, 1, false, G3D_CULL_CW); m = wall(s, 200, 160, NT); }, [](Scene &s) { draw_mesh(s, m); }},
        {"tiny 2 spec", 16, [](Scene &s) { geometry(s, 2, true, G3D_CULL_CW); m = wall(s, 120, 90, NT); }, [](Scene &s) { draw_mesh(s, m); }},
        {"50 pixels", 16, [](Scene &s) { geometry(s, 1, false, G3D_CULL_CW); m = wall(s, 80, 77, NT); }, [](Scene &s) { draw_mesh(s, m); }},
        {"game", 16, [](Scene &s) {
            scene_textured(s);
            m = grid_mesh(s, 24, 24, G3D_FMT_NORMAL | G3D_FMT_TEX0(2) | G3D_FMT_TEX1(2), [](float u, float v, float *p, float *n, float *t) {
                p[0] = (u - .5f) * 80; p[1] = -1.5f; p[2] = (v - .5f) * -80; n[0] = n[2] = 0; n[1] = 1; t[0] = u * 40; t[1] = v * 40; });
            m2 = torus(s, 32, 24, 1.4f, .6f, G3D_FMT_NORMAL | G3D_FMT_TEX0(2) | G3D_FMT_TEX1(2));
            g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_CULL_CW);
        }, [](Scene &s) {
            g3d_clear(s.o(), 1, 2, 0, 0, s.w, s.h);
            for (int i = 0; i < 12; i++) { cam.set(s, .3f + i, .25f + .1f * i, 4 + 1.5f * i, (i % 5 - 2) * 1.6f, (i % 3 - 1) * 1.1f); draw_mesh(s, m2); }
            cam.set(s, .3f, .25f, 5); draw_mesh(s, m);
        }},
        // Small objects, each with its matrices and one of two textures
        {"objects", 16, [](Scene &s) {
            geometry(s, 1, false, G3D_CULL_CW); m = torus(s, 8, 6, 1.4f, .6f, NT); t0 = tex(s, G3D_RGB565); t1 = tex(s, G3D_L8);
        }, [](Scene &s) {
            for (int i = 0; i < 300; i++) {
                g3d_texture(s.o(), 0, i & 1 ? t0 : t1, G3D_TEX_MODE(i & 1 ? G3D_RGB565 : G3D_L8, 8, 8) | G3D_LINEAR | G3D_MIP_NEAREST | G3D_MAXLEVEL(6), 0);
                cam.set(s, .3f + i, .25f + .1f * i, 30, (i % 20 - 9.5f) * 1.7f, (i / 20 - 7) * 1.8f); draw_mesh(s, m);
            }
        }},
        {"boxes", 16, [](Scene &s) { geometry(s, 1, false, 0); m = wall(s, 2, 3, NT); }, [](Scene &s) {
            for (int i = 0; i < 600; i++) { cam.set(s, .3f + .01f * i, .25f, 120, (i % 30 - 14.5f) * 4, (i / 30 - 9.5f) * 4); draw_mesh(s, m); }
        }},
        // Triangles of 12.5 pixels with gradients: 22 dwords with colours, 31 with a texture as well
        {"gradients", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, [](Scene &s) { gradient_grid(s, G3D_GRAD_COLOR); }},
        {"gradients tex", 16, [](Scene &s) { screen(s, ZW, 0); g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0); texture(s, 0, G3D_RGB565, G3D_MIP_NEAREST); },
            [](Scene &s) { gradient_grid(s, G3D_GRAD_COLOR | G3D_GRAD_TEX0); }},
        // A picture from the processor, two pixels at a time
        {"pixels", 16, [](Scene &s) { screen(s, 0, 0); g3d_combine(s.o(), 0, 0, 0, 0); }, [](Scene &s) {
            for (int y = 0; y < 100; y++) for (int x = 0; x < s.w; x += 2) { const u32 c[2] = {(u32)(x * 257 ^ y << 16), (u32)x * 1023}; g3d_pixels(s.o(), x, y, 2, c, nullptr); }
        }},
        // Every triangle crosses the near plane or leaves the guard band
        {"clipped", 16, [](Scene &s) { geometry(s, 1, false, 0); m = wall(s, 16, 16, NT); }, [](Scene &s) {
            for (int i = 0; i < 4; i++) { cam.set(s, 1.5708f, .02f * i, .1f); draw_mesh(s, m); }
        }},
    };
    return b;
}
