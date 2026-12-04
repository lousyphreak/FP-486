// Cross-check of the 3D databook model (virge_s3d_model.c) against 86Box's
// own 3D renderer, on what both should draw alike: random triangles set up
// from vertices the way a driver does, Gouraud shaded and textured, with
// and without perspective, at 16 and 24 bpp, with hardware clipping,
// lighting, fog and alpha blending, nearest and bilinear filtering of
// ARGB8888, ARGB4444 and ARGB1555 textures with wrapping.
//
// Left out are the model's deliberate deviations from 86Box (the list at
// the top of virge_s3d_model.c): Z buffering, 8 bpp, the other texel
// formats and filters, borders, fog on Gouraud triangles, fog with source
// alpha, and source alpha in complex reflection. Vertex colours stay
// inside 8-247, so the slightly different handling of colours outside
// 0-255 does not show either.
//
//   virge_s3d_xcheck BIOS_DIR [TRIANGLES] [SEED]
#include "virge_ref.h"
#include "virge_s3d_model.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int tb_s3d_86box;

#define VRAM_BYTES (4u << 20)
#define MMIO 0x71000000u

static uint64_t rng_state;
static uint32_t rnd32(void) {
    rng_state = rng_state * 6364136223846793005ull + 1442695040888963407ull;
    return (uint32_t) (rng_state >> 32);
}
static uint32_t rnd(uint32_t n) { return rnd32() % n; }
static double rndf(double lo, double hi) { return lo + (hi - lo) * (rnd32() / 4294967296.0); }

static struct s3d_model_regs regs;

static void reg(uint32_t off, uint32_t v) {
    ref_mem_write(MMIO + off, 4, v);
    switch (off) {
        case 0xb4d4: regs.z_base = v & 0x3ffff8; break;
        case 0xb4d8: regs.dest_base = v & 0x3ffff8; break;
        case 0xb4dc: regs.clip_lr = v & 0x07ff07ff; break;
        case 0xb4e0: regs.clip_tb = v & 0x07ff07ff; break;
        case 0xb4e4: regs.stride = v & 0x0ff80ff8; break;
        case 0xb4e8: regs.z_stride = v & 0xff8; break;
        case 0xb4ec: regs.tex_base = v & 0x3ffff8; break;
        case 0xb4f0: regs.tex_bdr = v & 0xffffff; break;
        case 0xb4f4: regs.fog = v & 0xffffff; break;
        case 0xb4f8: regs.color0 = v & 0xffffff; break;
        case 0xb4fc: regs.color1 = v & 0xffffff; break;
        case 0xb500: regs.cmd = v; break;
        default:
            regs.tri[(off & 0x7c) >> 2] = off == 0xb504 || off == 0xb508 ? v & 0xfffff :
                                          off == 0xb578 ? v & 0x7ff : off == 0xb57c ? v & 0x87ff07ff : v;
            break;
    }
}

static int32_t fx(double v, int frac) { return (int32_t) lrint(v * (double) (1 << frac)); }

// A plane A(x, y) through three vertices, as registers: the start at the
// bottom vertex, the X delta, and the Y delta along edge 02 (one scan line
// up). 'frac' fraction bits.
struct plane { double a, dx, dy; };
static struct plane plane(const double *x, const double *y, const double *a) {
    double det = (x[1] - x[0]) * (y[2] - y[0]) - (x[2] - x[0]) * (y[1] - y[0]);
    double ddx = ((a[1] - a[0]) * (y[2] - y[0]) - (a[2] - a[0]) * (y[1] - y[0])) / det;
    double ddy = ((x[1] - x[0]) * (a[2] - a[0]) - (x[2] - x[0]) * (a[1] - a[0])) / det;
    double slope02 = (x[2] - x[0]) / (y[0] - y[2]);
    struct plane p = {a[0], ddx, ddx * slope02 - ddy};
    return p;
}

