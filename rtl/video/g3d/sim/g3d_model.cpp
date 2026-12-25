#include "g3d_model.h"
#include "g3d_voodoo_tex.h"
#include <cstdio>
#include <cstring>
#include <algorithm>
using std::min; using std::max;

namespace g3d {
// ===================================================== floating point
static const u32 SIGN = 0x80000000u, BIG = 0x7f7fffffu;
static int fe(u32 a) { return (a >> 23) & 255; }
static u32 fm(u32 a) { return (a & 0x7fffff) | 0x800000; }

u32 fmul(u32 a, u32 b) {
    u32 s = (a ^ b) & SIGN;
    if (!fe(a) || !fe(b)) return s;
    u64 p = (u64)fm(a) * fm(b);
    int top = p >> 47 & 1, e = fe(a) + fe(b) - 127 + top;
    if (e <= 0) return s;
    if (e >= 255) return s | BIG;
    return s | (u32)e << 23 | (u32)((top ? p >> 24 : p >> 23) & 0x7fffff);
}

u32 fadd(u32 a, u32 b) {
    if ((a & ~SIGN) < (b & ~SIGN)) std::swap(a, b);
    int d = fe(a) - fe(b);
    u64 ma = fe(a) ? (u64)fm(a) << 3 : (u64)(a & 0x7fffff) << 3, mb = fe(b) ? (u64)fm(b) << 3 : 0;
    mb = d > 26 ? 0 : mb >> d;
    if (!fe(a)) ma = 0;
    u64 r = (a ^ b) & SIGN ? ma - mb : ma + mb;
    if (!r) return 0;
    int top = 63 - __builtin_clzll(r);      // 27 after a carry, 26 unchanged
    int e = fe(a) + top - 26;
    if (e <= 0) return 0;
    if (e >= 255) return (a & SIGN) | BIG;
    u32 m = top >= 23 ? r >> (top - 23) : r << (23 - top);
    return (a & SIGN) | (u32)e << 23 | (m & 0x7fffff);
}

u32 i2f(s64 v, int frac) {
    if (!v) return 0;
    u32 s = v < 0 ? SIGN : 0;
    u64 m = v < 0 ? -v : v;
    int top = 63 - __builtin_clzll(m);
    u32 f = top >= 23 ? m >> (top - 23) : m << (23 - top);
    return s | (u32)(127 + top - frac) << 23 | (f & 0x7fffff);
}

s64 f2fix(u32 a, int e) {                   // (a negative value is the ones' complement of its magnitude)
    int sh = fe(a) - e + 9;
    u64 m = fe(a) ? fm(a) : 0;
    if (sh >= 0) m = sh > 35 ? 0 : m << sh; else m = sh < -24 ? 0 : m >> -sh;
    s64 v = a & SIGN ? ~(s64)m : (s64)m;
    return (s64)((u64)v << 28) >> 28;
}

static u32 table_v[2048], table_s[2048];
void load_tables(const char *name) {
    FILE *f = fopen(name, "r");
    if (!f) { perror(name); exit(1); }
    unsigned long long x;
    for (int i = 0; i < 2048; i++) {
        if (fscanf(f, "%llx", &x) != 1) { fprintf(stderr, "short table\n"); exit(1); }
        table_v[i] = x >> 16; table_s[i] = x & 0xffff;
    }
    fclose(f);
}
static u32 table(int n, int i, u32 f, bool rising) {
    u32 d = (u64)table_s[n * 512 + i] * f >> 14;
    return rising ? table_v[n * 512 + i] + d : table_v[n * 512 + i] - d;
}
static u32 pack_half(u32 s, u32 v, int e) {  // v / 2^23 in (1/2, 1], times 2^(e - 127)
    if (!(v >> 23)) { v <<= 1; e--; }
    if (e <= 0) return s;
    if (e >= 255) return s | BIG;
    return s | (u32)e << 23 | (v & 0x7fffff);
}
u32 rcp(u32 a) {
    if (!fe(a)) return (a & SIGN) | BIG;
    return pack_half(a & SIGN, table(0, a >> 14 & 511, a & 0x3fff, false), 254 - fe(a));
}
u32 rsq(u32 a) {
    if (!fe(a)) return BIG;
    int e = fe(a) - 127, odd = e & 1;
    return pack_half(0, table(1, odd << 8 | (a >> 15 & 255), a >> 1 & 0x3fff, false), 127 - ((e - odd) >> 1));
}
u32 flog2(u32 a) {
    s64 v = ((s64)(fe(a) - 127) << 23) + (fe(a) ? table(2, a >> 14 & 511, a & 0x3fff, true) : 0);
    return i2f(v, 23);
}
u32 fexp2(u32 a) {
    // a as s8.23, saturated
    int sh = 127 + 8 - fe(a);               // 1.23 at 2^8 needs no shift of a 32 bit word
    s64 v;
    if (sh <= 0) v = 0xffffffffLL; else v = sh > 31 ? 0 : (s64)(((u64)fm(a) << 8) >> sh);
    if (a & SIGN) v = -v;
    int i = (int)(v >> 23);
    u32 f = v & 0x7fffff;
    u32 m = table(3, f >> 14, f & 0x3fff, true);
    if (m > 0x7fffff) m = 0x7fffff;
    if (127 + i <= 0) return 0;
    if (127 + i >= 255) return BIG;
    return (u32)(127 + i) << 23 | m;
}
u32 c2f(u8 c) { return i2f(c * 257, 16); }
static bool fless(u32 a, u32 b) {           // a < b, both zeros equal
    if (!fe(a)) a = 0;
    if (!fe(b)) b = 0;
    s32 x = a & SIGN ? -(s32)(a & ~SIGN) : (s32)a, y = b & SIGN ? -(s32)(b & ~SIGN) : (s32)b;
    return x < y;
}

// ===================================================== vertex engine
static u32 bits(const u32 w[3], int lo, int n) {
    u64 v = 0;
    for (int i = 0; i < n; i++) v |= (u64)(w[(lo + i) / 32] >> ((lo + i) % 32) & 1) << i;
    return (u32)v;
}
Vertex Model::shade(const u32 in[16][4], const u32 temp0[8][4], int pc, int rel) {
    static const u32 literal[8] = {0, 0x3f800000, 0x3f000000, 0x40000000, 0xbf800000, 0x3e800000, 0x41200000, 0x3b808081};
    Vertex out; memset(&out, 0, sizeof out);
    u32 r[8][4]; memcpy(r, temp0, sizeof r);
    for (int n = 0; n < 512; n++, pc = (pc + 1) & 511) {
        const u32 *w = ucode[pc];
        int op = bits(w, 0, 4), sat = bits(w, 4, 1), di = bits(w, 5, 3), dout = bits(w, 8, 1), mask = bits(w, 9, 4);
        int k = (bits(w, 13, 8) + (bits(w, 21, 1) ? rel : 0)) & 255;
        u32 s[3][4];
        int input = -1;
        for (int o = 0; o < 3; o++) {
            if (bits(w, 22 + 14 * o, 2) == 1) {
                int x = bits(w, 24 + 14 * o, 3);
                if (input >= 0 && input != x) { fprintf(stderr, "program at %d reads two input registers\n", pc); abort(); }
                input = x;
            }
        }
        for (int o = 0; o < 3; o++) {
            int b = 22 + 14 * o, file = bits(w, b, 2), idx = bits(w, b + 2, 3), swz = bits(w, b + 5, 8), neg = bits(w, b + 13, 1);
            for (int l = 0; l < 4; l++) {
                int c = swz >> (2 * l) & 3;
                u32 v = file == 0 ? r[idx][c] : file == 1 ? in[idx][c] : file == 2 ? constant[k][c] : literal[idx];
                s[o][l] = v ^ (neg ? SIGN : 0);
            }
        }
        u32 q[4];
        for (int l = 0; l < 4; l++) q[l] = fmul(s[0][l], s[1][l]);
        if (op == 0) for (int l = 0; l < 4; l++) q[l] = fadd(q[l], s[2][l]);
        else if (op == 1 || op == 2) {
            u32 d = fadd(fadd(q[0], q[1]), fadd(q[2], op == 1 ? 0 : q[3]));
            for (int l = 0; l < 4; l++) q[l] = d;
        } else if (op <= 6) for (int l = 0; l < 4; l++) {
            bool lt = fless(s[0][l], s[1][l]);
            q[l] = op == 3 ? (lt ? s[0][l] : s[1][l]) : op == 4 ? (lt ? s[1][l] : s[0][l]) : (op == 5) == lt ? 0x3f800000 : 0;
            q[l] = fadd(q[l], 0);           // (it goes through the adder)
        } else {
            u32 a = s[0][0], v = op == 7 ? rcp(a) : op == 8 ? rsq(a) : op == 9 ? flog2(a) : fexp2(a);
            for (int l = 0; l < 4; l++) q[l] = v;
        }
        for (int l = 0; l < 4; l++) {
            if (sat) q[l] = q[l] & SIGN ? 0 : fe(q[l]) >= 127 ? 0x3f800000 : q[l];
            if (mask >> l & 1) { r[di][l] = q[l]; if (dout) out.o[di][l] = q[l]; }   // outputs also land in the register
        }
        if (bits(w, 64, 1)) break;
    }
    return out;
}

Vertex Model::fetch(u32 index, const u32 *imm) {
    u32 fmt = reg[0x41];
    int stride = fmt >> 16 & 63;
    u32 addr = reg[0x40] + index * stride * 4;
    int p = 0;
    auto next = [&]() { u32 v = imm ? imm[index * stride + p] : rd32(addr + 4 * p); p++; return v; };
    u32 in[16][4] = {}, temp[8][4] = {};
    const u32 one = 0x3f800000;
    for (int i = 0; i < 8; i++) in[i][3] = one;
    for (int l = 0; l < 4; l++) in[2][l] = one;
    in[3][3] = one;
    for (int l = 0; l < 3 + (int)(fmt & 1); l++) in[0][l] = next();
    if (fmt & 2) for (int l = 0; l < 3; l++) in[1][l] = next();
    for (int c = 0; c < 2; c++)
        if (fmt & (4 << c)) {
            u32 v = next();
            in[2 + c][0] = c2f(v >> 16); in[2 + c][1] = c2f(v >> 8); in[2 + c][2] = c2f(v); in[2 + c][3] = c2f(v >> 24);
        }
    for (int t = 0; t < 2; t++) {
        int n = fmt >> (4 + 2 * t) & 3;
        if (n) for (int l = 0; l < n + 1; l++) in[4 + t][l] = next();
    }
    stats.vertices++;
    return shade(in, temp, reg[0x42] & 511, 0);
}

// Outcodes. Bits 4-0: the clipping planes (near, then x and y at twice the
// view volume). Bits 9-5: outside the view volume itself.
int Model::xoc(const Vertex &v) {
    u32 x = v.o[0][0], y = v.o[0][1], z = v.o[0][2], w = v.o[0][3];
    u32 w2 = fe(w) ? w + (1 << 23) : w;
    int c = 0;
    bool near = (fe(z) && (z & SIGN)) || (w & SIGN) || !fe(w);
    u32 ax = x & ~SIGN, ay = y & ~SIGN, aw = w & ~SIGN, aw2 = w2 & ~SIGN;
    bool wn = (w & SIGN) || !fe(w);
    if (near) c |= 0x21;
    if ((x & SIGN) && (wn || ax > aw2)) c |= 2;
    if (!(x & SIGN) && (wn || ax > aw2)) c |= 4;
    if ((y & SIGN) && (wn || ay > aw2)) c |= 8;
    if (!(y & SIGN) && (wn || ay > aw2)) c |= 16;
    if ((x & SIGN) && !wn && ax > aw) c |= 0x40;
    if (!(x & SIGN) && !wn && ax > aw) c |= 0x80;
    if ((y & SIGN) && !wn && ay > aw) c |= 0x100;
    if (!(y & SIGN) && !wn && ay > aw) c |= 0x200;
    return c;
}

void Model::primitive(const Vertex &a, const Vertex &b, const Vertex &c, const Vertex &prov) {
    stats.triangles++;
    if (reg[6] >> 4 & 1) { triangle(a, b, c, prov); return; }   // screen coordinates only
    int oa = xoc(a), ob = xoc(b), oc = xoc(c);
    if ((oa & ob & oc) >> 5) return;
    int planes = (oa | ob | oc) & 31;
    if (!planes) { triangle(a, b, c, prov); return; }
    stats.clipped++;
    std::vector<Vertex> poly = {a, b, c};
    for (int p = 0; p < 5; p++) {
        if (!(planes >> p & 1)) continue;
        std::vector<Vertex> next;
        for (size_t i = 0; i < poly.size(); i++) {
            const Vertex &u = poly[i], &v = poly[(i + 1) % poly.size()];
            bool iu = !(xoc(u) >> p & 1), iv = !(xoc(v) >> p & 1);
            if (iu) next.push_back(u);
            if (iu != iv) {
                const Vertex &in = iu ? u : v, &out = iu ? v : u;
                u32 A[16][4] = {}, B[8][4] = {};
                static const int from[5] = {0, 2, 3, 4, 5};
                for (int k = 0; k < 5; k++) { memcpy(A[k], in.o[from[k]], 16); memcpy(B[k], out.o[from[k]], 16); }
                Vertex n = shade(A, B, reg[0x43] & 511, p);
                next.push_back(n);
            }
        }
        poly = next;
        if (poly.size() < 3) return;
    }
    for (size_t i = 1; i + 1 < poly.size(); i++) triangle(poly[0], poly[i], poly[i + 1], prov);
}

// ===================================================== triangles
struct Plane { s64 base, dx, dy; };
struct Tri {
    u32 X0, Y0;
    Plane z, w, t[2][4], c[8];
    int ew, et[2], eq[2];                   // exponents of 1/w, of a texture's coordinates, of its divisor q
};
void Model::open_log(const std::string &name) {
    static const char *const kind[4] = {".planes", ".quads", ".texels", ".pixels"};
    for (int i = 0; i < 4; i++) log[i] = fopen((name + kind[i]).c_str(), "w");
}
static s64 sx36(u64 v) { return (s64)(v << 28) >> 28; }
static s64 at(const Plane &p, int x, int y) { return sx36((u64)p.base + (u64)p.dx * x + (u64)p.dy * y); }
// The top 26 bits, inside a quad with 4 bits of fraction
static s64 at26(const Plane &p, int x, int y) {
    u64 v = (at(p, x & ~1, y & ~1) >> 6) + (x & 1 ? p.dx >> 6 : 0) + (y & 1 ? p.dy >> 6 : 0);
    return (s64)(v << 34) >> 38;
}
static bool compare(int f, u32 a, u32 b) { return (f & 1 && a < b) || (f & 2 && a == b) || (f & 4 && a > b); }
static int fix4(u32 a) {                    // to 1/16 pixels, rounded
    int sh = 127 + 15 - fe(a);              // 24 bits hold 16.8
    s64 m = !fe(a) || sh > 24 ? 0 : sh <= 0 ? 0xffffff : fm(a) >> sh;
    s64 v = a & SIGN ? -m : m;
    return (int)((v + 8) >> 4);
}

// The Voodoo's float of 4.12 bits: w is a fraction of 32 bits, `over` one that is 1 or more
static u32 float412(u32 w, bool over) {
    if (over) return 0;
    if (!(w >> 16)) return 0xf001;
    int zeros = __builtin_clz(w);
    return min(0xffffu, ((u32)zeros << 12) + (~(w << zeros) >> 19 & 0xfff) + 1);
}
void Model::triangle(const Vertex &a, const Vertex &b, const Vertex &c, const Vertex &prov, bool grad, bool rect) {
    const Vertex *v[3] = {&a, &b, &c};
    s64 x[3], y[3];
    for (int i = 0; i < 3; i++) {
        x[i] = (s32)((u32)fix4(v[i]->o[1][0]) << 15) >> 15; y[i] = (s32)((u32)fix4(v[i]->o[1][1]) << 15) >> 15;
    }
    s64 dx1 = x[1] - x[0], dy1 = y[1] - y[0], dx2 = x[2] - x[0], dy2 = y[2] - y[0];
    s64 area = dx1 * dy2 - dx2 * dy1;
    int cull = reg[6] & 3;
    if (!area || (!grad && ((cull == 1 && area > 0) || (cull == 2 && area < 0)))) return;
    int sx0 = reg[4] & 0x7ff, sy0 = reg[4] >> 16 & 0x7ff, sx1 = (reg[5] & 0xfff) - 1, sy1 = (reg[5] >> 16 & 0xfff) - 1;
    s64 px0 = (min({x[0], x[1], x[2]}) + 7) >> 4, px1 = (max({x[0], x[1], x[2]}) - 8 - rect) >> 4;
    s64 py0 = (min({y[0], y[1], y[2]}) + 7) >> 4, py1 = (max({y[0], y[1], y[2]}) - 8 - rect) >> 4;
    px0 = max<s64>(px0, sx0); px1 = min<s64>(px1, sx1); py0 = max<s64>(py0, sy0); py1 = min<s64>(py1, sy1);
    if (px0 > px1 || py0 > py1) return;
    stats.drawn++;
    Tri t; memset(&t, 0, sizeof t);
    t.X0 = px0 & ~7; t.Y0 = py0 & ~3;

    // 1 / area as v / 2^23 / 2^shift
    u32 oa = rcp(i2f(area, 0));
    s64 inverse = oa & SIGN ? -(s64)fm(oa) : (s64)fm(oa);
    int shift = 127 - fe(oa);
    s64 fx = (s64)t.X0 * 16 + 8 - x[0], fy = (s64)t.Y0 * 16 + 8 - y[0];
    auto plane = [&](int o, int l, int e, bool flat) {
        s64 f[3];
        for (int i = 0; i < 3; i++) f[i] = f2fix(flat ? prov.o[o][l] : v[i]->o[o][l], e);
        auto low = [](s64 v) { return (s64)((u64)v << 31) >> 31; };           // 33 bits
        s64 d1 = low((f[1] >> 3) - (f[0] >> 3)), d2 = low((f[2] >> 3) - (f[0] >> 3));
        auto over_area = [&](s64 n) { return sx36((u64)(s64)((__int128)n * inverse >> (16 + shift))); };
        s64 gx = over_area(d1 * dy2 - d2 * dy1), gy = over_area(d2 * dx1 - d1 * dx2);
        if (grad) { gx = f[1] & ~7ll; gy = f[2] & ~7ll; }
        return Plane{sx36((u64)f[0] + (u64)(((__int128)gx * fx + (__int128)gy * fy) >> 4)), gx, gy};
    };
    auto top = [&](int o, int l0, int n) {
        int e = 0;
        if (grad) {                         // at the first corner, and the changes to the others
            int g = 0, top = 24;
            for (int l = l0; l < l0 + n; l++) {
                e = max(e, fe(v[0]->o[o][l]));
                for (int i = 1; i < 3; i++) g = max(g, fe(v[i]->o[o][l]));
            }
            for (int l = l0; l < l0 + n; l++) {
                s64 gx = f2fix(v[1]->o[o][l], g) >> 3, gy = f2fix(v[2]->o[o][l], g) >> 3;
                for (s64 c : {gx * dx1 + gy * dy1, gx * dx2 + gy * dy2}) if (u64 m = c < 0 ? ~c : c) top = max(top, 63 - __builtin_clzll(m));
            }
            return (max(e, g + top - 33) + 1) & 255;
        }
        for (int i = 0; i < 3; i++) for (int l = l0; l < l0 + n; l++) e = max(e, fe(v[i]->o[o][l]));
        return e;
    };
    t.z = plane(1, 2, 125, false);
    if (!(reg[7] >> 5 & 1)) t.z.base = sx36(t.z.base + ((s64)((s32)(reg[0xb] << 8) >> 8) << 10));
    t.ew = top(1, 3, 1);
    t.w = plane(1, 3, t.ew, false);
    for (int k = 0; k < 2; k++) {
        u32 mode = reg[0x11 + 4 * k];
        if (!(mode >> 24 & 1)) continue;
        int n = mode >> 25 & 3 || (reg[0x13 + 4 * k] >> 18 & 1) ? 4 : 2;
        t.et[k] = top(4 + k, 0, grad ? 2 : n);
        t.eq[k] = grad ? top(4 + k, 2, 2) : t.et[k];
        for (int l = 0; l < n; l++) t.t[k][l] = plane(4 + k, l, l < 2 ? t.et[k] : t.eq[k], false);
    }
    for (int l = 0; l < 8; l++) {
        Plane k = plane(2 + l / 4, l & 3, 125, !grad && (reg[6] >> 2 & 1) && l != 7);
        t.c[l] = {(k.base >> 12), (k.dx >> 12), (k.dy >> 12)};
    }

    if (log[0]) {
        auto put = [&](int pair, char which, const Plane &k, int shift) {
            const u64 m = (1ull << 36) - 1;
            fprintf(log[0], "%d %c %09llx %09llx %09llx\n", pair, which, (unsigned long long)(k.base << shift & m), (unsigned long long)(k.dx << shift & m), (unsigned long long)(k.dy << shift & m));
        };
        put(0, 'a', t.z, 0); put(0, 'b', t.w, 0);
        for (int k = 0; k < 2; k++) {
            u32 mode = reg[0x11 + 4 * k];
            if (mode >> 24 & 1) for (int l = 0; l < ((mode >> 25 & 3) || (reg[0x13 + 4 * k] >> 18 & 1) ? 4 : 2); l++) put(1 + 2 * k + l / 2, "ab"[l & 1], t.t[k][l], 0);
        }
        for (int l = 0; l < 8; l++) put(5 + l / 2, "ab"[l & 1], t.c[l], 12);
    }

    // Edges, clockwise on the screen
    int o1 = area > 0 ? 1 : 2, o2 = 3 - o1, ring[4] = {0, o1, o2, 0};
    s64 e0[3], ex[3], ey[3];
    for (int i = 0; i < 3; i++) {
        s64 ax = x[ring[i]], ay = y[ring[i]], dx = x[ring[i + 1]] - ax, dy = y[ring[i + 1]] - ay;
        if (rect) dx = dy = 0;              // everywhere inside
        bool inclusive = (dy == 0 && dx >= 0) || dy < 0;
        e0[i] = (dx * ((s64)t.Y0 * 16 + 8 - ay) - dy * ((s64)t.X0 * 16 + 8 - ax) - (inclusive ? 0 : 1)) >> 4;
        ex[i] = -dy; ey[i] = dx;
    }

    // Quads, in tiles of 8x4
    u32 zs = reg[7], st0 = reg[8], st1 = reg[9];
    for (int cx = px0 & ~63; cx <= px1; cx += 64)
        for (int ty = py0 & ~3; ty <= py1; ty += 4)
        for (int tx = max<int>(cx, px0 & ~7); tx <= px1 && tx < cx + 64; tx += 8) {
            bool any = false;
            for (int n = 0; n < 8; n++) {
                int qx = tx + (n & 3) * 2, qy = ty + (n >> 2) * 2, cover[4], count = 0;
                for (int i = 0; i < 4; i++) {
                    int X = qx + (i & 1), Y = qy + (i >> 1);
                    bool in = X >= px0 && X <= px1 && Y >= py0 && Y <= py1;
                    for (int k = 0; k < 3; k++) in = in && e0[k] + ex[k] * (X - (s64)t.X0) + ey[k] * (Y - (s64)t.Y0) >= 0;
                    if (reg[6] >> 6 & 1) in = in && (reg[0xc] >> ((Y & 3) * 8 + (X & 7)) & 1);
                    cover[i] = in; count += in;
                }
                if (!count) continue;
                any = true;
                stats.quads++; stats.pixels += count;
                // Depth and stencil
                u32 newz[4]; bool zwr[4];
                for (int i = 0; i < 4; i++) {
                    if (!cover[i]) { zwr[i] = false; continue; }
                    int X = qx + (i & 1), Y = qy + (i >> 1);
                    s64 zv = at(t.z, X - t.X0, Y - t.Y0);
                    bool neg = zv >> 35 & 1, over = !neg && (zv >> 34 & 1);
                    bool wide16 = zs >> 5 & 1;
                    if (!wide16 && over && (zv >> 16 & 0x3ffff)) { cover[i] = 0; zwr[i] = false; continue; }   // beyond the far plane
                    u32 z = neg ? 0 : over ? 0xffffff : zv >> 10 & 0xffffff;
                    if (wide16) {           // in bits 23-8
                        s32 d = zs >> 6 & 1 ? float412((u32)(zv >> 2), neg || over) : neg ? 0 : over ? 0xffff : zv >> 18 & 0xffff;
                        if (zs >> 7 & 1) d = max(0, min(0xffff, d + (s32)(int16_t)reg[0xb]));
                        z = d << 8;
                    }
                    const u32 with = wide16 && (zs >> 8 & 1) ? reg[0xb] >> 16 << 8 : z;     // what is compared
                    if (!(zs & 1) && !(st0 & 1)) { zwr[i] = false; continue; }
                    u32 za = reg[2] + ((Y >> 2) * (reg[3] & 511) + (X >> 3)) * 128 + ((Y >> 1 & 1) * 4 + (X >> 1 & 3)) * 16 + i * 4;
                    u32 old = rd32(za), oz = old & 0xffffff, os = old >> 24;
                    u32 ref = st0 >> 16 & 255, sm = st1 & 255, wm = st1 >> 8 & 255;
                    bool spass = !(st0 & 1) || compare(st0 >> 1 & 7, ref & sm, os & sm);
                    bool zpass = !(zs & 1) || compare(zs >> 1 & 7, with, oz);
                    int op = !spass ? st0 >> 4 & 7 : !zpass ? st0 >> 7 & 7 : st0 >> 10 & 7;
                    u32 ns = os;
                    switch (op) {           // keep zero replace incr(sat) decr(sat) invert incr(wrap) decr(wrap)
                    case 1: ns = 0; break;
                    case 2: ns = ref; break;
                    case 3: ns = os == 255 ? 255 : os + 1; break;
                    case 4: ns = os ? os - 1 : 0; break;
                    case 5: ns = ~os & 255; break;
                    case 6: ns = (os + 1) & 255; break;
                    case 7: ns = (os - 1) & 255; break;
                    }
                    if (!(st0 & 1)) ns = os;
                    ns = (os & ~wm) | (ns & wm);
                    bool pass = spass && zpass;
                    u32 nz = pass && (zs & 1) && (zs >> 4 & 1) ? z : oz;
                    newz[i] = ns << 24 | nz;
                    zwr[i] = newz[i] != old;
                    // With the alpha test or the combiners' kill, only pixels that pass it change anything, whatever the
                    // stencil's operations for failing pixels do.
                    if (!(reg[0xa] & (1u << 20 | 2))) { if (zwr[i]) wr32(za, newz[i]); zwr[i] = false; }
                    else if (!pass && zwr[i]) { wr32(za, newz[i]); zwr[i] = false; }
                    if (!pass) cover[i] = 0; else stats.zpass++;
                }
                if (log[1] && (cover[0] | cover[1] | cover[2] | cover[3])) fprintf(log[1], "%d %d %x\n", qx, qy, cover[0] | cover[1] << 1 | cover[2] << 2 | cover[3] << 3);
                if (cover[0] | cover[1] | cover[2] | cover[3]) quad_colour(t, qx, qy, cover, newz, zwr);
            }
            if (any) stats.tiles++;
        }
}

// ===================================================== textures
static u32 rgb565(u32 v) { u32 r = v >> 11 & 31, g = v >> 5 & 63, b = v & 31; return (r << 3 | r >> 2) << 16 | (g << 2 | g >> 4) << 8 | (b << 3 | b >> 2); }
u32 Model::texel(int unit, u32 blk, int u, int v, int fmt) {
    int n = (v & 3) * 4 + (u & 3);
    if (fmt >= 16) return voodoo_texel(unit, blk + n * (fmt >= 19 ? 2 : 1), fmt);
    auto b8 = [&](int o) { return (u32)mem[(blk + o) & 0xfffffff]; };
    auto b16 = [&](int o) { return b8(o) | b8(o + 1) << 8; };
    u32 x;
    switch (fmt) {
    case 0: return b16(4 * n) | b16(4 * n + 2) << 16;
    case 1: return 0xff000000 | rgb565(b16(2 * n));
    case 2: { x = b16(2 * n); u32 r = x >> 10 & 31, g = x >> 5 & 31, b = x & 31;
        return (x >> 15 ? 0xff000000 : 0) | (r << 3 | r >> 2) << 16 | (g << 3 | g >> 2) << 8 | (b << 3 | b >> 2); }
    case 3: x = b16(2 * n); return (x >> 12) * 0x11000000 | (x >> 8 & 15) * 0x110000 | (x >> 4 & 15) * 0x1100 | (x & 15) * 0x11;
    case 4: x = b8(n); return 0xff000000 | x * 0x10101;
    case 5: x = b8(n); return x << 24 | 0xffffff;
    case 6: x = b16(2 * n); return (x >> 8) << 24 | (x & 255) * 0x10101;
    case 7: return palette[unit][reg[0x13 + 4 * unit] >> 16 & 3][b8(n)];
    case 11: x = b8(n); return x * 0x01010101u;
    }
    int o = fmt == 8 ? 0 : 8;
    u32 c0 = b16(o), c1 = b16(o + 2), i = b8(o + 4 + (v & 3)) >> (2 * (u & 3)) & 3, a = rgb565(c0), b = rgb565(c1), rgb = 0, alpha = 255;
    bool four = c0 > c1 || fmt != 8;
    if (i == 3 && !four) alpha = 0;
    else for (int k = 0; k < 24; k += 8) {
        u32 p = a >> k & 255, q = b >> k & 255;
        u32 m = i == 0 ? p : i == 1 ? q : !four ? (p + q) >> 1 : ((i == 2 ? 2 * p + q : p + 2 * q) * 171) >> 9;
        rgb |= m << k;
    }
    if (fmt == 9) alpha = (b16(2 * (v & 3)) >> (4 * (u & 3)) & 15) * 17;
    if (fmt == 10) {
        u32 a0 = b8(0), a1 = b8(1);
        u64 code = 0;
        for (int k = 0; k < 6; k++) code |= (u64)b8(2 + k) << (8 * k);
        u32 j = code >> (3 * n) & 7;
        if (j == 0) alpha = a0;
        else if (j == 1) alpha = a1;
        else if (a0 > a1) alpha = (((8 - j) * a0 + (j - 1) * a1) * 2341) >> 14;
        else if (j == 6) alpha = 0;
        else if (j == 7) alpha = 255;
        else alpha = (((6 - j) * a0 + (j - 1) * a1) * 3277) >> 14;
    }
    return alpha << 24 | rgb;
}

// A texel of a Voodoo texture, which starts at byte `at`
static u32 rgb332(u32 v) { u32 r = v >> 5 & 7, g = v >> 2 & 7, b = v & 3; return (r << 5 | r << 2 | r >> 1) << 16 | (g << 5 | g << 2 | g >> 1) << 8 | b * 0x55; }
u32 Model::voodoo_texel(int unit, u32 at, int fmt) {
    auto b8 = [&](u32 o) { return (u32)mem[(at + o) & 0xfffffff]; };
    const u32 *colours = palette[unit][reg[0x13 + 4 * unit] >> 16 & 3];
    u32 x = b8(0), hi = b8(1);
    switch (fmt) {
    case 16: return 0xff000000 | rgb332(x);
    case 7: case 17: return colours[x];
    case 18: return (x >> 4) * 0x11000000 | (x & 15) * 0x111111;
    case 19: return hi << 24 | rgb332(x);
    case 20: case 21: return hi << 24 | (colours[x] & 0xffffff);
    default: return texel(unit, at, 0, 0, fmt);
    }
}

static u32 lerp8(u32 a, u32 b, int f) {
    u32 r = 0;
    for (int k = 0; k < 32; k += 8) {
        int p = a >> k & 255, q = b >> k & 255;
        r |= (u32)((p * 256 + (q - p) * f + 128) >> 8 & 255) << k;
    }
    return r;
}

// `factor` is the quad's, for the combiners: with a Voodoo texture, the
// level's fraction or the detail factor.
void Model::sample(Tri &t, int unit, int qx, int qy, u32 out[4], u32 &factor) {
    static u32 recip[1024]; static bool ready;
    if (!ready) { for (int i = 0; i < 1024; i++) recip[i] = (1u << 30) / (1024 + i); ready = true; }
    u32 mode = reg[0x11 + 4 * unit], base = reg[0x10 + 4 * unit] & 0xffffff8;
    int fmt = mode & 15, lw = mode >> 4 & 15, lh = mode >> 8 & 15, ws = mode >> 12 & 3, wt = mode >> 14 & 3;
    bool maglin = mode >> 16 & 1, minlin = mode >> 17 & 1, cube = mode >> 25 & 1, proj = mode >> 26 & 1;
    int mip = mode >> 18 & 3, maxl = mode >> 20 & 15, bias = (signed char)reg[0x12 + 4 * unit];
    const u32 more = reg[0x13 + 4 * unit];
    const bool voodoo = more >> 1 & 1, own_q = more >> 18 & 1, positive = more >> 21 & 1;
    fmt |= (more & 1) << 4;
    s32 U[4], V[4]; int face[4];
    for (int i = 0; i < 4; i++) {
        int X = qx + (i & 1) - t.X0, Y = qy + (i >> 1) - t.Y0;
        s64 c[4];
        for (int l = 0; l < 4; l++) c[l] = at26(t.t[unit][l], X, Y);
        s64 den, s = c[0], q = c[1]; int de;
        face[i] = 0;
        if (cube) {
            // negative ones as their complement, which is one less
            s64 as = c[0] < 0 ? ~c[0] : c[0], at_ = c[1] < 0 ? ~c[1] : c[1], ar = c[2] < 0 ? ~c[2] : c[2];
            de = 0;
            if (ar >= as && ar >= at_) { den = ar; face[i] = c[2] < 0 ? 5 : 4; s = c[2] < 0 ? ~c[0] : c[0]; q = ~c[1]; }
            else if (at_ >= as) { den = at_; face[i] = c[1] < 0 ? 3 : 2; s = c[0]; q = c[1] < 0 ? ~c[2] : c[2]; }
            else { den = as; face[i] = c[0] < 0 ? 1 : 0; s = c[0] < 0 ? c[2] : ~c[2]; q = ~c[1]; }
        } else if (own_q) { den = c[3]; de = t.et[unit] - t.eq[unit]; }
        else if (proj) { den = c[3]; de = 0; }
        else { den = at26(t.w, X, Y); de = t.et[unit] - t.ew; }
        if (positive && den < 0) s = q = 0;
        if (den <= 0) den = 1;
        if (den > 0x1ffffff) den = 0x1ffffff;
        int n = 63 - __builtin_clzll(den);
        u32 m = den << (24 - n);
        int k = m >> 14 & 1023, f = m >> 4 & 1023;
        u32 r0 = recip[k], r1 = k == 1023 ? 1u << 19 : recip[k + 1];
        s64 R = r0 - ((r0 - r1) * f >> 10);
        auto scale = [&](s64 a, int lg) {
            int sh = 12 + n - de - lg + (cube ? 1 : 0);
            sh = sh < 0 ? 0 : sh > 47 ? 47 : sh;
            return (s32)(u32)((a * R) >> sh);
        };
        U[i] = scale(s, voodoo ? 0 : lw); V[i] = scale(q, voodoo ? 0 : lh);
        if (cube) { U[i] += 128 << lw; V[i] += 128 << lh; }
    }
    auto len = [&](int i, int j) {
        const s32 du = (u32)U[j] - (u32)U[i], dv = (u32)V[j] - (u32)V[i];
        u32 a = du < 0 ? ~du : du, b = dv < 0 ? ~dv : dv;
        u32 hi = max(a, b), lo = min(a, b);
        u64 r = (u64)hi + ((u64)lo * 3 >> 3);
        return (u32)(r > 0x7fffffff ? 0x7fffffff : r);
    };
    // Differences only within one face of a cube
    u32 lx = face[0] == face[1] ? len(0, 1) : face[2] == face[3] ? len(2, 3) : 0;
    u32 ly = face[0] == face[2] ? len(0, 2) : face[1] == face[3] ? len(1, 3) : 0;
    u32 rho = max(lx, ly);
    int k = rho ? 31 - __builtin_clz(rho) : 0;
    int lod = rho ? ((k - 8) << 8) + (int)(((u64)rho << 32 >> k) >> 24 & 255) : -(8 << 8);
    lod += bias * 16;
    factor = 0;
    if (voodoo) {
        const g3d_voodoo::Texture x = {8 - min(lw, lh), lw >= lh, (bool)(more >> 14 & 1), (bool)(more >> 15 & 1),
                                       fmt == 1 || fmt == 2 || fmt == 3 || fmt == 6 || fmt >= 19};
        const int lo = min<int>(more >> 2 & 63, 32) << 6, hi = min<int>(more >> 8 & 63, 32) << 6;
        const bool lin = lod < lo ? maglin : minlin;
        lod = lod < lo ? lo : min(lod, hi);
        factor = lod & 255;
        if (more >> 20 & 1) {
            const u32 d = reg[0xd + unit];
            const int near = ((s32)(d << 18) >> 26) * 256 - lod;           // bias 6.0 signed
            factor = min<u32>(near < 0 ? 0 : (u32)near << (d >> 14 & 7) >> 8, d & 255);
        }
        if ((more >> 19 & 1) && (lod >> 8 & 1)) factor ^= 255;
        const int l = g3d_voodoo::level_of(x, lod >> 8), a = g3d_voodoo::log_width(x, l), b = g3d_voodoo::log_height(x, l);
        for (int i = 0; i < 4; i++) {
            s32 u = U[i] >> l, v = V[i] >> l;
            if (lin) { u = (s32)((u32)u - 128); v = (s32)((u32)v - 128); }
            auto wrap = [&](s32 c, int lg, int how) {
                const s32 size = 1 << lg;
                if (how == 1) return c < 0 ? 0 : c >= size ? size - 1 : c;
                if (how == 2 && (c >> lg & 1)) return ~c & (size - 1);
                return c & (size - 1);
            };
            u32 tx[2][2];
            for (int k = 0; k < 4; k++) {
                const int s = wrap((u >> 8) + (lin ? k & 1 : 0), a, ws), w = wrap((v >> 8) + (lin ? k >> 1 : 0), b, wt);
                // Blocks wrap in the unit's 4 MiB, what is inside of one does not.
                const u32 first = g3d_voodoo::texel_address(x, base, l, s & ~3, w & ~3);
                tx[k >> 1][k & 1] = voodoo_texel(unit, first + g3d_voodoo::texel_offset(x, l, s, w) - g3d_voodoo::texel_offset(x, l, s & ~3, w & ~3), fmt);
            }
            const int fu = lin ? u & 255 : 0, fv = lin ? v & 255 : 0;
            out[i] = lerp8(lerp8(tx[0][0], tx[0][1], fu), lerp8(tx[1][0], tx[1][1], fu), fv);
        }
        return;
    }
    bool magnified = lod <= 0;
    lod = max(0, min(lod, maxl << 8));
    int level = mip == 0 ? 0 : mip == 1 ? (lod + 128) >> 8 : lod >> 8, frac = mip == 2 ? lod & 255 : 0;
    factor = frac;
    if (level > maxl) level = maxl;
    bool linear = magnified ? maglin : minlin;
    u32 result[2][4];
    for (int pass = 0; pass < (frac ? 2 : 1); pass++) {
        int l = level + pass, a = max(lw - l, 0), b = max(lh - l, 0), ba = max(a - 2, 0), bb = max(b - 2, 0);
        int bs = fmt == 0 ? 6 : fmt <= 3 || fmt == 6 || fmt >= 19 ? 5 : fmt == 8 ? 3 : 4;
        int top = max(lw - 2, 0) + max(lh - 2, 0);
        for (int i = 0; i < 4; i++) {
            s32 u = U[i] >> min(l, lw), v = V[i] >> min(l, lh);
            if (linear) { u = (s32)((u32)u - 128); v = (s32)((u32)v - 128); }
            int fu = linear ? u & 255 : 0, fv = linear ? v & 255 : 0;
            u32 tx[2][2];
            auto wrap = [&](s32 c, int lg, int how) {
                s32 size = 1 << lg;
                if (how == 1) return c < 0 ? 0 : c >= size ? size - 1 : c;
                if (how == 2 && (c >> lg & 1)) return ~c & (size - 1);
                return c & (size - 1);
            };
            for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) {
                int uu = wrap((u >> 8) + (linear ? x : 0), a, cube ? 1 : ws), vv = wrap((v >> 8) + (linear ? y : 0), b, cube ? 1 : wt);
                u32 blk = ((vv >> 2) << ba) + (uu >> 2) + (1u << (ba + bb)) + ((u32)face[i] << (top + 1));
                tx[y][x] = texel(unit, base + (blk << bs), uu, vv, fmt);
            }
            result[pass][i] = lerp8(lerp8(tx[0][0], tx[0][1], fu), lerp8(tx[1][0], tx[1][1], fu), fv);
        }
    }
    for (int i = 0; i < 4; i++) out[i] = frac ? lerp8(result[0][i], result[1][i], frac) : result[0][i];
}

