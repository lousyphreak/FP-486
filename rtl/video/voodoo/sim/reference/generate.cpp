// The hand-written traces: small pictures, each about one part of the chip.
//   generate directory [name...]
// The registers' bits are those of the SST-1 specification.
#include "trace.h"
#include <cmath>
#include <cstring>
#include <functional>
#include <map>

enum : uint32_t {                          // registers
    vertexAx = 0x008, startR = 0x020, startG = 0x024, startB = 0x028, startZ = 0x02c, startA = 0x030, startS = 0x034, startT = 0x038, startW = 0x03c,
    triangleCMD = 0x080, ftriangleCMD = 0x100, FLOAT = 0x080,
    fbzColorPath = 0x104, fogMode = 0x108, alphaMode = 0x10c, fbzMode = 0x110, lfbMode = 0x114, clipLeftRight = 0x118, clipLowYHighY = 0x11c,
    nopCMD = 0x120, fastfillCMD = 0x124, swapbufferCMD = 0x128, fogColor = 0x12c, zaColor = 0x130, chromaKey = 0x134, stipple = 0x140,
    color0 = 0x144, color1 = 0x148, fbiPixelsIn = 0x14c, fogTable = 0x160,
    fbiInit4 = 0x200, backPorch = 0x208, videoDimensions = 0x20c, fbiInit0 = 0x210, fbiInit1 = 0x214, fbiInit2 = 0x218, fbiInit3 = 0x21c,
    hSync = 0x220, vSync = 0x224, clutData = 0x228,
    textureMode = 0x300, tLOD = 0x304, tDetail = 0x308, texBaseAddr = 0x30c, trexInit0 = 0x31c, trexInit1 = 0x320, nccTable = 0x324
};
enum : uint32_t { FBI = 1 << 10, TMU0 = 2 << 10, TMU1 = 4 << 10, LFB = 0x400000, TEXTURE = 0x800000 };
// fbzMode
enum : uint32_t {
    CLIP = 1, CHROMA = 2, STIPPLE = 4, WBUFFER = 8, DEPTH = 16, LESS = 1 << 5, EQUAL = 2 << 5, LEQUAL = 3 << 5, ALWAYS = 7 << 5, DITHER = 0x100, RGB = 0x200,
    ZWRITE = 0x400, DITHER2 = 0x800, PATTERN = 0x1000, ALPHAMASK = 0x2000, BACK = 0x4000, BIAS = 0x10000, BOTTOM = 0x20000, SUBTRACT = 0x80000, CONSTANT = 0x100000
};
// fbzColorPath: the texture alone, the interpolated colour alone; the start values are at the vertex, not at a pixel's centre
enum : uint32_t { ITERATED = 0, TEXTURED = 1 | 1 << 2 | 1 << 27, ADJUST = 1 << 26 };
// textureMode: this unit's texture alone
enum : uint32_t { LOCAL = 1 << 12 | 1 << 18 | 1 << 21 | 1 << 27, PERSPECTIVE = 1, BILINEAR = 6, CLAMP_S = 0x40, CLAMP_T = 0x80, FORMAT = 1 << 8 };
enum { RGB332, YIQ422, A8, I8, AI44, P8, ARGB8332 = 8, AYIQ8422, RGB565, ARGB1555, ARGB4444, AI88, AP88 };

struct Vertex { double x, y, r = 255, g = 255, b = 255, a = 255, z = 0, w = 1, s = 0, t = 0; };  // w is 1/w, s and t in 256ths of the longer side

struct Gen {
    Trace trace;
    int width, height, checks = 0;
    uint64_t seed = 88172645463325252ull;
    bool fixed = false, remap = false;     // triangles through the fixed point registers, through the remapped ones
    uint32_t chip = 0;                     // for textures: 0 all units
    std::map<int, uint32_t> bases;

    uint32_t random() {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        return uint32_t(seed >> 16);
    }
    int below(int n) { return random() % n; }
    double between(double a, double b) { return a + (b - a) * (random() & 0xffffff) / 16777216.0; }

    void w(uint32_t reg, uint32_t data) { trace.push_back({WRITE32, reg, data}); }
    void f(uint32_t reg, double value) {
        float v = float(value);
        uint32_t u;
        memcpy(&u, &v, 4);
        w(reg, u);
    }
    void read(uint32_t address) { trace.push_back({READ32, address, 0}); }
    void read16(uint32_t address) { trace.push_back({READ16, address, 0}); }
    void retrace() { trace.push_back({RETRACE, 0, 0}); }
    void check(int buffer) { trace.push_back({CHECK, uint32_t(buffer), uint32_t(checks++)}); }

    explicit Gen(int w_ = 256, int h_ = 192, bool triple = false) : width(w_), height(h_) {
        trace.push_back({CONFIG, 0x40, 3});              // writes to fbiInit, and the FIFO
        uint32_t pages = (width * height * 2 + 4095) / 4096;
        w(fbiInit0, 0x411);
        w(fbiInit1, 0x00201002 | (width / 64) << 4 | 1 << 13);
        w(fbiInit2, 0x80000040 | pages << 11 | (triple ? 0x10 : 0));
        w(fbiInit3, 0x001e4000 | (height - 1) << 22);
        w(fbiInit4, 1);
        w(backPorch, 0x00200020);
        w(videoDimensions, height << 16 | (width - 1));
        w(hSync, 100 << 16 | 60 + width);
        w(vSync, (height + 30) << 16 | 3);
        for (int i = 0; i <= 32; i++) {
            int v = i == 32 ? 255 : i * 8;
            w(clutData, i << 24 | v << 16 | v << 8 | v);
        }
        for (uint32_t reg : {fbzColorPath, fogMode, alphaMode, lfbMode, fogColor, zaColor, chromaKey, stipple, color0, color1}) w(reg, 0);
        for (uint32_t reg : {textureMode, tLOD, tDetail, texBaseAddr}) w(reg, reg == textureMode ? LOCAL : 0);
        for (int i = 0; i < 32; i++) w(fogTable + i * 4, 0);
        clip(0, 0, width, height);
        w(fbzMode, RGB | ZWRITE | BACK);
        clear(0, 0xffff);
    }
    void clip(int x0, int y0, int x1, int y1) {
        w(clipLeftRight, x0 << 16 | x1);
        w(clipLowYHighY, y0 << 16 | y1);
    }
    // colour and depth of the clip rectangle, by the masks set
    void clear(uint32_t colour, uint32_t depth) {
        w(color1, colour);
        w(zaColor, depth);
        w(fastfillCMD, 0);
    }
    void swap(uint32_t how = 0) { w(swapbufferCMD, how); }

