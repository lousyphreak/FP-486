// Random Voodoo modes and pixels: g3d_voodoo_map and the model's combiners,
// blending and dithering against the Voodoo's formulas, written down here as
// 86Box has them (vid_voodoo_render.c). Rounding differs, so values may be a
// step or two off for every multiplication on their way.
#include "g3d_model.h"
#include "g3d_voodoo_combine.h"
#include <algorithm>
#include <cstdio>
#include <random>
#include <thread>
#include <vector>
#include <sys/mman.h>
using namespace g3d;
static int clamp(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }

struct Pixel { int iter[4], z, tex[4], factor; };           // b g r a; the factor before it changes sides at odd levels
struct Result { int c[4]; bool kill, afail; int tex_a; };

// The factor is lod_frac or the detail's, whichever the mode selects
static Result voodoo(const g3d_voodoo_regs &v, const Pixel &p, bool odd, int fog_a, const int dst[4]) {
    const u32 cp = v.fbzColorPath, tm = v.textureMode;
    auto bit = [](u32 r, int n) { return r >> n & 1; };
    Result r{};
    int tex[4];
    std::copy(p.tex, p.tex + 4, tex);
    if (v.texture_id) { tex[0] = v.tmuConfig & 255; tex[1] = tex[2] = tex[3] = 0; }
    else if (bit(cp, 27) && !v.cpu_pixels) {
        const bool flip = bit(tm, 30) && odd;
        int out[4];
        for (int l = 0; l < 4; l++) {
            const int at = l == 3 ? 21 : 12, m = tm >> (at + 2) & 7, local = p.tex[l], al = p.tex[3];
            int x = 0;                      // other: unit 1's, there is none
            if (bit(tm, at + 1)) x -= local;
            int f = m == 1 ? local : m == 3 ? al : m == 4 || m == 5 ? p.factor : 0;
            if (bit(tm, at + 5) == flip) f ^= 255;
            x = x * (f + 1) >> 8;
            if (bit(tm, at + 6)) x += local; else if (bit(tm, at + 7)) x += al;
            out[l] = clamp(x) ^ (bit(tm, at + 8) ? 255 : 0);
        }
        std::copy(out, out + 4, tex);
    } else tex[0] = tex[1] = tex[2] = tex[3] = 0;
    auto rgb = [](u32 c, int l) { return (int)(c >> (8 * l) & 255); };
    r.tex_a = tex[3];
    int other[4], local[4];
    const int rs = v.cpu_pixels ? 0 : cp & 3, as = v.cpu_pixels ? 0 : cp >> 2 & 3, ls = cp >> 5 & 3;
    if (v.cpu_pixels) std::copy(p.iter, p.iter + 4, tex);
    const bool sel = bit(cp, 7) ? tex[3] >> 7 : bit(cp, 4);
    for (int l = 0; l < 3; l++) {
        other[l] = rs == 1 ? tex[l] : rs == 2 ? rgb(v.color1, l) : p.iter[l];
        local[l] = sel ? rgb(v.color0, l) : p.iter[l];
    }
    other[3] = as == 1 ? tex[3] : as == 2 ? rgb(v.color1, 3) : p.iter[3];
    local[3] = ls == 1 ? rgb(v.color0, 3) : ls == 2 ? p.z : p.iter[3];
    r.kill = (bit(v.fbzMode, 1) && ((u32)other[2] << 16 | other[1] << 8 | other[0]) == v.chromaKey) || (bit(v.fbzMode, 13) && !(other[3] & 1));
    int c[4];
    for (int l = 0; l < 3; l++) {
        const int m = cp >> 10 & 7, add = cp >> 14 & 3;
        int x = bit(cp, 8) ? 0 : other[l];
        if (bit(cp, 9)) x -= local[l];
        int f = m == 1 ? local[l] : m == 2 ? other[3] : m == 3 ? local[3] : m == 4 ? tex[3] : m == 5 ? tex[l] : 0;
        if (!bit(cp, 13)) f ^= 255;
        x = x * (f + 1) >> 8;
        x += add == 1 ? local[l] : add == 2 ? local[3] : 0;
        c[l] = clamp(x) ^ (bit(cp, 16) ? 255 : 0);
    }
    {
        const int m = cp >> 19 & 7;
        int x = bit(cp, 17) ? 0 : other[3];
        if (bit(cp, 18)) x -= local[3];
        int f = m == 1 || m == 3 ? local[3] : m == 2 ? other[3] : m == 4 ? tex[3] : 0;
        if (!bit(cp, 22)) f ^= 255;
        x = x * (f + 1) >> 8;
        if (bit(cp, 23) || bit(cp, 24)) x += local[3];
        c[3] = clamp(x) ^ (bit(cp, 25) ? 255 : 0);
    }
    const u32 fm = v.fogMode;
    if (bit(fm, 0)) for (int l = 0; l < 3; l++) {
        if (bit(fm, 5)) { c[l] = clamp(c[l] + rgb(v.fogColor, l)); continue; }
        int f = bit(fm, 1) ? 0 : rgb(v.fogColor, l);
        if (!bit(fm, 2)) f -= c[l];
        const int a = (fm >> 3 & 3) == 0 ? fog_a : (fm >> 3 & 3) == 1 ? p.iter[3] : p.z;
        f = f * (a + 1) >> 8;
        c[l] = clamp(bit(fm, 2) ? f : c[l] + f);
    }
    const u32 am = v.alphaMode;
    if (bit(am, 0)) { const int ref = am >> 24, f = am >> 1 & 7; r.afail = !((f & 1 && c[3] < ref) || (f & 2 && c[3] == ref) || (f & 4 && c[3] > ref)); }
    if (bit(am, 4)) {
        int s[3], d[3];
        for (int l = 0; l < 3; l++) {
            const int a = c[3];
            const int fs[8] = {0, a, dst[l], 255, 255, 255 - a, 255 - dst[l], 0}, fd[8] = {0, a, c[l], 255, 255, 255 - a, 255 - c[l], 0};
            const int sf = am >> 8 & 15, df = am >> 12 & 15;
            s[l] = c[l] * (sf < 8 ? fs[sf] : 0) / 255;
            d[l] = dst[l] * (df < 8 ? fd[df] : df == 15 ? c[l] : 0) / 255;
        }
        for (int l = 0; l < 3; l++) c[l] = clamp(s[l] + d[l]);
    }
    std::copy(c, c + 4, r.c);
    return r;
}