// ===================================================== combiners, blending
static int up(int c) { return c + (c >> 7); }
static int map9(int v, int how) {
    int p = v < 0 ? 0 : v;
    switch (how) {
    case 0: return p;
    case 1: return 256 - p;
    case 2: return 2 * p - 256;
    case 3: return 256 - 2 * p;
    case 4: return p - 128;
    case 5: return 128 - p;
    case 6: return v;
    default: return -v;
    }
}
static int clamp9(int v) { return v < -256 ? -256 : v > 256 ? 256 : v; }

void Model::combine(const u32 tex[2], const int factor[2], const int c[8], int out[4], bool &kill) {
    int f[16][4] = {};                  // registers: b g r a
    auto set = [&](int n, u32 argb) { for (int l = 0; l < 4; l++) f[n][l] = up(argb >> (8 * l) & 255); };
    set(1, reg[0x2a]); set(2, reg[0x2b]); set(3, (reg[0x2c] & 0xffffff) | (u32)c[7] << 24);
    set(4, (u32)c[3] << 24 | c[0] << 16 | c[1] << 8 | c[2]); set(5, c[4] << 16 | c[5] << 8 | c[6]);
    set(8, tex[0]); set(9, tex[1]);
    f[12][3] = f[8][3];                 // spare 0 alpha starts as texture 0's
    if (reg[0x29] >> 26 & 1) { f[5][3] = up(factor[0]); f[13][3] = up(factor[1]); }
    const int stages = min(2u, reg[0x29] >> 24 & 3) + 1;
    for (int st = 0; st < stages; st++) {
        const u32 *rs = &reg[st == 2 ? 0x18 : 0x20 + 4 * st];
        u32 ri = rs[0], ai = rs[1], ro = rs[2], ao = rs[3];
        if (st == stages - 1) {         // what the last stage starts with
            if ((reg[0x29] >> 27 & 1) && f[8][3] >= 128) for (int l = 0; l < 3; l++) f[4][l] = f[1][l];
            static const int which[4] = {4, 8, 2, 4};
            auto byte = [](int v) { return v < 0 ? 0 : v > 128 ? v - 1 : v; };
            const u32 key = reg[0x2d];
            const int *kc = f[which[key >> 26 & 3]], ka = byte(f[which[key >> 28 & 3]][3]);
            kill = (key >> 24 & 1) && ((u32)byte(kc[2]) << 16 | byte(kc[1]) << 8 | byte(kc[0])) == (key & 0xffffff);
            kill |= (key >> 25 & 1) && !(ka & 1);
        }
        int in[4][4];                   // A B C D; b g r a
        for (int n = 0; n < 4; n++) {
            int x = ri >> (8 * n) & 255, y = ai >> (8 * n) & 255;
            for (int l = 0; l < 3; l++) in[n][l] = map9(f[x & 15][x & 16 ? 3 : l], x >> 5);
            in[n][3] = map9(f[y & 15][y & 16 ? 3 : 0], y >> 5);
        }
        bool mux_cd = f[12][3] < 128;   // CD where spare 0 alpha is below a half
        auto scale = [&](int v, u32 o) {
            if (o >> 14 & 1) v -= 128;
            int s = o >> 12 & 3;
            return clamp9(s == 1 ? v * 2 : s == 2 ? v * 4 : s == 3 ? v >> 1 : v);
        };
        int ab[4], cd[4], sum[4];
        for (int l = 0; l < 4; l++) { ab[l] = (in[0][l] * in[1][l] + 128) >> 8; cd[l] = (in[2][l] * in[3][l] + 128) >> 8; }
        if (ro >> 16 & 1) { int d = 0; for (int l = 0; l < 3; l++) d += in[0][l] * in[1][l]; ab[0] = ab[1] = ab[2] = (d + 128) >> 8; }
        if (ro >> 17 & 1) { int d = 0; for (int l = 0; l < 3; l++) d += in[2][l] * in[3][l]; cd[0] = cd[1] = cd[2] = (d + 128) >> 8; }
        for (int l = 0; l < 4; l++) {
            u32 o = l == 3 ? ao : ro;
            int e = o >> 24, plus = map9(f[e & 15][e & 16 ? 3 : l == 3 ? 0 : l], e >> 5);
            sum[l] = scale(o >> 15 & 1 ? (mux_cd ? cd[l] : ab[l]) : ab[l] + cd[l] + plus, o);
            ab[l] = scale(ab[l], o); cd[l] = scale(cd[l], o);
        }
        for (int l = 0; l < 4; l++) {
            u32 o = l == 3 ? ao : ro;
            // 0 discards. Texture, colour and spare registers can be written.
            int na = o & 15, nc = o >> 4 & 15, ns = o >> 8 & 15;
            if (na) f[na][l] = ab[l];
            if (nc) f[nc][l] = cd[l];
            if (ns) f[ns][l] = sum[l];
        }
    }
    u32 f0 = reg[0x28], f1 = reg[0x29];
    for (int l = 0; l < 3; l++) f[14][l] = min(256, max(f[12][l], 0) + max(f[5][l], 0));
    auto fin = [&](int b, int l) {
        int v = f[b & 15][b & 16 || l == 3 ? 3 : l];
        v = max(v, 0);
        return b >> 5 & 1 ? 256 - v : v;
    };
    for (int l = 0; l < 3; l++) f[15][l] = (fin(f1 & 255, l) * fin(f1 >> 8 & 255, l) + 128) >> 8;
    for (int l = 0; l < 3; l++) {
        int A = fin(f0 & 255, l), B = fin(f0 >> 8 & 255, l), C = fin(f0 >> 16 & 255, l), D = fin(f0 >> 24, l);
        out[l] = max(0, min(256, C + ((A * (B - C) + 128) >> 8) + D));
    }
    int g = f1 >> 16 & 255;
    out[3] = max(f[g & 15][g & 16 ? 3 : 0], 0);
    if (g >> 5 & 1) out[3] = 256 - out[3];
    for (int l = 0; l < 4; l++) out[l] = out[l] > 128 ? out[l] - 1 : out[l];
}

