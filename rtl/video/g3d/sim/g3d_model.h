// Bit-exact software model of the G3D core. It takes the same command stream
// as the hardware and leaves the same memory behind. It has no caches and no
// pipelines: triangles are drawn one after the other, pixel by pixel.
#pragma once
#include <cstdint>
#include <cstdio>
#include <string>
#include <cstdlib>
#include <vector>

namespace g3d {
typedef uint32_t u32; typedef int32_t s32; typedef uint64_t u64; typedef int64_t s64; typedef uint8_t u8;

// Floating point as the hardware does it: no denormals, no NaN, truncated.
u32 fmul(u32 a, u32 b);
u32 fadd(u32 a, u32 b);
u32 i2f(s64 v, int frac);                   // v / 2^frac
s64 f2fix(u32 a, int e);                    // a * 2^(32 - (e - 127)) mod 2^36, sign extended
u32 rcp(u32 a);
u32 rsq(u32 a);
u32 flog2(u32 a);
u32 fexp2(u32 a);
u32 c2f(u8 c);
void load_tables(const char *sfu_mem);

struct Vertex { u32 o[8][4]; };
struct Quad4 { u32 px[4]; };

// Of one pixel, colours are b g r a. mode is register 0A.
void blend(u32 mode, int src[4], const int dst[4]);                 // src: the result, too
u32 pack16(u32 mode, const int c[4], int x, int y, bool rgb555);     // dithered

struct Stats {
    u64 vertices, triangles, drawn, clipped, pixels, zpass, quads, tiles;
};

struct Model {
    u8 *mem;                                // 256 MiB of device addresses
    u32 reg[256] = {};
    u32 constant[256][4] = {};
    u32 ucode[512][3] = {};
    u32 palette[2][4][256] = {};            // unit, bank, entry
    u32 fog_table[64] = {};
    u32 fence = 0;
    Stats stats = {};
    FILE *log[4] = {};                      // planes, quads, texels and colours, pixels: see g3d_log.sv
    void open_log(const std::string &name);
    explicit Model(u8 *m) : mem(m) {}
    void run(const u32 *cmd, size_t count);
    Vertex shade(const u32 in[16][4], const u32 temp[8][4], int pc, int rel);

private:
    void draw(int prim, const std::vector<u32> &index, const u32 *imm, u32 first_imm);
    Vertex fetch(u32 index, const u32 *imm);
    void primitive(const Vertex &a, const Vertex &b, const Vertex &c, const Vertex &prov);
    // With `grad`, a has the values at the first corner, b and c their changes along x and y.
    void triangle(const Vertex &a, const Vertex &b, const Vertex &c, const Vertex &prov, bool grad = false, bool rect = false);
    size_t gradients(const u32 *p);         // commands 12 and 13; returns their dwords
    size_t pixels(const u32 *p);
    void clear(const u32 *p);
    void table(int which, int entry, u32 v);
    void quad_colour(struct Tri &t, int qx, int qy, const int cover[4], const u32 newz[4], const bool zwr[4]);
public:
    // tex and factor: of the units, c: primary r g b a, secondary r g b, fog
    void combine(const u32 tex[2], const int factor[2], const int c[8], int out[4], bool &kill);
private:
    void sample(struct Tri &t, int unit, int qx, int qy, u32 out[4], u32 &factor);
    u32 texel(int unit, u32 blk, int u, int v, int fmt);
    u32 voodoo_texel(int unit, u32 at, int fmt);
    u32 rd32(u32 a) { a &= 0xffffffc; return *(u32 *)(mem + a); }
    void wr32(u32 a, u32 v) { a &= 0xffffffc; *(u32 *)(mem + a) = v; }
    int xoc(const Vertex &v);
};
}
