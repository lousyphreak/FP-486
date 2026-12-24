/* The demo on a PC: the same scenes, set up by the same code, with every
 * register write going to the bit-exact model of the core's 3D unit
 * (rtl/video/virge/sim/virge_s3d_model.c).
 *
 *   decel-host FIRST LAST STEP OUTPUT.ppm%05d     pictures
 *   decel-host FIRST LAST STEP -                  raw RGB video to stdout
 *   decel-host FIRST LAST STEP =                  only the load of each frame
 *
 *   decel-host textures FILE                      the textures, for the DOS program
 *
 * WARM=n runs n frames before FIRST, for the scenes with feedback. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "scenes.h"
#include "virge_s3d_model.h"

u8 host_vram[VRAM_SIZE];
static struct s3d_model_regs regs;
static u32 r2d[0x200];
static int shown = -1;
static u32 writes, commands, fills;

static void fill_2d(void)
{
    u32 cmd = r2d[0xa500 - 0xa400 >> 2], base = regs.dest_base, stride = regs.stride >> 16 & 0xff8, color = r2d[0xa4f4 - 0xa400 >> 2];
    u32 rwh = r2d[0xa504 - 0xa400 >> 2], at = r2d[0xa50c - 0xa400 >> 2];
    int w = (rwh >> 16 & 2047) + 1, h = rwh & 2047, x = at >> 16 & 2047, y = at & 2047, i, j, bytes = (cmd >> 2 & 7) + 1;
    for (j = 0; j < h; j++)
        for (i = 0; i < w * bytes; i++)
            host_vram[(base + (y + j) * stride + x * bytes + i) & 0x3fffff] = color >> 8 * (i % bytes);
    fills += w * h;
}

void hw_write(u32 o, u32 v)
{
    writes++;
    if (o >= 0xa4d4 && o < 0xa580) {
        r2d[o - 0xa400 >> 2] = v;
        if (o == 0xa4d8) regs.dest_base = v & 0x3ffff8;
        if (o == 0xa4e4) regs.stride = v & 0x0ff80ff8;
        if (o == 0xa500) { regs.cmd = v; if (!(v & 1)) fill_2d(); }
        return;
    }
    switch (o) {
        case 0xb4d4: regs.z_base = v & 0x3ffff8; return;
        case 0xb4d8: regs.dest_base = v & 0x3ffff8; return;
        case 0xb4dc: regs.clip_lr = v & 0x07ff07ff; return;
        case 0xb4e0: regs.clip_tb = v & 0x07ff07ff; return;
        case 0xb4e4: regs.stride = v & 0x0ff80ff8; return;
        case 0xb4e8: regs.z_stride = v & 0xff8; return;
        case 0xb4ec: regs.tex_base = v & 0x3ffff8; return;
        case 0xb4f0: regs.tex_bdr = v & 0xffffff; return;
        case 0xb4f4: regs.fog = v & 0xffffff; return;
        case 0xb4f8: regs.color0 = v & 0xffffff; return;
        case 0xb4fc: regs.color1 = v & 0xffffff; return;
        case 0xb500: regs.cmd = v; return;
    }
    if (o > 0xb500 && o <= 0xb57c) {
        int i = o - 0xb500 >> 2;
        if (i <= 2) v &= 0xfffff;
        if (i == 30) v &= 0x7ff;
        if (i == 31) v &= 0x87ff07ff;
        regs.tri[i] = v;
        if (i == 31) {
            if (!(regs.cmd & 1)) { fprintf(stderr, "a triangle without its state\n"); abort(); }
            commands++;
            s3d_model_draw(host_vram, &regs);
        }
        return;
    }
    fprintf(stderr, "write to %x\n", o);
    abort();
}
void host_flip(u32 base) { shown = base; }

int main(int argc, char **argv)
{
    int first = atoi(argv[1]), last = atoi(argv[2]), step = argc > 3 ? atoi(argv[3]) : 1, f, warm = getenv("WARM") ? atoi(getenv("WARM")) : 0;
    static u8 picture[SW * SH * 3];
    if (getenv("NOSTATS")) show_stats = 0;
    setup_tables();
    if (virge_init() || find_textures()) return 1;
    if (argc == 3) {
        FILE *o = fopen(argv[2], "wb");
        if (!o) return 1;
        for (f = 0; f < TX_COUNT; f++) fwrite(textures[f].data, 1, textures[f].bytes, o);
        return fclose(o);
    }
    if (build_scenes()) return 1;
    ring_ready = !getenv("NORING") && !ring_init();
    for (f = first - warm < 0 ? 0 : first - warm; f <= last; f++) {
        int i, wanted = f >= first && (f - first) % step == 0;
        if (!wanted && step > 1 && !warm) continue;
        s3d_model_pixels = 0; writes = commands = fills = 0;
        frame_begin();
        demo_frame((float)f);
        frame_end(1);
        if (!wanted) continue;
        if (*argv[4] == '=') {
            printf("%5d bar %5.2f: %5u commands %6u writes %8llu pixels (says %u) %7u filled\n", f, f / (float)BAR, commands,
                   writes, (unsigned long long)s3d_model_pixels, stat_pixels + stat_clipped, fills);
            continue;
        }
        for (i = 0; i < SW * SH; i++) {
            picture[3 * i] = host_vram[shown + 3 * i + 2];
            picture[3 * i + 1] = host_vram[shown + 3 * i + 1];
            picture[3 * i + 2] = host_vram[shown + 3 * i];
        }
        if (*argv[4] == '-') fwrite(picture, 1, sizeof picture, stdout);
        else {
            char name[300];
            FILE *o;
            snprintf(name, sizeof name, argv[4], f);
            o = fopen(name, "wb");
            fprintf(o, "P6\n%d %d\n255\n", SW, SH);
            fwrite(picture, 1, sizeof picture, o);
            fclose(o);
        }
    }
    return 0;
}