void blend(u32 mode, int src[4], const int dst[4]) {
    int res[4];
    auto factor = [&](int n, int l) {
        int v = 0;
        switch (n >> 1) {
        case 0: v = 0; break;
        case 1: v = up(src[l]); break;
        case 2: v = up(src[3]); break;
        case 3: v = up(dst[3]); break;
        case 4: v = up(dst[l]); break;
        }
        return n & 1 ? 256 - v : v;
    };
    for (int l = 0; l < 4; l++)
        res[l] = min(255, (src[l] * factor(mode >> 4 & 15, l) + dst[l] * factor(mode >> 8 & 15, l) + 128) >> 8);
    memcpy(src, res, sizeof res);
}
// Dithering adds up to 15/16 of a step. The Voodoo's (mode bit 2) is this
// matrix or, with bit 3, 2 10 14 6 for 2x2 pixels; its scale differs a little.
u32 pack16(u32 mode, const int c[4], int x, int y, bool rgb555) {
    static const int bayer[16] = {0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5};
    static const int bayer2[4] = {2, 10, 14, 6};
    int d = bayer[(y & 3) * 4 + (x & 3)];
    const bool on = mode >> 12 & 1, voodoo = mode >> 2 & 1;
    if (voodoo && (mode >> 3 & 1)) d = bayer2[(y & 1) * 2 + (x & 1)];
    auto five = [&](int v) { return !on ? v >> 3 : voodoo ? (2 * v - (v >> 4) + (v >> 7) + d) >> 4 : (v - (v >> 5) + (d >> 1)) >> 3; };
    auto six = [&](int v) { return !on ? v >> 2 : voodoo ? (4 * v - (v >> 4) + (v >> 6) + d) >> 4 : (v - (v >> 6) + (d >> 2)) >> 2; };
    return rgb555 ? (u32)(c[3] >> 7) << 15 | five(c[2]) << 10 | five(c[1]) << 5 | five(c[0])
                  : (u32)five(c[2]) << 11 | six(c[1]) << 5 | five(c[0]);
}

