// Scenes with triangles that have gradients, for g3d_scenes.h
#pragma once

// A triangle with gradients from what a vertex would have: x y z w, r g b a,
// sr sg sb f, s t q, s t q; the groups are taken from there.
inline void gradient_triangle(Scene &s, uint32_t groups, const float v[3][18]) {
    short p[3][2];
    double f[3][2];
    for (int k = 0; k < 3; k++) for (int i = 0; i < 2; i++) p[k][i] = (short)lrintf(v[k][i] * 16);
    if (groups & G3D_GRAD_RECT) { p[1][1] = p[0][1]; p[2][0] = p[0][0]; }
    for (int k = 0; k < 3; k++) for (int i = 0; i < 2; i++) f[k][i] = p[k][i] / 16.;
    double x1 = f[1][0] - f[0][0], y1 = f[1][1] - f[0][1], x2 = f[2][0] - f[0][0], y2 = f[2][1] - f[0][1], area = x1 * y2 - x2 * y1;
    if (area == 0) area = 1;
    g3d_gradients(s.o(), groups, p[0], p[1], p[2]);
    auto put = [&](int l, int n) {
        for (int k = 0; k < 3; k++) for (int i = l; i < l + n; i++) {
            double d1 = v[1][i] - v[0][i], d2 = v[2][i] - v[0][i];
            g3d_f(s.o(), k == 0 ? v[0][i] : k == 1 ? (float)((d1 * y2 - d2 * y1) / area) : (float)((d2 * x1 - d1 * x2) / area));
        }
    };
    put(2, 2);
    if (groups & G3D_GRAD_COLOR) put(4, 4);
    if (groups & G3D_GRAD_COLOR2) put(8, 4);
    if (groups & G3D_GRAD_TEX0) put(12, 3);
    if (groups & G3D_GRAD_TEX1) put(15, 3);
}