    // What Glide does: the vertices from top to bottom, gradients from the area
    void triangle(Vertex a, Vertex b, Vertex c, bool subpixel = true) {
        for (Vertex *v : {&a, &b, &c}) { v->x = std::floor(v->x * 16) / 16; v->y = std::floor(v->y * 16) / 16; }
        if (b.y < a.y) std::swap(a, b);
        if (c.y < b.y) std::swap(b, c);
        if (b.y < a.y) std::swap(a, b);
        double dxAB = a.x - b.x, dxBC = b.x - c.x, dyAB = a.y - b.y, dyBC = b.y - c.y, area = dxAB * dyBC - dxBC * dyAB;
        if (area == 0) return;
        uint32_t base = remap ? 0x200000 : 0;
        // The remapped registers are startR, dRdX, dRdY, startG... in a row
        auto reg = [&](int parameter, int kind) { return base + (remap ? 0x20 + (parameter * 3 + kind) * 4 : 0x20 + (parameter + kind * 8) * 4); };
        double corners[6] = {a.x, a.y, b.x, b.y, c.x, c.y};
        for (int i = 0; i < 6; i++) {
            if (fixed) w(base + vertexAx + i * 4, uint32_t(int32_t(corners[i] * 16)) & 0xffff);
            else f(base + vertexAx + FLOAT + i * 4, corners[i]);
        }
        auto put = [&](int parameter, double pa, double pb, double pc, double scale) {
            double dAB = pa - pb, dBC = pb - pc, value[3] = {pa, (dAB * dyBC - dBC * dyAB) / area, (dBC * dxAB - dAB * dxBC) / area};
            for (int kind = 0; kind < 3; kind++) {
                if (fixed) w(reg(parameter, kind), uint32_t(int32_t(std::llround(value[kind] * scale))));
                else f(reg(parameter, kind) + FLOAT, value[kind]);
            }
        };
        put(0, a.r, b.r, c.r, 4096);
        put(1, a.g, b.g, c.g, 4096);
        put(2, a.b, b.b, c.b, 4096);
        put(3, a.z, b.z, c.z, 4096);
        put(4, a.a, b.a, c.a, 4096);
        put(5, a.s * a.w, b.s * b.w, c.s * c.w, 1 << 18);
        put(6, a.t * a.w, b.t * b.w, c.t * c.w, 1 << 18);
        put(7, a.w, b.w, c.w, 1 << 30);
        if (fixed) w(base + triangleCMD, area < 0 ? 0x80000000 : 0);
        else f(base + ftriangleCMD, area);
    }
    void quad(const Vertex &a, const Vertex &b, const Vertex &c, const Vertex &d) {
        triangle(a, b, c);
        triangle(a, c, d);
    }
    // An upright rectangle; `at` gives the attributes of a corner u, v (0 or 1)
    void box(double x0, double y0, double x1, double y1, const std::function<void(Vertex &, double, double)> &at) {
        Vertex v[4];
        for (int i = 0; i < 4; i++) {
            double u = i == 1 || i == 2, t = i >= 2;
            v[i].x = u ? x1 : x0;
            v[i].y = t ? y1 : y0;
            at(v[i], u, t);
        }
        quad(v[0], v[1], v[2], v[3]);
    }
    // Calls draw for each field of a table, with the field's rectangle
    void table(int columns, int rows, const std::function<void(int, double, double, double, double)> &draw) {
        double dx = double(width) / columns, dy = double(height) / rows;
        for (int i = 0; i < columns * rows; i++) {
            double x = i % columns * dx, y = i / columns * dy;
            draw(i, x + 1, y + 1, x + dx - 1, y + dy - 1);
        }
    }

    // A texture: `texel` gives the bits of x, y of a level. `aspect` is log2 of width over height.
    void texture(uint32_t address, int format, int aspect, int first, int last, const std::function<uint32_t(int, int, int)> &texel,
                 uint32_t mode = 0, uint32_t lod = 0) {
        uint32_t shape = (aspect >= 0 ? 1 << 20 : 0) | uint32_t(std::abs(aspect)) << 21;
        w(chip + textureMode, LOCAL | format * FORMAT | mode);
        w(chip + tLOD, shape | lod | first * 4 | last * 4 << 6);
        w(chip + texBaseAddr, address >> 3);
        uint32_t unit = chip == TMU1 ? 0x200000 : 0;
        for (int level = first; level <= last; level++) {
            if ((lod >> 19 & 1) && (level & 1) != int(lod >> 18 & 1)) continue;
            int width = std::max(1, (aspect >= 0 ? 256 : 256 >> -aspect) >> level), height = std::max(1, (aspect >= 0 ? 256 >> aspect : 256) >> level);
            for (int y = 0; y < height; y++) {
                if (format >= 8)
                    for (int x = 0; x < width; x += 2)
                        w(TEXTURE | unit | level << 17 | y << 9 | x << 1, (texel(level, x, y) & 0xffff) | (width > 1 ? texel(level, x + 1, y) << 16 : 0));
                else
                    for (int x = 0; x < width; x += 4) {
                        uint32_t data = 0;
                        for (int i = 0; i < 4 && x + i < width; i++) data |= (texel(level, x + i, y) & 0xff) << (i * 8);
                        w(TEXTURE | unit | level << 17 | y << 9 | x << ((mode >> 31) ? 0 : 1), data);
                    }
            }
        }
    }
    void palette() {
        for (int i = 0; i < 256; i++) w(chip + nccTable + 16 + (i & 7) * 4, 0x80000000 | uint32_t(i >> 1) << 24 | (i * 7 & 255) << 16 | (255 - i) << 8 | (i ^ i >> 1));
    }
    void ncc(int table, int turn) {
        uint32_t at = chip + nccTable + table * 48;
        for (int i = 0; i < 4; i++) {
            uint32_t y = 0;
            for (int j = 0; j < 4; j++) y |= uint32_t((i * 4 + j) * 17) << (j * 8);
            w(at + i * 4, y);
        }
        for (int i = 0; i < 8; i++) {
            int r = ((i + turn) % 4 - 2) * 40, g = (i % 4 - 1) * -25, b = ((i / 2) % 3 - 1) * 60;
            w(at + 16 + i * 4, (r & 0x1ff) << 18 | (g & 0x1ff) << 9 | (b & 0x1ff));
        }
    }
};