void Model::quad_colour(Tri &t, int qx, int qy, const int cover[4], const u32 newz[4], const bool zwr[4]) {
    u32 tex[2][4] = {}, factor[2] = {};
    for (int k = 0; k < 2; k++) if (reg[0x11 + 4 * k] >> 24 & 1) sample(t, k, qx, qy, tex[k], factor[k]);
    u32 bl = reg[0xa];
    const int cov = cover[0] | cover[1] << 1 | cover[2] << 2 | cover[3] << 3;
    if (log[2]) {
        fprintf(log[2], "%d %d %x", qx, qy, cov);
        for (int k = 0; k < 2; k++) if (reg[0x11 + 4 * k] >> 24 & 1) {
            for (int i = 0; i < 4; i++) if (cover[i]) fprintf(log[2], " %08x", tex[k][i]);
            fprintf(log[2], " %02x", factor[k]);
        }
        fprintf(log[3], "%d %d %x", qx, qy, cov);
    }
    for (int i = 0; i < 4; i++) {
        if (!cover[i]) continue;
        int X = qx + (i & 1), Y = qy + (i >> 1);
        int c[8];
        for (int l = 0; l < 8; l++) {
            const Plane &k = t.c[l];        // inside a quad with 6 bits of fraction
            const int x = X - t.X0, y = Y - t.Y0;
            int16_t v = ((k.base + k.dx * (x & ~1) + k.dy * (y & ~1)) >> 8) + (x & 1 ? k.dx >> 8 : 0) + (y & 1 ? k.dy >> 8 : 0);
            c[l] = v < 0 ? 0 : v >> 14 & 1 ? 255 : v >> 6 & 255;
        }
        if (reg[0x2c] >> 24 & 1) {          // the fog's alpha from the table
            s64 w = at26(t.w, X - t.X0, Y - t.Y0);  // 1.0 is bit 22, times 2^(ew - 127)
            int sh = t.ew - 117;
            bool over = w < 0 || (w > 0 && (63 - __builtin_clzll(w)) + sh >= 32);
            u32 f = w <= 0 || over ? 0 : (u32)(sh >= 0 ? w << sh : sh < -31 ? 0 : w >> -sh);
            u32 d = float412(f, over), entry = fog_table[d >> 10];
            c[7] = min(255u, (entry & 255) + ((entry >> 8 & 255) * (d >> 2 & 255) >> 10));
        }
        if (log[2]) { fputc(' ', log[2]); for (int l = 7; l >= 0; l--) fprintf(log[2], "%02x", c[l]); }
        int src[4];
        bool kill;
        u32 pair[2] = {tex[0][i], tex[1][i]};
        const int factors[2] = {(int)factor[0], (int)factor[1]};
        combine(pair, factors, c, src, kill);
        if (log[3]) fprintf(log[3], " %02x%02x%02x%02x", src[3], src[2], src[1], src[0]);
        if ((bl >> 1 & 1) && kill) continue;
        // Alpha test
        if ((bl >> 20 & 1) && !compare(bl >> 21 & 7, src[3], bl >> 24)) continue;
        if (zwr[i]) {
            u32 za = reg[2] + ((Y >> 2) * (reg[3] & 511) + (X >> 3)) * 128 + ((Y >> 1 & 1) * 4 + (X >> 1 & 3)) * 16 + i * 4;
            wr32(za, newz[i]);
        }
        bool wide = reg[1] >> 16 & 1, r555 = reg[1] >> 17 & 1;
        u32 ca = (reg[0] & ~15u) + Y * (reg[1] & 0xfff0) + X * (wide ? 4 : 2), old = 0;
        int dst[4];
        if (bl & 1) {
            old = wide ? rd32(ca) : (rd32(ca & ~3u) >> (ca & 2 ? 16 : 0) & 0xffff);
            u32 e = wide ? old : r555 ? 0xff000000 | (rgb565((old & 0x7fe0) << 1 | (old & 31)) & 0xff00ff) | ((old >> 5 & 31) * 0x21 >> 2 & 255) << 8
                               : 0xff000000 | rgb565(old);
            for (int l = 0; l < 4; l++) dst[l] = e >> (8 * l) & 255;
            blend(bl, src, dst);
        }
        int m = bl >> 16 & 15;
        if (wide) {
            u32 v = 0, ms = 0;
            for (int l = 0; l < 4; l++) { v |= (u32)src[l] << (8 * l); if (m >> l & 1) ms |= 0xffu << (8 * l); }
            wr32(ca, (rd32(ca) & ~ms) | (v & ms));
        } else {
            u32 v = pack16(bl, src, X, Y, r555);
            // 16 bit surfaces are written whole: the mask only turns them off
            if (m) { u32 w = rd32(ca & ~3u); w = ca & 2 ? (w & 0xffff) | v << 16 : (w & 0xffff0000) | v; wr32(ca & ~3u, w); }
        }
    }
    if (log[2]) { fputc('\n', log[2]); fputc('\n', log[3]); }
}