// The same triangles with vertices (left) and gradients (right), fog from
// the table on a floor, single pixels
inline void scene_gradients(Scene &s) {
    s.begin(0x10821082);
    uint32_t t = make_texture(s, G3D_RGB565, 8, 8, bricks);
    g3d_reg(s.o(), G3D_VS_PC, 480); g3d_reg(s.o(), G3D_RASTER, G3D_HIZ | G3D_NO_CLIP);
    g3d_texture(s.o(), 0, t, G3D_TEX_MODE(G3D_RGB565, 8, 8) | G3D_LINEAR | G3D_MIP_LINEAR | G3D_MAXLEVEL(6), 0);
    g3d_combine(s.o(), G3D_TEX_MODULATE, 0, 0, 0);
    g3d_reg(s.o(), G3D_VTX_FORMAT, G3D_FMT_W | G3D_FMT_COLOR | G3D_FMT_TEX0(2) | 7 << 16);
    for (int side = 0; side < 2; side++)
        for (int i = 0; i < 24; i++) {
            float v[3][18] = {};
            uint32_t color[3];
            for (int k = 0; k < 3; k++) {
                float a = i * .55f + k * 2.1f, r = k ? 90 : 12, x = 160 + r * cosf(a), y = 200 + 2 * r * sinf(a), w = .2f + .8f * (.5f + .5f * sinf(a));
                color[k] = 0xff000000 | (uint32_t)(127 + 127 * cosf(a)) << 16 | (uint32_t)(127 + 127 * sinf(a)) << 8 | (uint32_t)(255 * k / 2);
                float u[18] = {x + 320 * side, y, .1f + .035f * i, w, (color[k] >> 16 & 255) / 255.f, (color[k] >> 8 & 255) / 255.f,
                               (color[k] & 255) / 255.f, 1, 0, 0, 0, 0, x / 100 * w, y / 100 * w, w, 0, 0, 1};
                memcpy(v[k], u, sizeof u);
            }
            if (side) { gradient_triangle(s, G3D_GRAD_COLOR | G3D_GRAD_TEX0, v); continue; }
            g3d_draw_immediate(s.o(), G3D_LIST, 3);
            for (int k = 0; k < 3; k++) {
                for (int l = 0; l < 4; l++) g3d_f(s.o(), v[k][l]);
                // (coordinates without the division by w that gradients need)
                g3d_dw(s.o(), color[k]); g3d_f(s.o(), v[k][12] / v[k][3]); g3d_f(s.o(), v[k][13] / v[k][3]);
            }
        }
    unsigned short fog[64];
    for (int i = 0; i < 64; i++) {
        int a = std::min(255, i * 5), b = std::min(255, i * 5 + 5);
        fog[i] = (unsigned short)((b - a) * 4 << 8 | a);
    }
    g3d_fog_table(s.o(), fog);
    g3d_reg(s.o(), G3D_FOG, G3D_FOG_TABLE | 0xc0d0ff);
    g3d_final(s.o(), G3D_IN(G3D_FOGC | G3D_ALPHA, G3D_FOGC, G3D_SPARE0, 0), 0, 0, G3D_ONE, 1);
    float v[3][18] = {};
    for (int k = 0; k < 3; k++) {
        float x = k == 1 ? 600 : 40, y = k == 2 ? 470 : 400, w = k == 2 ? .9f : 1 / 64.f;
        float u[18] = {x, y, .05f, w, 1, 1, 1, 1, 0, 0, 0, 0, x / 16 * w, w * 3, w, 0, 0, 1};
        memcpy(v[k], u, sizeof u);
    }
    gradient_triangle(s, G3D_GRAD_RECT | G3D_GRAD_COLOR | G3D_GRAD_TEX0, v);
    g3d_reg(s.o(), G3D_FOG, 0);
    g3d_combine(s.o(), 0, 0, 0, 0); g3d_reg(s.o(), G3D_TEX0 + 1, 0);
    for (int y = 0; y < 32; y++) for (int x = 0; x < 64; x += 2) {
        g3d_u32 c[2];
        const unsigned short z[2] = {0x100, 0x100};
        for (int k = 0; k < 2; k++) c[k] = 0xff000000 | (uint32_t)(x + k) * 4 << 16 | (uint32_t)y * 8 << 8 | 64;
        g3d_pixels(s.o(), 10 + x, 10 + y, 2, c, z);
    }
}

