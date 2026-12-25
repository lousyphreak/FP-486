// Records scenes, random state and the benchmarks for the board, with what
// the model makes of them: g3d_record g3d_sfu.mem file [random scenes].
// dos/g3dtest.c replays the file on the real core and compares.
//
// The file, all dwords: "G3DR", the number of tests, then for each
//   name (16 bytes), width, height, bits per pixel, colour address
//   uploads: address, dwords, data; until an address of 0. Bit 31 of the
//   dwords: they are all 0 and not in the file
//   the commands before the measured part: dwords, data (they end with fence 1)
//   the measured ones: dwords, data (fence 2)
//   checks: address, dwords, CRC-32; until an address of 0
//   pixels, triangles, vertices of the measured part
#include "g3d_bench.h"
#include <cstdio>
#include <sys/mman.h>
using namespace g3d;
static const u32 LOW = 0xe400000, HIGH = 0x10000000;
static FILE *out;
static u32 written;
static void put(u32 v) { fwrite(&v, 4, 1, out); written += 4; }
static void put(const u32 *p, u32 n) { fwrite(p, 4, n, out); written += 4 * n; }

static u32 crc(const u8 *p, u32 n) {
    static u32 table[256];
    if (!table[1]) for (u32 i = 0; i < 256; i++) { u32 c = i; for (int k = 0; k < 8; k++) c = c & 1 ? c >> 1 ^ 0xedb88320 : c >> 1; table[i] = c; }
    u32 c = ~0u;
    while (n--) c = table[(c ^ *p++) & 255] ^ c >> 8;
    return ~c;
}
static u8 *memory() { return (u8 *)mmap(nullptr, 1 << 28, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0); }

static bool record(const std::string &name, int bpp, const Draw &setup, const Draw &draw, bool scene) {
    u8 *a = memory(), *b = memory();
    Scene s(a);
    s.bpp = bpp;
    if (bpp == 32) s.h = 400;
    setup(s);
    if (scene) g3d_expand_depth(s.o(), 0, 0, s.w, s.h);
    g3d_fence(s.o(), 1); s.out.flush(&s.out);
    // All the state, as the test before it left some
    std::vector<u32> first = {1u << 28 | 0x44u << 16}, second;
    first.resize(first.size() + 0x44);
    for (u32 at = 0; at < 256; at += 64) { first.push_back(9u << 28 | 64u << 16 | at); first.resize(first.size() + 256); }
    first.push_back(11u << 28 | 256u << 16); first.resize(first.size() + 256);
    first.insert(first.end(), s.cmd.begin(), s.cmd.end()); s.cmd.clear();
    if (draw) draw(s);
    g3d_fence(s.o(), 2); s.out.flush(&s.out); second.swap(s.cmd);

    char title[16] = {};
    snprintf(title, sizeof title, "%s", name.c_str());
    fwrite(title, 16, 1, out); written += 16;
    put(s.w); put(s.h); put(bpp); put(s.color);
    // What is not uploaded is different here and there: it must not matter
    std::mt19937 rng(1);
    for (u32 i = LOW; i < HIGH; i += 4) *(u32 *)(b + i) = rng();
    const u32 *w = (const u32 *)a;
    for (u32 i = 0xe600000 / 4, end = (s.heap + 3) / 4; i < end;) {
        u32 n = 0;
        while (i + n < end && !w[i + n]) n++;
        if (n >= 64 || i + n == end) { put(4 * i); put(n | 1u << 31); i += n; continue; }
        // up to the next long run of zeros
        u32 zeros = 0;
        for (n = 0; i + n < end && zeros < 64; n++) zeros = w[i + n] ? 0 : zeros + 1;
        if (zeros == 64) n -= 64;
        put(4 * i); put(n); put(w + i, n); i += n;
    }
    memcpy(b + 0xe600000, a + 0xe600000, (s.heap - 0xe600000 + 3) & ~3u);
    put(0);
    put(first.size()); put(first.data(), first.size());
    put(second.size()); put(second.data(), second.size());
    Model m(a), n(b);
    for (auto &v : n.reg) v = rng();
    for (auto &v : n.constant) for (u32 &c : v) c = rng() & 0xbfffffff;
    for (auto &u : n.palette) for (auto &b : u) for (auto &v : b) v = rng();
    m.run(first.data(), first.size());
    n.run(first.data(), first.size());
    const Stats before = m.stats;
    m.run(second.data(), second.size());
    n.run(second.data(), second.size());
    bool ok = true;
    auto check = [&](u32 at, u32 bytes) {
        u32 x = crc(a + at, bytes);
        ok &= x == crc(b + at, bytes);
        put(at); put(bytes / 4); put(x);
    };
    check(s.color, s.h * s.pitch());
    if (scene) check(s.depth, (s.h + 3) / 4 * ((s.w + 7) / 8) * 128);
    put(0);
    const Stats &t = draw ? m.stats : before, z = draw ? before : Stats{};
    put(t.pixels - z.pixels); put(t.triangles - z.triangles); put(t.vertices - z.vertices);
    if (!ok) printf("%s depends on something that nothing sets\n", name.c_str());
    munmap(a, 1 << 28); munmap(b, 1 << 28);
    return ok;
}

int main(int argc, char **argv) {
    load_tables(argv[1]);
    out = fopen(argv[2], "wb");
    int randoms = argc > 3 ? atoi(argv[3]) : 20;
    auto list = benchmarks();
    put(0x52443347); put(3 + randoms + list.size());
    int bad = 0;
    bad += !record("lit", 16, scene_lit, nullptr, true);
    bad += !record("textured", 16, scene_textured, nullptr, true);
    bad += !record("effects", 16, scene_effects, nullptr, true);
    for (int i = 0; i < randoms; i++) bad += !record("random" + std::to_string(i), 16, [=](Scene &s) { scene_random(s, i, 20, 40); }, nullptr, true);
    for (auto &b : list) bad += !record(b.name, b.bpp, b.setup, b.draw, false);
    fclose(out);
    printf("%s: %.1f MB\n", argv[2], written / 1e6);
    return bad;
}