// ===================================================== commands
void Model::clear(const u32 *p) {
    u32 flags = p[0] >> 24 & 15;
    int x0 = p[1] & 0xffff, y0 = p[1] >> 16, x1 = p[2] & 0xffff, y1 = p[2] >> 16;
    if (flags & 1) {                        // colour: whole lines of 16 bytes
        bool wide = reg[1] >> 16 & 1;
        u32 v = reg[0x30], a0 = (x0 * (wide ? 4 : 2)) & ~15u, a1 = (x1 * (wide ? 4 : 2) + 15) & ~15u;
        for (int y = y0; y < y1; y++) for (u32 a = a0; a < a1; a += 4) wr32((reg[0] & ~15u) + y * (reg[1] & 0xfff0) + a, v);
    }
    if (flags & 2)                          // depth and stencil: whole tiles
        for (int ty = y0 >> 2; ty < (y1 + 3) >> 2; ty++) for (int tx = x0 >> 3; tx < (x1 + 7) >> 3; tx++)
            for (int i = 0; i < 32; i++) wr32(reg[2] + (ty * (reg[3] & 511) + tx) * 128 + 4 * i, reg[0x31]);
}

void Model::draw(int prim, const std::vector<u32> &index, const u32 *imm, u32) {
    std::vector<Vertex> v;                  // every vertex shaded once per use: the cache must not show
    for (u32 i : index) v.push_back(fetch(i, imm));
    bool last = reg[6] >> 3 & 1;
    size_t n = v.size();
    if (prim == 0) for (size_t i = 0; i + 2 < n; i += 3) primitive(v[i], v[i + 1], v[i + 2], last ? v[i + 2] : v[i]);
    if (prim == 1) for (size_t i = 0; i + 2 < n; i++) {
        const Vertex &pv = last ? v[i + 2] : v[i];
        if (i & 1) primitive(v[i], v[i + 2], v[i + 1], pv); else primitive(v[i], v[i + 1], v[i + 2], pv);
    }
    if (prim == 2) for (size_t i = 1; i + 1 < n; i++) primitive(v[0], v[i], v[i + 1], last ? v[i + 1] : v[i]);
}