int main(int argc, char **argv) {
    const long count = argc > 1 ? atol(argv[1]) : 40000000;
    const int threads = 5;
    struct Tally { long n[4][8] = {}, off[4][2] = {}, sum[4][2] = {}, missing[16] = {}, kills = 0, wrong_kill = 0, exact_kill = 0, afail = 0, wrong_a = 0, close = 0; };
    std::vector<Tally> all(threads);
    std::vector<std::thread> t;
    for (int k = 0; k < threads; k++) t.emplace_back([&, k] {
        std::mt19937 rng(k + 1);
        std::vector<u8> none(16);
        Model m(none.data());
        Tally &q = all[k];
        auto r = [&](int n) { return (int)(rng() % n); };
        auto value = [&] { static const int ends[] = {0, 1, 127, 128, 254, 255}; return r(4) ? r(256) : ends[r(6)]; };
        auto color = [&] { return (u32)value() << 24 | value() << 16 | value() << 8 | value(); };
        for (long i = 0; i < count / threads; i++) {
            g3d_voodoo_regs v{};
            v.fbzColorPath = (rng() & 0x3ffffff) | (r(8) ? 1u << 27 : 0);
            if (r(4)) v.fbzColorPath &= ~(1u << 7);
            v.textureMode = rng() & 0x7ffff000;
            if (r(3)) v.textureMode = (v.textureMode & 0x40000000) | 1u << 18 | 1u << 27 | 1u << 12 | 1u << 21;
            v.fogMode = r(2) ? 0 : 1 | r(32) << 1;
            v.alphaMode = (r(2) ? 0 : 1 << 4 | r(9) << 8 | r(9) << 12) | (r(4) ? 0 : 1 | r(8) << 1 | (u32)value() << 24);
            if ((v.alphaMode >> 8 & 15) == 8) v.alphaMode |= 15 << 8;
            if ((v.alphaMode >> 12 & 15) == 8) v.alphaMode |= 15 << 12;
            v.fbzMode = 1 << 9 | (r(4) ? 0 : 1 << 1) | (r(4) ? 0 : 1 << 13) | r(2) << 8 | r(2) << 11;
            v.color0 = color(); v.color1 = color(); v.fogColor = color() & 0xffffff;
            v.texture_id = r(16) == 0; v.tmuConfig = value(); v.cpu_pixels = !v.texture_id && r(8) == 0;
            Pixel p{{value(), value(), value(), value()}, value(), {value(), value(), value(), value()}, value()};
            switch (r(3)) {                 // a key that has a chance
            case 0: v.chromaKey = p.tex[2] << 16 | p.tex[1] << 8 | p.tex[0]; break;
            case 1: v.chromaKey = p.iter[2] << 16 | p.iter[1] << 8 | p.iter[0]; break;
            default: v.chromaKey = v.color1 & 0xffffff;
            }
            // Fields without a meaning: factors 6, 7 (5 for alpha), both adds, localselect 3
            if ((v.fbzColorPath >> 5 & 3) == 3) v.fbzColorPath &= ~0x60u;
            const bool odd = r(2);
            const int fog = value(), dst[4] = {value(), value(), value(), 255}, x = r(4), y = r(4);
            const Result want = voodoo(v, p, odd, fog, dst);
            const g3d_voodoo_pixel g = g3d_voodoo_map(&v);
            for (int b = 0; b < 16; b++) q.missing[b] += g.missing >> b & 1;
            if (g.missing) continue;
            // A combined alpha a step off half decides the override the other way
            if ((v.fbzColorPath >> 7 & 1) && (g.final1 >> 24 & 3) && abs(want.tex_a * 2 - 255) < 5) { q.close++; continue; }
            for (int s = 0; s < 3; s++) for (int w = 0; w < 4; w++) m.reg[(s == 2 ? 0x18 : 0x20 + 4 * s) + w] = g.comb[s][w];
            m.reg[0x28] = g.final0; m.reg[0x29] = g.final1; m.reg[0x2a] = g.const0; m.reg[0x2b] = g.const1; m.reg[0x2c] = g.fog; m.reg[0x2d] = g.key;
            const u32 tex[2] = {g.texture ? (u32)p.tex[3] << 24 | p.tex[2] << 16 | p.tex[1] << 8 | p.tex[0] : 0, 0};
            const int factor[2] = {g.detail >> 19 & 1 && odd ? 255 - p.factor : p.factor, 0};
            // What is not asked for is random
            int c[8], out[4];
            for (int l = 0; l < 3; l++) { c[l] = g.primary ? p.iter[2 - l] : value(); c[4 + l] = g.z_as_color ? p.z : value(); }
            c[3] = g.primary ? p.iter[3] : value();
            c[7] = g.fog >> 24 & 1 ? fog : value();
            bool kill;
            m.combine(tex, factor, c, out, kill);
            kill = kill && (g.blend >> 1 & 1);
            const int at = (g.final1 >> 24 & 3) + ((g.final0 & 255) != 0);
            const bool exact = (g.final1 >> 24 & 3) == 0;     // the key sees the texture as it is
            q.kills += want.kill; q.wrong_kill += kill != want.kill; q.exact_kill += exact && kill != want.kill;
            const int ref = g.blend >> 24, f = g.blend >> 21 & 7;
            const bool afail = (g.blend >> 20 & 1) && !((f & 1 && out[3] < ref) || (f & 2 && out[3] == ref) || (f & 4 && out[3] > ref));
            q.afail += want.afail; q.wrong_a += afail != want.afail;
            if (g.blend & 1) blend(g.blend, out, dst);
            const int k3 = g.blend & 1 ? 3 : at;
            for (int l = 0; l < 3; l++) { int d = abs(out[l] - want.c[l]); q.n[k3][std::min(d, 7)]++; q.off[k3][out[l] > want.c[l]] += d != 0; }
            // The dither: at most one step of the colour buffer off
            u32 w = pack16(g.blend, out, x, y, false), e = pack16(g.blend, want.c, x, y, false);
            for (int l = 0; l < 3; l++) { static const int sh[3] = {0, 5, 11}, ms[3] = {31, 63, 31}; int d = abs((int)(w >> sh[l] & ms[l]) - (int)(e >> sh[l] & ms[l])); q.sum[k3][0] += d != 0; q.sum[k3][1] += d > 1; }
        }
    });
    for (auto &x : t) x.join();
    Tally s;
    for (auto &a : all) for (size_t i = 0; i < sizeof(Tally) / sizeof(long); i++) ((long *)&s)[i] += ((long *)&a)[i];
    static const char *const name[4] = {"1 multiplication", "2", "3", "and blending"};
    bool ok = true;
    for (int k = 0; k < 4; k++) {
        long n = 0; for (long x : s.n[k]) n += x;
        printf("%-17s %9ld values, off by 0..6, more:", name[k], n);
        for (long x : s.n[k]) printf(" %.4f%%", 100.0 * x / n);
        printf("; in 565 one step %.2f%%, more %.4f%%\n", 100.0 * s.sum[k][0] / n, 100.0 * s.sum[k][1] / n);
        // Beyond two steps it has to be rare, and nothing may be far off
        ok &= s.n[k][7] <= (k == 3 ? n / 100000 : 0) && s.n[k][3] + s.n[k][4] + s.n[k][5] + s.n[k][6] < n / 200;
    }
    printf("undecided overrides %ld; killed %ld, wrong %ld, of these with an unchanged texture %ld; alpha test failed %ld, wrong %ld\nmodes left out:", s.close, s.kills, s.wrong_kill, s.exact_kill, s.afail, s.wrong_a);
    for (int b = 0; b < 9; b++) printf(" %x: %ld", 1 << b, s.missing[b]);
    ok &= s.exact_kill == 0;
    puts(ok ? "\nok" : "\nFAILED");
    return !ok;
}