// The X delta steps in the drawing direction.
static struct plane dir_plane(struct plane p, int ltr) {
    if (!ltr) p.dx = -p.dx;
    return p;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s BIOS_DIR [TRIANGLES] [SEED]\n", argv[0]);
        return 2;
    }
    int count = argc > 2 ? atoi(argv[2]) : 2000;
    rng_state = argc > 3 ? strtoull(argv[3], NULL, 0) : 1;
    ref_set_rom_dir(argv[1]);
    ref_init();
    ref_cfg_write(4, 0x03);
    ref_cfg_write(0x30, 0x00);
    ref_io_write(0x3c2, 0x01);
    ref_io_write(0x3d4, 0x38);
    ref_io_write(0x3d5, 0x48);
    ref_io_write(0x3d4, 0x39);
    ref_io_write(0x3d5, 0xa5);
    tb_s3d_86box = 1;

    uint8_t *vram = ref_vram();
    uint8_t *before = malloc(VRAM_BYTES), *expect = malloc(VRAM_BYTES);
    for (uint32_t a = 0; a < VRAM_BYTES; a++) vram[a] = (uint8_t) rnd32();

    int failures = 0, drawn = 0, skipped = 0;
    long pixels = 0;
    for (int n = 0; n < count && failures < 5; n++) {
        int command = (int[]) {0, 1, 2, 5, 6}[rnd(5)];
        int textured = command != 0, persp = command >= 5;
        int bytes = 2 + (int) rnd(2);
        int fmt = textured ? (int) rnd(3) : 0;
        int s = (int) rnd(10);
        int filter = (int[]) {0, 2, 4, 6}[rnd(4)];
        int tb = textured && (command == 1 || command == 5) ? (int) rnd(3) : 0;
        int abc = (int[]) {0, 2, 3}[rnd(3)];
        if (abc == 3 && tb == 0 && (command == 1 || command == 5)) abc = 2;
        int fe = textured && abc != 3 && rnd(3) == 0;
        int hc = rnd(3) == 0;
        // Narrowing a difference down: XC_<FIELD>=value fixes a field.
        const char *e;
        if ((e = getenv("XC_CMD"))) command = atoi(e), textured = command != 0, persp = command >= 5;
        if ((e = getenv("XC_FILTER"))) filter = atoi(e);
        if ((e = getenv("XC_FMT"))) fmt = atoi(e);
        if ((e = getenv("XC_ABC"))) abc = atoi(e);
        if ((e = getenv("XC_TB"))) tb = atoi(e);
        if ((e = getenv("XC_FE"))) fe = atoi(e);
        if ((e = getenv("XC_HC"))) hc = atoi(e);
        if ((e = getenv("XC_BYTES"))) bytes = atoi(e);
        // A flat texture's rows are the source stride apart, which must
        // hold 2^s texels in whole quadwords.
        if ((filter & 4) && (fmt == 0 ? 4 : 2) << s < 8) s = 3;

        // Vertices: integer Y, X with 1/1024 pixel steps; 0 is the bottom.
        double x[3], y[3];
        y[0] = 130 + rnd(350);
        y[1] = y[0] - rnd(60);
        y[2] = y[1] - 1 - rnd(60);
        for (int i = 0; i < 3; i++) x[i] = rnd(600 * 1024) / 1024.0;
        double x02_at_1 = x[0] + (x[2] - x[0]) * (y[0] - y[1]) / (y[0] - y[2]);
        int ltr = x02_at_1 < x[1];
        double c[4][3], z[3], u[3], v[3], w[3], d[3];
        for (int i = 0; i < 3; i++) {
            for (int k = 0; k < 4; k++) c[k][i] = rndf(8, 247);
            z[i] = rndf(0, 60000);
            double size = (double) (1 << s);
            double tu = rndf(-2 * size, 2 * size), tv = rndf(-2 * size, 2 * size);
            w[i] = rndf(0.25, 1.0);
            u[i] = persp ? tu * w[i] * 256.0 : tu * (double) (1 << (27 - s));
            v[i] = persp ? tv * w[i] * 256.0 : tv * (double) (1 << (27 - s));
            d[i] = rndf(0, 11);
        }

        // Steep planes overshoot 0-255 (or overflow 86Box's 32-bit products)
        // on pixels just outside the exact triangle: leave those out.
        {
            struct plane pd0 = plane(x, y, d), pu0 = plane(x, y, u), pv0 = plane(x, y, v);
            int steep = fabs(pd0.dx) > 0.4 || fabs(pd0.dy) > 0.4 || fabs(pu0.dx) > 6e7 || fabs(pv0.dx) > 6e7;
            for (int k = 0; k < 4; k++) {
                struct plane pc0 = plane(x, y, c[k]);
                steep |= fabs(pc0.dx) > 3 || fabs(pc0.dy) > 3;
            }
            if (getenv("XC_SHOW") && n == atoi(getenv("XC_SHOW")))
                for (int i = 0; i < 3; i++)
                    fprintf(stderr, "v%d (%.3f, %.0f) b %.1f g %.1f r %.1f a %.1f\n", i, x[i], y[i], c[0][i], c[1][i],
                            c[2][i], c[3][i]);
            if (steep) {
                skipped++;
                continue;
            }
        }
        uint32_t dest_stride = (uint32_t) ((640 * bytes + 7) & ~7);
        uint32_t dest_base = rnd(256) * 8;
        uint32_t tex_bytes = fmt == 0 ? 4 : 2;
        uint32_t tex_base = 0x200000 + rnd(1024) * 8;
        uint32_t cl = rnd(600), cr = cl + rnd(600), ct = rnd(480), cb = ct + rnd(480);
        reg(0xb4d4, 0x380000);
        reg(0xb4d8, dest_base);
        reg(0xb4dc, (cl << 16) | (cr > 2047 ? 2047 : cr));
        reg(0xb4e0, (ct << 16) | (cb > 2047 ? 2047 : cb));
        reg(0xb4e4, (dest_stride << 16) | ((tex_bytes << s) & 0xff8));
        reg(0xb4e8, 1280);
        reg(0xb4ec, tex_base);
        reg(0xb4f0, rnd32() & 0xffffff);
        reg(0xb4f4, rnd32() & 0xffffff);
        reg(0xb4f8, rnd32() & 0xffffff);
        reg(0xb4fc, rnd32() & 0xffffff);
        reg(0xb504, rnd(16) << (16 - s > 0 ? 16 - s : 0));
        reg(0xb508, rnd(16) << (16 - s > 0 ? 16 - s : 0));
        struct plane pw = dir_plane(plane(x, y, w), ltr), pd = dir_plane(plane(x, y, d), ltr);
        struct plane pu = dir_plane(plane(x, y, u), ltr), pv = dir_plane(plane(x, y, v), ltr);
        struct plane pz = dir_plane(plane(x, y, z), ltr), pc[4];
        for (int k = 0; k < 4; k++) pc[k] = dir_plane(plane(x, y, c[k]), ltr);
        reg(0xb50c, (uint32_t) fx(pw.dx, 19));
        reg(0xb510, (uint32_t) fx(pw.dy, 19));
        reg(0xb514, (uint32_t) fx(pw.a, 19));
        reg(0xb518, (uint32_t) fx(pd.dx, 27));
        reg(0xb51c, (uint32_t) lrint(pv.dx));
        reg(0xb520, (uint32_t) lrint(pu.dx));
        reg(0xb524, (uint32_t) fx(pd.dy, 27));
        reg(0xb528, (uint32_t) lrint(pv.dy));
        reg(0xb52c, (uint32_t) lrint(pu.dy));
        reg(0xb530, (uint32_t) fx(pd.a, 27));
        reg(0xb534, (uint32_t) lrint(pv.a));
        reg(0xb538, (uint32_t) lrint(pu.a));
        // Colours: 0 blue, 1 green, 2 red, 3 alpha.
        reg(0xb53c, ((uint32_t) fx(pc[1].dx, 7) << 16) | ((uint32_t) fx(pc[0].dx, 7) & 0xffff));
        reg(0xb540, ((uint32_t) fx(pc[3].dx, 7) << 16) | ((uint32_t) fx(pc[2].dx, 7) & 0xffff));
        reg(0xb544, ((uint32_t) fx(pc[1].dy, 7) << 16) | ((uint32_t) fx(pc[0].dy, 7) & 0xffff));
        reg(0xb548, ((uint32_t) fx(pc[3].dy, 7) << 16) | ((uint32_t) fx(pc[2].dy, 7) & 0xffff));
        reg(0xb54c, ((uint32_t) fx(pc[1].a, 7) << 16) | ((uint32_t) fx(pc[0].a, 7) & 0xffff));
        reg(0xb550, ((uint32_t) fx(pc[3].a, 7) << 16) | ((uint32_t) fx(pc[2].a, 7) & 0xffff));
        reg(0xb554, (uint32_t) fx(pz.dx, 15));
        reg(0xb558, (uint32_t) fx(pz.dy, 15));
        reg(0xb55c, (uint32_t) fx(pz.a, 15));
        reg(0xb560, (uint32_t) fx((x[2] - x[1]) / (y[1] - y[2]), 20));
        reg(0xb564, (uint32_t) fx(x[1], 20));
        reg(0xb568, y[0] > y[1] ? (uint32_t) fx((x[1] - x[0]) / (y[0] - y[1]), 20) : 0);
        reg(0xb56c, (uint32_t) fx(x[0], 20));
        reg(0xb570, (uint32_t) fx((x[2] - x[0]) / (y[0] - y[2]), 20));
        reg(0xb574, (uint32_t) fx(x[0], 20));
        reg(0xb578, (uint32_t) y[0]);
        uint32_t cmd = 0x80000000u | ((uint32_t) command << 27) | (3u << 24) | ((uint32_t) abc << 18) |
                       ((uint32_t) fe << 17) | ((uint32_t) tb << 15) | ((uint32_t) filter << 12) |
                       ((uint32_t) s << 8) | ((uint32_t) fmt << 5) | ((uint32_t) (bytes - 1) << 2) |
                       (1u << 26) | ((uint32_t) hc << 1);
        reg(0xb57c, ((uint32_t) ltr << 31) | ((uint32_t) (y[0] - y[1]) << 16) | (uint32_t) (y[1] - y[2]));

        memcpy(before, vram, VRAM_BYTES);
        reg(0xb500, cmd);
        memcpy(expect, vram, VRAM_BYTES);
        memcpy(vram, before, VRAM_BYTES);
        s3d_model_draw(vram, &regs);
        int bad = 0, changed = 0;
        for (uint32_t a = 0; a < VRAM_BYTES; a++) {
            if (expect[a] != before[a]) changed++;
            if (vram[a] != expect[a]) {
                if (bad < 4)
                    fprintf(stderr, "  triangle %d: VRAM %06x model %02x 86Box %02x (was %02x)\n", n, a,
                            vram[a], expect[a], before[a]);
                bad++;
            }
        }
        pixels += changed / bytes;
        if (changed) drawn++;
        if (bad) {
            fprintf(stderr, "triangle %d (cmd %08x): %d bytes differ\n", n, cmd, bad);
            failures++;
        }
        memcpy(vram, expect, VRAM_BYTES);
    }
    printf("%s: %d triangles (%d too steep), %d drew, about %ld pixels, %d differ\n", failures ? "FAIL" : "PASS",
           count, skipped, drawn, pixels, failures);
    return failures ? 1 : 0;
}
