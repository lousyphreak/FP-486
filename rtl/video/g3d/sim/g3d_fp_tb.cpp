// The arithmetic units against the model's functions, and those against the
// host's floating point.
#include "Vg3d_fp_tb.h"
#include "g3d_model.h"
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>
#include <random>
using namespace g3d;
static float f(u32 u) { float x; memcpy(&x, &u, 4); return x; }
int main(int, char **argv) {
    load_tables(argv[1]);
    Vg3d_fp_tb t;
    std::mt19937_64 rng(1);
    struct In { u32 a, b; s64 v; int frac, e, op; };
    std::deque<In> q;
    long bad[6] = {}; double worst[4] = {};
    for (int n = 0; n < 2000000; n++) {
        In i;
        u64 r = rng(), r2 = rng();
        i.a = (u32)r; i.b = (u32)(r >> 32);
        int kind = r2 & 7;
        if (kind < 4) { i.a = (i.a & 0x807fffff) | (u32)(100 + (r2 >> 8 & 63)) << 23; i.b = (i.b & 0x807fffff) | (u32)((i.a >> 23 & 255) + (int)(r2 >> 16 & 31) - 15) << 23; }
        if (kind == 0) i.b = i.a ^ 0x80000000u ^ (u32)(r2 >> 60);
        if (kind == 5) i.a &= 0x80000000;
        i.v = (s64)(rng() << 28) >> 28 >> (r2 >> 24 & 31) ; i.frac = r2 >> 32 & 15; i.e = (i.a >> 23 & 255) + (int)(r2 >> 40 & 63) - 40; i.e &= 255; i.op = r2 >> 48 & 3;
        t.a = i.a; t.b = i.b; t.v = i.v & 0xfffffffffLL; t.frac = i.frac; t.e = i.e; t.op = i.op;
        t.clk = 0; t.eval(); t.clk = 1; t.eval();
        q.push_front(i); if (q.size() > 12) q.pop_back();
        if (q.size() < 12) continue;
        bad[0] += t.mul != fmul(q[3].a, q[3].b);
        bad[1] += t.add != fadd(q[4].a, q[4].b);
        bad[2] += t.i2f != i2f(q[2].v, q[2].frac);
        bad[3] += (t.fix ^ (u64)f2fix(q[1].a, q[1].e)) << 28 != 0;
        bad[4] += t.rcp != rcp(q[4].a);
        const In &s = q[8];
        u32 want = s.op == 0 ? rcp(s.a) : s.op == 1 ? rsq(s.a) : s.op == 2 ? flog2(s.a) : fexp2(s.a);
        if (t.sfu != want && bad[5]++ < 5) printf("op %d a %08x: %08x, not %08x\n", s.op, s.a, t.sfu, want);
        if (kind < 4) {
            double a = f(i.a);
            worst[0] = std::max(worst[0], fabs(f(rcp(i.a)) * a - 1));
            worst[1] = std::max(worst[1], fabs(f(rsq(i.a)) * sqrt(fabs(a)) - 1));
            worst[2] = std::max(worst[2], fabs(f(flog2(i.a)) - log2(fabs(a))));
            if (fabs(a) < 100) worst[3] = std::max(worst[3], fabs(f(fexp2(i.a)) / exp2(a) - 1));
        }
    }
    printf("mismatches: mul %ld add %ld i2f %ld fix %ld rcp %ld functions %ld\n", bad[0], bad[1], bad[2], bad[3], bad[4], bad[5]);
    printf("largest errors: 1/x 2^%.1f, 1/sqrt 2^%.1f, log2 2^%.1f, 2^x 2^%.1f\n", log2(worst[0]), log2(worst[1]), log2(worst[2]), log2(worst[3]));
    for (long b : bad) if (b) return 1;
}
