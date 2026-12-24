/* The S3 ViRGE/DX as the demo uses it: 640x480 in 24 bits, three frame
 * buffers, a 16-bit Z buffer and about 800 KiB of textures.
 *
 * The card takes a register write whenever its FIFO has room and holds the
 * bus otherwise, so nothing here polls the FIFO. Autoexecute stays on: the
 * write of TY01_Y12 launches a triangle, so a triangle costs only the
 * registers that differ from the one before. */
#ifndef VIRGE_H
#define VIRGE_H

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef signed short s16;
typedef signed int s32;

#define SW 640
#define SH 480
#define FB_BYTES (SW * SH * 3)
#define Z_BASE (3 * FB_BYTES)
#define TEX_START (Z_BASE + SW * SH * 2)
#define VRAM_SIZE 0x400000

/* Triangle registers, by dword from B500h */
enum {
    T_CMD, T_BV, T_BU, T_WX, T_WY, T_WS, T_DX, T_VX, T_UX, T_DY, T_VY, T_UY, T_DS, T_VS, T_US,
    T_GBX, T_ARX, T_GBY, T_ARY, T_GBS, T_ARS, T_ZX, T_ZY, T_ZS, T_X12, T_XE12, T_X01, T_XE01,
    T_X02, T_XS, T_YS, T_GO
};
/* Set-up registers, by dword from B4D4h */
enum { S_ZBASE, S_DEST, S_CLIP_LR, S_CLIP_TB, S_STRIDE, S_ZSTRIDE, S_TEX, S_BORDER, S_FOG, S_COLOR0, S_COLOR1 };

#ifdef HOST
void hw_write(u32 offset, u32 value);
#define TRI(i, v) hw_write(0xb500 + 4 * (i), (u32)(v))
#define SET3D(i, v) hw_write(0xb4d4 + 4 * (i), (u32)(v))
#define MMIO(o, v) hw_write((o), (u32)(v))
extern u8 host_vram[];
#define VRAM host_vram
#else
extern volatile u32 *mm3d;              /* B500h */
extern volatile u8 *mmio;
extern u8 *vram;
/* The registers only ever get finished values. For out[i] = -x Watcom would
 * store x and negate it in place, and that reads the register back while the
 * write still waits in the card's queue. whole() costs no instruction. */
u32 whole(u32 v);
#pragma aux whole = "" parm [eax] value [eax] modify exact [];
#define TRI(i, v) (mm3d[i] = whole((u32)(v)))
#define SET3D(i, v) (mm3d[(i) - 11] = whole((u32)(v)))
#define MMIO(o, v) (*(volatile u32 *)(mmio + (o)) = whole((u32)(v)))
#define VRAM vram
#endif

/* CMD_SET */
#define C_BASE (0x80000000u | 2u << 2 | 1u << 1 | 1u)      /* 3D, 24 bpp, clip, autoexecute */
#define C_GOURAUD 0u
#define C_LIT (1u << 27)
#define C_TEX (2u << 27)
#define C_LIT_P (5u << 27)
#define C_TEX_P (6u << 27)
#define C_WRAP (1u << 26)
#define C_NOZ (3u << 24)
#define C_ZLESS (1u << 23 | 4u << 20)
#define C_ZTEST (4u << 20)                                 /* compare, no update */
#define C_ZLE (1u << 23 | 6u << 20)
#define C_ATEX (2u << 18)
#define C_ASRC (3u << 18)
#define C_FOG (1u << 17)
#define C_MODULATE (1u << 15)
#define C_REFLECT (0u << 15)
#define C_NEAREST (4u << 12)
#define C_BILINEAR (6u << 12)                              /* flat texture, 4 texels */
#define C_MIP (2u << 12)                                   /* one level, 4 texels */
#define C_TRILINEAR (3u << 12)
#define C_SIZE(s) ((u32)(s) << 8)
#define F_8888 (0u << 5)
#define F_4444 (1u << 5)
#define F_1555 (2u << 5)
#define F_A4B4 (3u << 5)
#define C_DEST16 (1u << 2)
#define C_DEST24 (2u << 2)