// A pattern that shows place, level and direction
static uint32_t pattern(int format, int level, int x, int y, int width) {
    int size = std::max(1, width), u = x * 256 / size & 255, v = y * 256 / size & 255;
    int light = ((u >> 5 ^ v >> 5) & 1) ? 255 : 128;
    int r = u * light >> 8, g = v * light >> 8, b = (level * 60 + (u < 32 && v < 32 ? 200 : 0)) & 255, a = (u + v) >> 1;
    switch (format) {
        case RGB332: return (r >> 5) << 5 | (g >> 5) << 2 | b >> 6;
        case YIQ422: return (r >> 4) << 4 | (g >> 6) << 2 | b >> 6;
        case A8: case I8: return (r + g) >> 1;
        case AI44: return (a >> 4) << 4 | g >> 4;
        case P8: return (u >> 1) + (v >> 1);
        case ARGB8332: return a << 8 | pattern(RGB332, level, x, y, width);
        case AYIQ8422: return a << 8 | pattern(YIQ422, level, x, y, width);
        case RGB565: return (r >> 3) << 11 | (g >> 2) << 5 | b >> 3;
        case ARGB1555: return (a >> 7) << 15 | (r >> 3) << 10 | (g >> 3) << 5 | b >> 3;
        case ARGB4444: return (a >> 4) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | b >> 4;
        case AI88: return a << 8 | r;
        case AP88: return a << 8 | pattern(P8, level, x, y, width);
    }
    return 0;
}
static auto shown(int format, int aspect = 0) {
    return [=](int level, int x, int y) { return pattern(format, level, x, y, 256 >> level); };
}
static void rainbow(Vertex &v, double u, double t) {
    v.r = 255 * u;
    v.g = 255 * t;
    v.b = 255 * (1 - u);
    v.a = 255 * (u + t) / 2;
}