// For scene_random: the Voodoo's depth and stipple; returns bits for RASTER
inline uint32_t random_depth(Scene &s, std::mt19937 &rng) {
    auto r = [&](int n) { return (int)(rng() % n); };
    g3d_reg(s.o(), G3D_ZMODE, (r(5) ? 1 : 0) | r(8) << 1 | (r(4) ? 16 : 0) | (r(8) ? G3D_Z16 : 0) | (r(2) ? G3D_ZFLOAT : 0) | (r(3) ? 0 : G3D_ZBIAS) |
                              (r(4) ? 0 : G3D_ZCONST));
    g3d_reg(s.o(), G3D_ZOFFSET, r(2) ? rng() : (rng() & 0xffff) << 16 | ((r(400) - 200) & 0xffff));
    g3d_reg(s.o(), G3D_STIPPLE, r(2) ? rng() : 0x55aa55aa);
    if (r(3) == 0) g3d_reg(s.o(), G3D_BLEND, (r(2) ? 0 : G3D_BLENDING(r(10), r(10))) | 15 << 16 | 2);   // late, with nothing killed
    return r(3) ? 0 : G3D_STIPPLED;
}
inline void random_fog(Scene &s, std::mt19937 &rng) {
    if (rng() % 4 == 0) {
        unsigned short fog[64];
        for (auto &f : fog) f = (unsigned short)rng();
        g3d_fog_table(s.o(), fog);
    }
    if (rng() % 2) g3d_reg(s.o(), G3D_FOG, (rng() & 0xffffff) | G3D_FOG_TABLE);
}
// Triangles with gradients, rectangles and pixels
inline void random_gradients(Scene &s, std::mt19937 &rng, int per, float cx, float cy, float span) {
    auto r = [&](int n) { return (int)(rng() % n); };
    auto rf = [&](float a, float b) { return a + (b - a) * (rng() & 0xffff) / 65535.f; };
    auto rich = [&]() { return r(30) == 0 ? rf(-4, 4) : r(6) == 0 ? rf(-.3f, 1.3f) : rf(0, 1); };
    for (int i = r(3) ? r(per) : r(4); i > 0; i--) {
        if (r(20) == 0) g3d_reg(s.o(), G3D_CONST0, rng());
        if (r(12) == 0) { cx = rf(0, s.w); cy = rf(0, s.h); }
        float x = cx + rf(-span, span), y = cy + rf(-span, span);
        float t[3][18], scale = r(3) ? 1 : 6, size = r(2) ? span : 6;
        for (auto &q : t) {
            q[0] = x + rf(-size, size); q[1] = y + rf(-size, size);
            q[2] = rich(); q[3] = r(5) ? rf(.02f, 1) : rf(0, 1.5f) * rf(0, 1) * rf(0, .1f);
            for (int l = 4; l < 12; l++) q[l] = rich();
            for (int l = 12; l < 18; l++) q[l] = l % 3 == 2 ? rf(.02f, 1) * (r(20) ? 1 : -1) : rf(-scale, scale) * (r(5) ? 1 : 100);
        }
        if (r(20) == 0) { t[1][2] = t[2][2] = t[0][2]; for (int l = 12; l < 18; l++) t[2][l] = t[0][l]; }
        gradient_triangle(s, G3D_GRAD_COLOR | G3D_GRAD_COLOR2 | G3D_GRAD_TEX0 | G3D_GRAD_TEX1 | (r(4) ? 0 : G3D_GRAD_RECT), t);
    }
    if (r(3) == 0) {                            // with only what the state needs, and pixels
        uint32_t g = r(4);
        for (int k = 0; k < 2; k++) if (!(g >> k & 1)) g3d_reg(s.o(), G3D_TEX0 + 4 * k + 1, 0);
        g3d_stage(s.o(), 0, G3D_IN(g ? 8 + r(2) : G3D_PRIMARY, r(2) ? G3D_FOGC : G3D_ONE, G3D_C0, g ? 8 + r(2) : G3D_ONE), G3D_IN(g ? 0x18 + r(2) : 0x14, G3D_ONE, 0, 0), 0xc00, 0xc00);
        const bool primary = !g || r(2), table = !g || r(2);
        if (primary) g |= G3D_GRAD_COLOR;
        if (!table) g |= G3D_GRAD_COLOR2;
        g3d_reg(s.o(), G3D_FOG, (rng() & 0xffffff) | (table ? G3D_FOG_TABLE : 0));
        g3d_final(s.o(), G3D_IN(G3D_FOGC | G3D_ALPHA, G3D_FOGC, G3D_SPARE0, primary ? G3D_PRIMARY : 0), 0, 0, 0x1c, 1);
        for (int i = r(20); i > 0; i--) {
            float t[3][18];
            for (auto &q : t) for (int l = 0; l < 18; l++) q[l] = l < 2 ? rf(0, s.h) : rf(.02f, 1);
            if (r(4) == 0) gradient_triangle(s, g, t);
            if (g & (G3D_GRAD_TEX0 | G3D_GRAD_TEX1 | G3D_GRAD_COLOR2)) continue;        // which pixels do not have
            const g3d_u32 c[2] = {(g3d_u32)rng(), (g3d_u32)rng()};
            const unsigned short z[2] = {(unsigned short)rng(), (unsigned short)rng()};
            int px = t[0][0], py = t[0][1], kinds = r(4);
            for (int k = r(6); k >= 0; k--, px += 2) g3d_pixels(s.o(), px, py, 1 + r(2), kinds & 1 ? c : nullptr, kinds & 2 ? z : nullptr);
        }
    }
}