/* What the card was given in the current frame */
extern u32 stat_tris, stat_pixels;
extern u32 stat_clipped;               /* pixels of triangles that cross the screen's edge */
extern int stat_exact;                  /* this frame counts them */
extern int show_stats;
extern int sprite_size;                 /* of the last sprite, if nothing came after it */

int virge_init(void);                   /* 0, or a message with virge_error */
extern const char *virge_error;
void virge_text(void);

/* The draw buffer */
extern u32 draw_base;
void target_screen(void);
void target_texture(u32 base, int width, int height);      /* 16 bpp */
void frame_begin(void);                 /* waits for a free buffer */
void frame_end(int retraces);           /* hands the picture over; the one before stays at least this many retraces */
void frame_poll(void);                  /* shows what the card has finished; for the timer interrupt */
extern volatile u32 frames_shown, retraces_missed;
extern int free_running;                /* shows each picture as soon as it is done, and may skip some */

void clear_color(u32 rgb);
void clear_z(void);
void fill_rect(int x, int y, int w, int h, u32 rgb);
void engine_idle(void);
void set_clip(int l, int t, int r, int b);

void state(u32 cmd);                    /* or'ed with C_BASE; 2D fills lose it */
void texture(u32 base, int row_bytes);  /* row_bytes is for flat textures */

/* Packed colour halves */
#define PACK(hi, lo) ((u32)(hi) << 16 | ((u32)(lo) & 0xffff))

/* A rectangle with constant colour: one "triangle" whose edges are vertical.
 * u, v and the steps are 27-bit fractions of the texture. */
void quad(int x, int y, int w, int h, s32 u, s32 v, s32 dudx, s32 dvdx, s32 dudy, s32 dvdy);
void quad_color(int r, int g, int b, int a);               /* 0-255 */

/* Vertices: x and y in 1/16 pixel, the rest in the card's formats */
typedef struct {
    s32 x, y;
    s32 z;                              /* S16.15 */
    s32 u, v, w;                        /* affine: u, v 27-bit fractions. Else times w */
    s32 r, g, b, a;                     /* S8.7 */
} vtx;

/* Each returns after culling triangles that turn their back (or are empty). */
void tri_uv(const vtx *a, const vtx *b, const vtx *c);     /* affine texture, no Z, both sides */
void tri_rgba(const vtx *a, const vtx *b, const vtx *c);   /* Gouraud and alpha, no Z, both sides */
void tri_world(const vtx *a, const vtx *b, const vtx *c);  /* perspective texture, light, fog, no Z */
void tri_worldz(const vtx *a, const vtx *b, const vtx *c); /* the same with Z */
u32 tri_visible(const vtx *a, const vtx *b, const vtx *c, u32 area);    /* the part of it on the screen */

/* A set-up triangle in memory, to be drawn many times over */
typedef struct { s32 r[23]; } packet;   /* the last six only with light */
typedef struct { s32 x, z; int y; } copy;                  /* a move; x in 1/2^20 pixel, z S16.15 */
void draw_copies(const packet *p, int count, const copy *c, int copies, int light);

/* Objects in the card's command ring, to be drawn many times: see ring.c */
#define RING_WORDS 0x4000u              /* must be a power of two */
#define RING_OBJECTS 4
#define RING_TRIANGLES ((RING_WORDS / RING_OBJECTS - 32) / 21)
int ring_init(void);                    /* not 0 if the card cannot do it */
void ring_stop(void);
int ring_object(int object, const packet *p, int count, u32 cmd, u32 tex, int row_bytes);
void ring_draw(int object, int x, int y);
int ring_room(void);
void ring_end(void);
extern int ring_ready;
int bus_master(void);                   /* lets the card read memory; not 0 without success */

void setup_tables(void);
#endif
