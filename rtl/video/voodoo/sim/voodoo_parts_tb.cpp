// Parts of the Voodoo alone: the pixel registers against
// g3d_voodoo_combine.h, the places of texels against g3d_voodoo_tex.h, and
// the conversions of numbers.
#include "Vvoodoo_parts_tb.h"
#include "verilated.h"
#include "../../g3d/sim/g3d_voodoo_combine.h"
#include "../../g3d/sim/g3d_voodoo_tex.h"
#include <cmath>
#include <cstdio>
#include <cstring>
#include <map>
#include <random>
static Vvoodoo_parts_tb *top;
static void clocks(int n) { while (n--) { top->clk = 1; top->eval(); top->clk = 0; top->eval(); } }
static std::mt19937 rnd(1);
static int bad;
static void differs(const char *what, unsigned a, unsigned b, unsigned got, unsigned want) {
    if (bad++ < 20) printf("%s %x %x: %08x, should be %08x\n", what, a, b, got, want);
}
int main() {
    top = new Vvoodoo_parts_tb;
    // Modes: sparse and dense random bits
    for (int turn = 0; turn < 60000; turn++) {
        auto r = [&] { return turn % 3 == 0 ? rnd() & rnd() : turn % 3 == 1 ? rnd() : rnd() | rnd(); };
        g3d_voodoo_regs v = {};
        v.fbzColorPath = r() & 0xfffffff; v.fogMode = r() & 63; v.alphaMode = r(); v.fbzMode = r() & 0x1fffff; v.textureMode = r();
        v.color0 = r(); v.color1 = r(); v.fogColor = r() & 0xffffff; v.chromaKey = r() & 0xffffff;
        v.texture_id = turn % 16 == 5; v.tmuConfig = 1; v.cpu_pixels = turn % 8 == 3;
        if (v.cpu_pixels) v.texture_id = 0;
        if (v.texture_id) v.fbzColorPath |= 1 << 27;
        const g3d_voodoo_pixel p = g3d_voodoo_map(&v);
        top->color_path = v.fbzColorPath; top->fog_mode = v.fogMode; top->alpha_mode = v.alphaMode; top->fbz_mode = v.fbzMode; top->texture_mode = v.textureMode;
        top->color0 = v.color0; top->color1 = v.color1; top->fog_color = v.fogColor; top->chroma = v.chromaKey; top->identify = v.texture_id;
        top->mode = v.cpu_pixels ? 1 : 0;
        clocks(8);
        std::map<unsigned, unsigned> want = {{0x28, p.final0}, {0x29, p.final1}, {0x2a, p.const0}, {0x2b, p.const1}, {0x2c, p.fog}, {0x2d, p.key}, {0x0a, p.blend}};
        for (int i = 0; i < 4; i++) { want[0x20 + i] = p.comb[0][i]; want[0x24 + i] = p.comb[1][i]; want[0x18 + i] = p.comb[2][i]; }
        for (int s = 0; s < 39; s++) {
            top->state = s;
            top->eval();
            const unsigned n = top->number;
            clocks(2);
            if (want.count(n) && top->value != want[n]) differs("register", n, turn, top->value, want[n]);
            if (n == 0x13 && p.texture && (top->value & 0x180000) != p.detail) differs("detail", n, turn, top->value & 0x180000, p.detail);
        }
        if (!v.cpu_pixels && (top->use_texture & 1) != (unsigned)p.texture) differs("texture", turn, 0, top->use_texture, p.texture);
        if (!v.cpu_pixels && top->use_color != p.primary) differs("primary", turn, 0, top->use_color, p.primary);
        if (top->use_z != p.z_as_color) differs("z", turn, 0, top->use_z, p.z_as_color);
        if (bad > 20) break;
    }
    // Every texel of every shape
    for (int wide = 0; wide < 2; wide++) for (int seq = 0; seq < 2 - wide; seq++) for (int shape = 0; shape < 32; shape++) {
        g3d_voodoo::Texture x = {shape & 3, bool(shape & 4), bool(shape & 8), bool(shape & 16), bool(wide)};
        if (!x.split && x.odd) continue;
        const unsigned base = shape * 0x24568 & 0x3ffff8;
        top->texture_mode = unsigned(wide ? 10 : 5) << 8 | unsigned(seq) << 31;
        top->tlod = unsigned(x.aspect) << 21 | unsigned(x.s_wider) << 20 | unsigned(x.split) << 19 | unsigned(x.odd) << 18;
        top->base = base >> 3;
        for (int level = 0; level < 9; level++) {
            const bool there = !x.split || (level & 1) == x.odd;
            const int w = 1 << log_width(x, level), h = 1 << log_height(x, level), per = wide ? 2 : 4;
            for (int t = 0; t < h; t++) for (int s = 0; s < w; s += per) {
                top->addr = (level << 17 | t << 9 | (wide ? s << 1 : seq ? s : s << 1)) >> 2;
                clocks(3);
                if (top->present != there) differs("present", level, shape, top->present, there);
                if (!there) continue;
                for (int i = 0; i < per && s + i < w; i++) {
                    const unsigned byte = i * (wide ? 2 : 1), want = texel_address(x, base, level, s + i, t);
                    // the byte lane that gets it
                    unsigned lane = byte;
                    if (top->low && (top->half & 2)) lane += 2;
                    if (!(top->half >> (lane >> 1) & 1)) differs("half", want, byte, top->half, 0);
                    if (top->at * 4 + lane != want) differs("texel", level << 16 | shape << 8 | wide, t << 16 | (s + i), top->at * 4 + lane, want);
                }
            }
        }
    }
    // Numbers
    for (int i = 0; i < 200000; i++) {
        unsigned d = rnd() >> (rnd() & 31);
        if (rnd() & 1) d = -d;
        const int f = rnd() & 31;
        top->is_float = 0; top->fraction = f; top->d = d;
        clocks(3);
        float got;
        unsigned u = top->q;
        memcpy(&got, &u, 4);
        const double want = double(int(d)) / std::pow(2, f);
        if (std::fabs(got - want) > std::fabs(want) * 1.3e-7) differs("fixed", d, f, u, 0);
        if (top->coordinate != (d & 0xffff)) differs("coordinate", d, 0, top->coordinate, d & 0xffff);
        float a = float((int(rnd() % 65536) - 32768) / 16.0 + (rnd() & 255) / 8192.0);
        memcpy(&d, &a, 4);
        top->is_float = 1; top->d = d;
        clocks(3);
        u = top->q;
        memcpy(&got, &u, 4);
        if (got != float(a / std::pow(2, f)) && std::fabs(a) > 1e-3) differs("float", d, f, u, 0);
        const int c = int(a * 16);
        if (c >= -32768 && c < 32768 && top->coordinate != (c & 0xffff)) differs("corner", d, 0, top->coordinate, c & 0xffff);
    }
    printf("parts: %s\n", bad ? "BAD" : "ok");
    return bad != 0;
}