// 0 bank 0 of both units' palettes, 4 + bank, 8 + bank: of one unit
void Model::table(int which, int entry, u32 v) {
    if (which == 0) palette[0][0][entry] = palette[1][0][entry] = v;
    else if (which >= 4 && which < 12) palette[(which >> 2) - 1][which & 3][entry] = v;
}
size_t Model::gradients(const u32 *p) {
    const u32 h = p[0];
    Vertex v[3] = {};
    size_t i = 1;
    for (int k = 0; k < 3; k++, i++) { v[k].o[1][0] = i2f((int16_t)p[i], 4); v[k].o[1][1] = i2f((int16_t)(p[i] >> 16), 4); }
    auto group = [&](int o, int l0, int n) { for (int k = 0; k < 3; k++) for (int l = 0; l < n; l++) v[k].o[o][l0 + l] = p[i++]; };
    group(1, 2, 2);
    if (h >> 2 & 1) group(2, 0, 4);
    if (h >> 3 & 1) group(3, 0, 4);
    for (int t = 0; t < 2; t++) if (h >> t & 1) {
        group(4 + t, 0, 3);
        for (int k = 0; k < 3; k++) v[k].o[4 + t][3] = v[k].o[4 + t][2];
    }
    stats.triangles++;
    triangle(v[0], v[1], v[2], v[0], true, h >> 8 & 1);
    return i;
}
size_t Model::pixels(const u32 *p) {
    const u32 h = p[0];
    const int n = h & 1 ? 2 : 1, x = p[1] & 0x7ff, y = p[1] >> 16 & 0x7ff;
    size_t i = 2;
    u32 c[2] = {}, z[2] = {};
    if (h >> 1 & 1) { c[0] = c[1] = p[i++]; if (n == 2) c[1] = p[i++]; }
    if (h >> 2 & 1) { z[0] = p[i] & 0xffff; z[1] = n == 2 ? p[i] >> 16 : z[0]; i++; }
    Vertex v[3] = {};
    for (int k = 0; k < 3; k++) { v[k].o[1][0] = i2f((x + (k == 1 ? n : 0)) * 16 + 8, 4); v[k].o[1][1] = i2f((y + (k == 2)) * 16 + 8, 4); }
    v[0].o[1][2] = i2f(2 * z[0] + 1, 17); v[1].o[1][2] = i2f((s64)z[1] - z[0], 16);
    v[0].o[1][3] = i2f(1, 0);
    for (int l = 0; l < 4; l++) {
        int sh = l == 3 ? 24 : 16 - 8 * l, a = c[0] >> sh & 255, b = c[1] >> sh & 255;
        v[0].o[2][l] = i2f(2 * a + 1, 9); v[1].o[2][l] = i2f(b - a, 8);
    }
    stats.triangles++;
    triangle(v[0], v[1], v[2], v[0], true, true);
    return i;
}