static std::map<std::string, std::function<Trace()>> traces = {
{"flat", [] {
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.table(8, 6, [&](int i, double x0, double y0, double x1, double y1) {
        double r = g.below(256), gr = g.below(256), b = g.below(256);
        g.box(x0, y0, x1, y1, [&](Vertex &v, double, double) { v.r = r; v.g = gr; v.b = b; });
    });
    g.check(1);
    // The same colour from the constant registers
    g.table(8, 6, [&](int i, double x0, double y0, double x1, double y1) {
        g.w(color1, g.random());
        g.w(color0, g.random());
        g.w(fbzColorPath, i & 1 ? 2 : 1 << 8 | 1 << 4 | 1 << 14);          // colour 1; zero + local colour 0
        g.box(x0, y0, x1, y1, rainbow);
    });
    g.check(1);
    return g.trace;
}},
{"gouraud", [] {
    Gen g;
    for (uint32_t mode : {0u, uint32_t(DITHER), uint32_t(DITHER | DITHER2)}) {
        g.w(fbzMode, RGB | BACK | mode);
        g.w(fbzColorPath, ADJUST);
        g.clear(0, 0);
        g.box(8, 8, 120, 88, rainbow);
        g.triangle({130, 10, 255, 0, 0}, {250, 40, 0, 255, 0}, {160, 90, 0, 0, 255});
        g.box(8, 100, 248, 120, [](Vertex &v, double u, double) { v.r = v.g = v.b = 255 * u; });
        g.box(8, 124, 248, 184, [](Vertex &v, double u, double t) { v.r = 300 * u - 20; v.g = 300 * t - 20; v.b = 128; });     // over both ends
        g.check(1);
    }
    return g.trace;
}},
{"edges", [] {                             // many triangles that share edges, thin ones, tiny ones
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, ADJUST);
    for (int turn = 0; turn < 3; turn++) {
        g.w(alphaMode, turn == 2 ? 0x10 | 4 << 8 | 4 << 12 : 0);           // added: pixels drawn twice show
        g.clear(0, 0);
        if (turn == 1) {
            for (int i = 0; i < 600; i++) {
                double x = g.between(4, 250), y = g.between(4, 186), r = i % 3 ? 3 : 40;
                g.triangle({x, y, double(g.below(256)), 100, 200}, {x + g.between(-r, r), y + g.between(-r, r), 0, 255, 100},
                           {x + g.between(-1, 1), y + g.between(-r, r), 255, 255, 0});
            }
        } else {
            const int n = 12, m = 9;
            Vertex v[n + 1][m + 1];
            for (int x = 0; x <= n; x++)
                for (int y = 0; y <= m; y++) {
                    v[x][y].x = 8 + x * 20 + (x % n ? g.between(-5, 5) : 0);
                    v[x][y].y = 8 + y * 19 + (y % m ? g.between(-5, 5) : 0);
                    v[x][y].r = g.below(120);
                    v[x][y].g = g.below(120);
                    v[x][y].b = g.below(120);
                }
            for (int x = 0; x < n; x++)
                for (int y = 0; y < m; y++) g.quad(v[x][y], v[x + 1][y], v[x + 1][y + 1], v[x][y + 1]);
        }
        g.check(1);
    }
    return g.trace;
}},
{"registers", [] {                         // the same triangles through the four sets of registers
    Gen g;
    g.w(fbzMode, RGB | ZWRITE | DEPTH | LESS | BACK);
    g.texture(0, RGB565, 0, 0, 8, shown(RGB565), BILINEAR | PERSPECTIVE);
    for (int set = 0; set < 4; set++) {
        g.seed = 12345678901ull;
        g.fixed = set & 1;
        g.remap = set & 2;
        g.w(fbiInit3, 0x001e4000 | 191 << 22 | (set >> 1));
        g.clear(0x101010, 0xffff);
        for (int i = 0; i < 40; i++) {
            g.w(fbzColorPath, (i & 1 ? TEXTURED : ITERATED) | (i & 2 ? ADJUST : 0));
            Vertex v[3];
            for (Vertex &p : v) {
                p = {g.between(4, 250), g.between(4, 186), g.between(0, 255), g.between(0, 255), g.between(0, 255), 255, g.between(0, 65000), g.between(0.2, 1),
                     g.between(0, 256), g.between(0, 256)};
            }
            g.triangle(v[0], v[1], v[2]);
        }
        g.check(1);
        g.check(2);
    }
    return g.trace;
}},
{"formats", [] {                           // every texture format, point sampled and filtered
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.palette();
    g.ncc(0, 0);
    g.ncc(1, 2);
    std::vector<int> formats = {RGB332, YIQ422, A8, I8, AI44, P8, ARGB8332, AYIQ8422, RGB565, ARGB1555, ARGB4444, AI88, AP88};
    for (size_t i = 0; i < formats.size(); i++) g.texture(i * 0x10000, formats[i], 0, 2, 8, shown(formats[i]), 0);
    for (int turn = 0; turn < 4; turn++) {
        g.clear(0x404040, 0);
        g.table(4, 4, [&](int i, double x0, double y0, double x1, double y1) {
            bool second = i >= 13;
            int k = i == 13 ? 1 : i == 14 ? 7 : i == 15 ? 5 : i;
            g.w(textureMode, LOCAL | formats[k] * FORMAT | (turn & 1 ? BILINEAR : 0) | PERSPECTIVE | (second ? 1 << 5 : 0));
            g.w(tLOD, 2 * 4 | 8 * 4 << 6 | 1 << 20);
            g.w(texBaseAddr, k * 0x10000 >> 3);
            // colours, then alpha as a grey
            g.w(fbzColorPath, turn < 2 ? TEXTURED : 1 | 1 << 2 | 1 << 27 | 1 << 8 | 1 << 9 | 4 << 10 | 1 << 14);
            g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { v.s = 256 * u; v.t = 256 * t; });
        });
        g.check(1);
    }
    return g.trace;
}},
{"palettes", [] {                          // tables that change between triangles, sequential downloads
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, TEXTURED);
    g.palette();
    g.ncc(0, 0);
    g.texture(0, P8, 0, 3, 8, shown(P8), 0x80000000);
    g.texture(0x10000, YIQ422, 0, 3, 8, shown(YIQ422), 0x80000000);
    g.table(4, 3, [&](int i, double x0, double y0, double x1, double y1) {
        bool p = i % 2 == 0;
        // 86Box does not see that an NCC table changed under a texture it has decoded: a new place for each
        if (p)
            for (int k = 0; k < 40; k++) {
                int entry = g.below(256);
                g.w(nccTable + 16 + (entry & 7) * 4, 0x80000000 | uint32_t(entry >> 1) << 24 | (g.random() & 0xffffff));
            }
        else {
            g.ncc(0, i);
            g.texture(0x10000 + i * 0x4000, YIQ422, 0, 3, 8, shown(YIQ422), 0x80000000);
        }
        g.w(textureMode, LOCAL | (p ? P8 : YIQ422) * FORMAT | (i & 2 ? BILINEAR : 0));
        g.w(tLOD, 3 * 4 | 8 * 4 << 6 | 1 << 20);
        g.w(texBaseAddr, p ? 0 : (0x10000 + i * 0x4000) >> 3);
        g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { v.s = 256 * u; v.t = 256 * t; });
    });
    g.check(1);
    return g.trace;
}},
{"aspects", [] {                           // all shapes, from 256x32 to 32x256, and every level of each
    Gen g(640, 480);
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, TEXTURED);
    for (int format : {int(RGB565), int(RGB332)}) {
        for (int aspect = -3; aspect <= 3; aspect++) g.texture((aspect + 3) * 0x40000, format, aspect, 0, 8, shown(format));
        for (int turn = 0; turn < 2; turn++) {
            g.table(9, 7, [&](int i, double x0, double y0, double x1, double y1) {
                int level = i % 9, aspect = i / 9 - 3;
                g.w(textureMode, LOCAL | format * FORMAT | (turn ? BILINEAR : 0));
                g.w(tLOD, level * 4 | level * 4 << 6 | (aspect >= 0 ? 1 << 20 : 0) | std::abs(aspect) << 21);
                g.w(texBaseAddr, (aspect + 3) * 0x40000 >> 3);
                double ds = aspect >= 0 ? 256 : 256 >> -aspect, dt = aspect >= 0 ? 256 >> aspect : 256;
                g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { v.s = ds * u; v.t = dt * t; });
            });
            g.check(1);
        }
    }
    return g.trace;
}},
{"levels", [] {                            // a floor in perspective: LOD, its bias and limits, a split texture
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, TEXTURED);
    g.texture(0, RGB565, 0, 0, 8, shown(RGB565));
    g.texture(0x40000, RGB565, 0, 0, 8, shown(RGB565), 0, 1 << 19);                 // the even levels
    g.texture(0x80000, RGB565, 0, 0, 8, shown(RGB565), 0, 1 << 19 | 1 << 18);       // the odd ones
    struct { int bias, low, high; uint32_t split, base; } cases[] = {
        {0, 0, 32, 0, 0}, {4, 0, 32, 0, 0}, {-6, 0, 32, 0, 0}, {0, 7, 13, 0, 0}, {0, 0, 32, 1 << 19, 0x40000}, {0, 4, 32, 3 << 18, 0x80000}
    };
    for (uint32_t filter : {0u, uint32_t(BILINEAR)}) {
        for (auto &c : cases) {
            g.clear(0x203040, 0);
            g.w(textureMode, LOCAL | RGB565 * FORMAT | PERSPECTIVE | filter);
            g.w(tLOD, c.low | c.high << 6 | (c.bias & 63) << 12 | 1 << 20 | c.split);
            g.w(texBaseAddr, c.base >> 3);
            // from near (w = 1) to far, in strips, as a clipped floor would come
            for (int i = 0; i < 6; i++) {
                double z0 = 1 + i * i * 0.6, z1 = 1 + (i + 1) * (i + 1) * 0.6, y0 = 20 + 170 / z0, y1 = 20 + 170 / z1;
                auto at = [&](double x, double y, double z, double s) { return Vertex{x, y, 255, 255, 255, 255, 0, 1 / z, s, z * 200}; };
                g.quad(at(128 - 200 / z0, y0, z0, 0), at(128 + 200 / z0, y0, z0, 512), at(128 + 200 / z1, y1, z1, 512), at(128 - 200 / z1, y1, z1, 0));
            }
            g.check(1);
        }
    }
    return g.trace;
}},
{"replace", [] {                           // letters of a text, uploaded to the same place one after the other, each behind large triangles
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, TEXTURED);
    g.clear(0x203040, 0);
    g.texture(0x40000, RGB565, 0, 0, 0, shown(RGB565));
    for (int i = 0; i < 24; i++) {
        g.texture(0, RGB565, 0, 4, 4, [&](int, int x, int y) { return uint32_t(i + 1) * 0x0951 ^ ((x ^ y) & 1 ? 0xffff : 0); });
        g.w(textureMode, LOCAL | RGB565 * FORMAT);
        g.w(tLOD, 0 | 1 << 20);
        g.w(texBaseAddr, 0x40000 >> 3);
        for (int k = 0; k < 4; k++) g.box(0, 0, 256, 150, [&](Vertex &v, double u, double t) { v.s = 256 * u; v.t = 256 * t; v.w = 1; });
        g.w(tLOD, 4 * 4 | 4 * 4 << 6 | 1 << 20);
        g.w(texBaseAddr, 0);
        g.box(8 + 10 * i, 160, 16 + 10 * i, 176, [&](Vertex &v, double u, double t) { v.s = 255 * u; v.t = 255 * t; v.w = 1; });
    }
    g.check(1);
    return g.trace;
}},
{"wrap", [] {                              // coordinates outside of the texture, wrapped and clamped
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fbzColorPath, TEXTURED);
    g.texture(0, ARGB4444, 0, 2, 8, shown(ARGB4444));
    for (uint32_t persp : {0u, uint32_t(PERSPECTIVE)}) {
        g.table(4, 2, [&](int i, double x0, double y0, double x1, double y1) {
            g.w(textureMode, LOCAL | ARGB4444 * FORMAT | (i & 1 ? CLAMP_S : 0) | (i & 2 ? CLAMP_T : 0) | (i & 4 ? BILINEAR : 0) | persp);
            g.w(tLOD, 2 * 4 | 8 * 4 << 6 | 1 << 20);
            g.w(texBaseAddr, 0);
            g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { v.s = 600 * u - 200; v.t = 700 * t - 230; v.w = 1 - 0.7 * t * persp; });
        });
        g.check(1);
    }
    return g.trace;
}},
{"combine", [] {                           // the colour combine unit in random modes
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.texture(0, ARGB4444, 0, 3, 8, shown(ARGB4444));
    for (int turn = 0; turn < 12; turn++) {
        g.clear(0, 0);
        g.table(8, 6, [&](int, double x0, double y0, double x1, double y1) {
            uint32_t path = 1 << 27;
            path |= g.below(3) | g.below(3) << 2 | g.below(2) << 4 | g.below(3) << 5 | (g.below(8) == 0) << 7;
            path |= g.below(2) << 8 | g.below(2) << 9 | g.below(6) << 10 | g.below(2) << 13 | g.below(3) << 14 | (g.below(6) == 0) << 16;
            path |= g.below(2) << 17 | g.below(2) << 18 | g.below(5) << 19 | g.below(2) << 22 | g.below(3) << 23 | (g.below(6) == 0) << 25;
            g.w(fbzColorPath, path);
            g.w(color0, g.random());
            g.w(color1, g.random());
            // the alpha is seen by blending with it in every other table
            g.w(alphaMode, turn & 1 ? 0x10 | 1 << 8 | 5 << 12 : 0);
            g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { rainbow(v, u, t); v.s = 256 * u; v.t = 256 * t; v.z = 65535 * u; });
        });
        g.check(1);
    }
    return g.trace;
}},
{"chroma", [] {                            // chroma key and alpha mask
    Gen g;
    g.w(fbzMode, RGB | ZWRITE | BACK);
    g.texture(0, ARGB1555, 0, 3, 8, [](int level, int x, int y) { return (x ^ y) & 1 ? 0x7c1f : pattern(ARGB1555, level, x, y, 256 >> level); });
    g.w(textureMode, LOCAL | ARGB1555 * FORMAT);
    g.clear(0x006000, 0x1234);
    g.w(chromaKey, 0xff00ff);
    g.table(4, 3, [&](int i, double x0, double y0, double x1, double y1) {
        g.w(fbzMode, RGB | ZWRITE | DEPTH | ALWAYS | BACK | (i < 8 ? CHROMA : ALPHAMASK));
        uint32_t other = i & 3;            // texture, interpolated colour, constant 1, the texture shaded
        g.w(color1, i & 4 ? 0x00ff00ff : 0xff12ff34);
        g.w(fbzColorPath, 1 << 27 | (other == 3 ? 1 | 1 << 2 | 1 << 10 | 1 << 13 : (other == 0) * 5 | (other == 2) * 10));
        g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) {
            v.s = 256 * u;
            v.t = 256 * t;
            v.r = v.b = 255;
            v.g = i & 4 ? 0 : 4 * u;
            v.a = 255 * u;
            v.z = 60000 * t;
        });
    });
    g.check(1);
    g.check(2);
    return g.trace;
}},
{"alphatest", [] {
    Gen g;
    g.w(fbzMode, RGB | ZWRITE | DEPTH | ALWAYS | BACK);
    g.table(4, 4, [&](int i, double x0, double y0, double x1, double y1) {
        g.w(alphaMode, 1 | (i & 7) << 1 | uint32_t(i < 8 ? 128 : 3) << 24);
        g.box(x0, y0, x1, y1, [](Vertex &v, double u, double t) { rainbow(v, u, t); v.a = 255 * u; v.z = 30000; });
    });
    g.check(1);
    g.check(2);
    return g.trace;
}},
{"blend", [] {                             // all factors of the source against all of the destination
    Gen g;
    int factors[] = {0, 1, 2, 3, 4, 5, 6, 7, 15};
    for (uint32_t mode : {0u, uint32_t(DITHER), uint32_t(DITHER | SUBTRACT)}) {
        g.w(alphaMode, 0);
        g.w(fbzMode, RGB | BACK);
        g.clear(0, 0);
        g.table(9, 9, [&](int, double x0, double y0, double x1, double y1) {
            g.box(x0, y0, x1, y1, [](Vertex &v, double u, double t) { rainbow(v, 1 - t, u); });
        });
        g.w(fbzMode, RGB | BACK | mode);
        g.table(9, 9, [&](int i, double x0, double y0, double x1, double y1) {
            g.w(alphaMode, 0x10 | factors[i % 9] << 8 | factors[i / 9] << 12 | 4 << 16);
            g.box(x0 + 2, y0 + 2, x1 - 2, y1 - 2, rainbow);
        });
        g.check(1);
    }
    return g.trace;
}},
{"fog", [] {
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.w(fogColor, 0x6080c0);
    for (int i = 0; i < 64; i += 2) {      // as guFogGenerateExp: entry, difference to the next in 6.2
        auto fog = [](int k) { return 255 * (1 - std::exp(-0.04 * std::pow(2.0, 3 + (k >> 2)) / (8 - (k & 3)) * 0.35)); };
        uint32_t v = 0;
        for (int j = 0; j < 2; j++) {
            int now = int(fog(i + j)), next = i + j == 63 ? now : int(fog(i + j + 1));
            v |= uint32_t(now << 8 | ((next - now) << 2 & 0xfc)) << (16 * j);
        }
        g.w(fogTable + i * 2, v);
    }
    for (int turn = 0; turn < 2; turn++) {
        g.w(alphaMode, turn ? 0x10 | 4 << 8 | 15 << 12 : 0);           // the factor "colour before fog"
        g.clear(0x404040, 0);
        g.table(4, 4, [&](int i, double x0, double y0, double x1, double y1) {
            // by the table, by alpha, by z, constant; add and multiply of each
            uint32_t source = i / 4 == 3 ? 0x20 : i / 4 == 2 ? 0x10 : i / 4 == 1 ? 0x08 : 0;
            g.w(fogMode, 1 | source | (i & 1 ? 2 : 0) | (i & 2 ? 4 : 0));
            g.box(x0, y0, x1, y1, [](Vertex &v, double u, double t) { rainbow(v, t, 0.5); v.a = 255 * u; v.z = 65535 * u; v.w = std::pow(0.001, u); });
        });
        g.check(1);
    }
    return g.trace;
}},
{"depth", [] {                             // the comparisons, bias and the constant, with z and w
    Gen g;
    for (uint32_t kind : {0u, uint32_t(WBUFFER)}) {
        for (uint32_t extra : {0u, uint32_t(BIAS), uint32_t(CONSTANT)}) {
            g.w(fbzMode, RGB | ZWRITE | BACK);
            g.clear(0x202020, 0x8000);
            g.w(zaColor, extra == BIAS ? uint32_t(-300) & 0xffff : 0x7000);
            g.w(fbzMode, RGB | ZWRITE | DEPTH | ALWAYS | BACK | kind);
            auto plane = [](Vertex &v, double p) { v.z = 65535 * p; v.w = 0.02 + 0.9 * p; };
            g.table(4, 2, [&](int, double x0, double y0, double x1, double y1) { g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { rainbow(v, u, t); plane(v, u); }); });
            g.table(4, 2, [&](int i, double x0, double y0, double x1, double y1) {
                g.w(fbzMode, RGB | ZWRITE | DEPTH | i << 5 | BACK | kind | extra);
                g.box(x0 + 3, y0 + 3, x1 - 3, y1 - 3, [&](Vertex &v, double u, double t) { rainbow(v, t, u); plane(v, t); });
            });
            g.check(1);
            g.check(2);
        }
    }
    // The same plane again: equal, less or equal, with and without bias; planes that leave the range
    g.w(fbzMode, RGB | ZWRITE | BACK);
    g.clear(0x202020, 0xffff);
    for (int pass = 0; pass < 2; pass++)
        g.table(4, 2, [&](int i, double x0, double y0, double x1, double y1) {
            g.w(zaColor, i & 2 ? 2 : 0xfffe);
            g.w(fbzMode, RGB | ZWRITE | DEPTH | (pass ? i & 1 ? EQUAL : LESS : ALWAYS) | BACK | (i & 4 ? WBUFFER : 0) | (pass && (i & 3) ? BIAS : 0));
            g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { rainbow(v, pass ? 1 : 0, t); v.z = 90000 * u - 9000; v.w = 1.4 * u - 0.1; });
        });
    g.check(1);
    g.check(2);
    return g.trace;
}},
{"stipple", [] {
    Gen g;
    uint32_t patterns[] = {0xaa55aa55, 0x11224488, 0xff0000ff, 0x80000001};
    g.table(4, 2, [&](int i, double x0, double y0, double x1, double y1) {
        g.w(stipple, patterns[i & 3]);
        g.w(fbzMode, RGB | BACK | STIPPLE | PATTERN | (i & 4 ? BOTTOM : 0));
        if (i & 4) { double y = 192 - y0; y0 = 192 - y1; y1 = y; }
        g.box(x0, y0, x1, y1, rainbow);
    });
    g.check(1);
    return g.trace;
}},
{"rotate", [] {                            // the other stipple mode: the order of the pixels is seen, here an approximation is enough
    Gen g;
    g.table(4, 2, [&](int i, double x0, double y0, double x1, double y1) {
        g.w(stipple, i & 1 ? 0xaaaaaaaa : 0x88888888);
        g.w(fbzMode, RGB | BACK | STIPPLE);
        g.box(x0, y0, x1, y1, rainbow);
    });
    g.check(1);
    return g.trace;
}},
{"dither", [] {                            // every grey as in Glide's detection of the frame buffer, on 4x4 pixels
    Gen g;
    for (uint32_t mode : {uint32_t(DITHER), uint32_t(DITHER | DITHER2)}) {
        g.w(fbzMode, RGB | BACK | mode);
        g.clear(0, 0);
        for (int i = 0; i < 256; i++) {
            double x = i % 16 * 8, y = i / 16 * 8;
            auto grey = [&](Vertex &v, double, double) { v.r = v.g = v.b = i; };
            auto colour = [&](Vertex &v, double, double) { v.r = i; v.g = 255 - i; v.b = i ^ 0x55; };
            g.box(x, y, x + 4, y + 4, grey);
            g.box(x + 128, y, x + 135, y + 7, colour);
        }
        g.check(1);
    }
    return g.trace;
}},
{"lfbwrite", [] {                          // all formats and orders of the colours, words and dwords, past the pipeline
    Gen g;
    g.w(fbzMode, RGB | ZWRITE | BACK);
    for (uint32_t lanes = 0; lanes < 4; lanes++) {
        g.clear(0, 0x5555);
        int place = 0;
        for (uint32_t format : {0, 1, 2, 4, 5, 12, 13, 14, 15}) {
            int x0 = place % 3 * 80 + 4, y0 = place / 3 * 60 + 4;
            g.w(fbzMode, RGB | ZWRITE | BACK | (place & 1 ? DITHER : 0));
            g.w(lfbMode, format | 1 << 4 | lanes << 9);
            place++;
            bool wide = format >= 4 && format <= 14;
            for (int y = 0; y < 48; y++)
                for (int x = 0; x < 64; x += wide ? 1 : 2) {
                    uint32_t data = wide ? (format < 12 ? uint32_t(x * 4) << 24 | (y * 5) << 16 | (x * 4) << 8 | (255 - x * 4) : uint32_t(x * 1000) << 16 | (x * 800 + y * 333 & 0xffff))
                                         : uint32_t((x + 1) * 700 + y * 517 & 0xffff) << 16 | (x * 700 + y * 517 & 0xffff);
                    uint32_t at = LFB | (wide ? (y0 + y) << 12 | (x0 + x) << 2 : (y0 + y) << 11 | (x0 + x) << 1);
                    if (!wide && y >= 24) {                // single words
                        g.trace.push_back({WRITE16, at, data & 0xffff});
                        if (y < 36) g.trace.push_back({WRITE16, at + 2, data >> 16});
                    } else g.w(at, data);
                }
        }
        g.check(1);
        g.check(2);
    }
    // to the front, and with the origin at the bottom
    g.w(lfbMode, 0 | 1 << 13);
    for (int y = 0; y < 40; y++)
        for (int x = 0; x < 100; x += 2) g.w(LFB | y << 11 | x << 1, (x * 0x841 + y) * 0x10001u);
    g.check(0);
    return g.trace;
}},
{"lfbpipe", [] {                           // the same through the pixel pipeline
    Gen g;
    g.w(fogColor, 0x4060a0);
    for (int turn = 0; turn < 6; turn++) {
        g.w(alphaMode, 0);
        g.w(fogMode, 0);
        g.w(fbzMode, RGB | ZWRITE | BACK);
        g.w(fbzColorPath, ITERATED);
        g.clear(0x305070, 0x8000);
        g.w(zaColor, 0x80006000);
        uint32_t mode = RGB | ZWRITE | BACK | CLIP;
        if (turn == 1) mode |= DEPTH | LESS;
        if (turn == 2) g.w(alphaMode, 0x10 | 1 << 8 | 5 << 12);
        if (turn == 3) { g.w(fogMode, 0x21); mode |= DITHER; }
        if (turn == 4) { g.w(alphaMode, 1 | 4 << 1 | 100u << 24); mode |= CHROMA; g.w(chromaKey, 0xff0000); }
        if (turn == 5) { g.w(color0, 0xc0ff8040); g.w(fbzColorPath, 1 << 4 | 1 << 10 | 1 << 13); mode |= BOTTOM; }     // times colour 0
        g.w(fbzMode, mode);
        int place = 0;
        for (uint32_t format : {0, 2, 5, 12, 14, 4}) {
            int x0 = place % 3 * 80 + 4, y0 = place / 3 * 90 + 4;
            place++;
            g.w(lfbMode, format | 1 << 4 | 1 << 8);
            bool wide = format >= 4;
            for (int y = 0; y < 64; y++)
                for (int x = 0; x < 64; x += wide ? 1 : 2) {
                    uint32_t colour = x < 8 ? 0xf800 : uint32_t(x >> 1) << 10 | (y >> 1) << 5 | (x & 16);
                    uint32_t data = format == 5 || format == 4 ? uint32_t(y * 4) << 24 | (x * 4) << 16 | (255 - y * 4) << 8 | (x < 8 ? 0 : 0x80)
                                    : wide ? uint32_t(x * 1000) << 16 | colour : colour * 0x10001u;
                    g.w(LFB | (wide ? (y0 + y) << 12 | (x0 + x) << 2 : (y0 + y) << 11 | (x0 + x) << 1), data);
                }
        }
        g.check(1);
        g.check(2);
    }
    return g.trace;
}},
{"lfbread", [] {
    Gen g;
    g.w(fbzMode, RGB | ZWRITE | DEPTH | ALWAYS | BACK);
    g.box(0, 0, 256, 192, [](Vertex &v, double u, double t) { rainbow(v, u, t); v.z = 65535 * t; });
    for (uint32_t mode : {1 << 6, 2 << 6, 1 << 6 | 1 << 13, 1 << 6 | 1 << 15, 2 << 6 | 1 << 16, 1 << 6 | 1 << 15 | 1 << 16}) {
        g.w(lfbMode, mode);
        for (int i = 0; i < 300; i++) g.read(LFB | g.below(192) << 11 | g.below(128) << 2);
        for (int i = 0; i < 100; i++) g.read16(LFB | g.below(192) << 11 | g.below(256) << 1);
    }
    // a row written and read at once, then a triangle over it
    g.w(lfbMode, 1 << 4 | 1 << 6);
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 256; x += 2) g.w(LFB | y << 11 | x << 1, g.random());
        for (int x = 0; x < 256; x += 2) g.read(LFB | y << 11 | x << 1);
        g.box(0, 0, 64, 192, [&](Vertex &v, double, double) { v.r = y * 30; v.z = 1000 * y; });
        for (int x = 0; x < 128; x += 2) g.read(LFB | y << 11 | x << 1);
    }
    g.check(1);
    return g.trace;
}},
{"fastfill", [] {
    Gen g;
    for (int i = 0; i < 60; i++) {
        int x0 = g.below(250), y0 = g.below(180), x1 = x0 + g.below(256 - x0) + 1, y1 = y0 + g.below(192 - y0) + 1;
        g.clip(x0, y0, x1, y1);
        g.w(fbzMode, (g.below(4) ? RGB : 0) | (g.below(3) ? ZWRITE : 0) | BACK | (g.below(2) ? BOTTOM : 0));
        g.clear(g.random() & 0xf8fcf8, g.random() & 0xffff);
        if (i % 15 == 14) { g.check(1); g.check(2); }
    }
    return g.trace;
}},
{"swap", [] {                              // two buffers, at once and with the retrace
    Gen g;
    for (int i = 0; i < 6; i++) {
        g.w(fbzMode, RGB | BACK);
        g.clear(0x101010 * i, 0);
        g.box(10 + 20 * i, 20, 90 + 20 * i, 150, rainbow);
        g.swap(i & 1 ? 1 : i == 4 ? 1 | 2 << 1 : 0);
        g.w(fbzMode, RGB);                 // and something into the front buffer
        g.box(0, 160, 30 + 30 * i, 190, rainbow);
        if (i & 1) g.retrace();
        g.check(0);
        g.check(1);
    }
    return g.trace;
}},
{"triple", [] {
    Gen g(256, 192, true);
    for (int i = 0; i < 9; i++) {
        g.w(fbzMode, RGB | ZWRITE | BACK);
        g.clear(0x080c10 * (i + 1), 0x1111 * i);
        g.box(10 + 15 * i, 20, 90 + 15 * i, 150, rainbow);
        g.swap(i % 3 ? 1 : 0);
        g.check(0);
        g.check(1);
        g.check(2);
    }
    return g.trace;
}},
{"clip", [] {                              // the clip rectangle, and both origins of y
    Gen g;
    for (uint32_t origin : {0u, uint32_t(BOTTOM)}) {
        g.w(fbzMode, RGB | ZWRITE | BACK | origin);
        g.clip(0, 0, 256, 192);
        g.clear(0x202020, 0);
        g.w(fbzMode, RGB | ZWRITE | DEPTH | ALWAYS | BACK | origin | CLIP);
        for (int i = 0; i < 12; i++) {
            int x0 = i % 4 * 64 + 5, y0 = i / 4 * 64 + 9;
            g.clip(x0, y0, x0 + 40 + i, y0 + 50 - i);
            g.triangle({x0 - 30.0, y0 - 20.0, 255, 0, 0}, {x0 + 90.0, y0 + 10.0, 0, 255, 0, 255, 60000}, {x0 + 10.0, y0 + 90.0, 0, 0, 255, 255, 30000});
        }
        g.check(1);
        g.check(2);
    }
    return g.trace;
}},
{"scene", [] {                             // a turning textured, lit and fogged thing, frame after frame, as a game would
    Gen g(640, 480);
    g.texture(0, RGB565, 0, 0, 8, shown(RGB565));
    g.texture(0x40000, ARGB4444, 0, 2, 8, shown(ARGB4444));
    g.w(fogColor, 0x304050);
    for (int i = 0; i < 64; i += 2) g.w(fogTable + i * 2, uint32_t(std::min(255, i * i / 14)) << 8 | uint32_t(std::min(255, (i + 1) * (i + 1) / 14)) << 24);
    for (int frame = 0; frame < 3; frame++) {
        g.w(alphaMode, 0);
        g.w(fbzMode, RGB | ZWRITE | BACK | DITHER);
        g.clear(0x304050, 0xffff);
        g.w(fogMode, 1);
        for (int part = 0; part < 2; part++) {
            g.w(fbzMode, RGB | (part ? 0 : ZWRITE) | DEPTH | LESS | WBUFFER | BACK | DITHER | CLIP);
            g.w(alphaMode, part ? 0x10 | 1 << 8 | 5 << 12 : 0);
            g.w(textureMode, LOCAL | (part ? ARGB4444 : RGB565) * FORMAT | PERSPECTIVE | BILINEAR);
            g.w(tLOD, (part ? 8 : 0) | 32 << 6 | 1 << 20);
            g.w(texBaseAddr, part ? 0x40000 >> 3 : 0);
            g.w(fbzColorPath, 1 | 1 << 2 | 1 << 10 | 1 << 13 | 1 << 19 | 1 << 22 | 1 << 27 | ADJUST);      // texture times colour, both alphas too
            const int n = 24, m = 12;
            auto at = [&](int i, int j) {
                double p = i * 2 * M_PI / n, q = j * 2 * M_PI / m, ring = part ? 1.2 : 2, r = ring + (part ? 0.4 : 0.8) * std::cos(q);
                double x = r * std::cos(p), y = r * std::sin(p), z = 0.8 * std::sin(q), c = std::cos(0.6 + frame * 0.5), s = std::sin(0.6 + frame * 0.5);
                double x2 = c * x + s * z, z2 = -s * x + c * z, y2 = 0.8 * y - 0.6 * z2, z3 = 0.6 * y + 0.8 * z2 + 5;
                double light = 90 + 160 * std::max(0.0, std::cos(q + p + frame));
                return Vertex{320 + 480 * x2 / z3, 240 + 480 * y2 / z3, light, light, 255, 170, 0, 1 / z3, i * 128.0, j * 64.0};
            };
            for (int i = 0; i < n; i++)
                for (int j = 0; j < m; j++) g.quad(at(i, j), at(i + 1, j), at(i + 1, j + 1), at(i, j + 1));
        }
        g.w(fogMode, 0);
        g.swap(frame & 1);
        g.check(0);
        g.check(2);
    }
    return g.trace;
}},
// For the second texture unit, when there is one
{"twounits.tmu2", [] {
    Gen g;
    g.w(fbzMode, RGB | BACK);
    g.chip = TMU0;
    g.texture(0, ARGB4444, 0, 2, 8, shown(ARGB4444));
    g.chip = TMU1;
    g.texture(0, ARGB4444, 0, 2, 8, [](int level, int x, int y) { return pattern(ARGB4444, level, y, (256 >> level) - 1 - x, 256 >> level); });
    g.chip = 0;
    g.w(tLOD, 2 * 4 | 8 * 4 << 6 | 1 << 20);
    g.w(fbzColorPath, TEXTURED);
    g.w(tDetail, 200 | 6 << 8 | 5 << 14);
    for (int turn = 0; turn < 8; turn++) {
        g.table(8, 6, [&](int, double x0, double y0, double x1, double y1) {
            uint32_t mode = g.below(2) << 12 | g.below(2) << 13 | g.below(6) << 14 | g.below(2) << 17 | g.below(3) << 18 | (g.below(6) == 0) << 20;
            mode |= g.below(2) << 21 | g.below(2) << 22 | g.below(6) << 23 | g.below(2) << 26 | g.below(3) << 27 | (g.below(6) == 0) << 29;
            g.w(TMU0 + textureMode, mode | ARGB4444 * FORMAT | BILINEAR | PERSPECTIVE);
            g.w(TMU1 + textureMode, LOCAL | ARGB4444 * FORMAT | BILINEAR | PERSPECTIVE);
            g.w(alphaMode, turn & 1 ? 0x10 | 1 << 8 | 5 << 12 : 0);
            g.box(x0, y0, x1, y1, [&](Vertex &v, double u, double t) { v.s = 256 * u; v.t = 256 * t; v.w = 1 - 0.5 * u; });
        });
        g.check(1);
    }
    return g.trace;
}},
};

int main(int argc, char **argv) {
    if (argc < 2) return printf("generate directory [name...]\n"), 1;
    for (auto &[name, make] : traces) {
        bool wanted = argc == 2;
        for (int i = 2; i < argc; i++) wanted |= name == argv[i];
        if (!wanted) continue;
        Trace trace = make();
        store(std::string(argv[1]) + "/" + name + ".trace", trace);
        printf("%-16s %7zu operations\n", name.c_str(), trace.size());
    }
}