void Model::run(const u32 *c, size_t count) {
    size_t i = 0;
    while (i < count) {
        u32 h = c[i];
        int op = h >> 28;
        if (op == 0) { i++; }
        else if (op == 1) { u32 n = h >> 16 & 0xfff; for (u32 k = 0; k < n; k++) reg[(h + k) & 255] = c[i + 1 + k]; i += 1 + n; }
        else if (op == 2) {                 // vertices in the stream
            u32 n = h & 0xffff; std::vector<u32> ix;
            for (u32 k = 0; k < n; k++) ix.push_back(k);
            draw(h >> 24 & 3, ix, c + i + 1, 0); i += 1 + n * (reg[0x41] >> 16 & 63);
        } else if (op == 3) {               // consecutive vertices in memory
            u32 n = h & 0xffff; std::vector<u32> ix;
            for (u32 k = 0; k < n; k++) ix.push_back(c[i + 1] + k);
            draw(h >> 24 & 3, ix, nullptr, 0); i += 2;
        } else if (op == 4 || op == 5) {    // indices in memory (4) or in the stream (5), 16 bits each
            u32 n = h & 0xffffff; std::vector<u32> ix;
            if (op == 4) for (u32 k = 0; k < n; k++) { u32 a = (c[i + 1] & ~15u) + 2 * k; ix.push_back(rd32(a) >> (a & 2 ? 16 : 0) & 0xffff); }
            else { n &= 0xffff; for (u32 k = 0; k < n; k++) ix.push_back(c[i + 1 + k / 2] >> (k & 1 ? 16 : 0) & 0xffff); }
            draw(h >> 24 & 3, ix, nullptr, 0); i += op == 4 ? 2 : 1 + (n + 1) / 2;
        } else if (op == 6) { clear(c + i); i += 3; }
        else if (op == 7) { fence = c[i + 1]; i += 2; }
        else if (op == 8) {                 // a list in memory
            u32 n = h & 0xffffff; std::vector<u32> l;
            for (u32 k = 0; k < n; k++) l.push_back(rd32((c[i + 1] & ~15u) + 4 * k));
            run(l.data(), l.size()); i += 2;
        } else if (op == 9) { u32 n = h >> 16 & 0xfff; for (u32 k = 0; k < 4 * n; k++) constant[((h & 255) + k / 4) & 255][k & 3] = c[i + 1 + k]; i += 1 + 4 * n; }
        else if (op == 10) { u32 n = h >> 16 & 0xfff; for (u32 k = 0; k < 3 * n; k++) ucode[((h & 511) + k / 3) & 511][k % 3] = c[i + 1 + k]; i += 1 + 3 * n; }
        else if (op == 11 && (h >> 12 & 15) == 2) { u32 n = h >> 16 & 0xfff; for (u32 k = 0; k < n; k++) fog_table[(h + k) & 63] = c[i + 1 + k]; i += 1 + n; }
        else if (op == 12) i += gradients(c + i);
        else if (op == 13) i += pixels(c + i);
        else if (op == 11) { u32 n = h >> 16 & 0xfff; for (u32 k = 0; k < n; k++) table(h >> 12 & 15, (h + k) & 255, c[i + 1 + k]); i += 1 + n; }
        else { fprintf(stderr, "bad command %08x at %zu\n", h, i); abort(); }
    }
}
}
