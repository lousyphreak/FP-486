/* Maths, textures and text shared by the scenes. */
#ifndef GFX_H
#define GFX_H
#include "virge.h"
#include <math.h>

#define PI 3.14159265f
#define CX 320.0f
#define CY 240.0f

#ifdef __WATCOMC__
s32 F2I(float f);                       /* rounds to nearest */
#pragma aux F2I = "sub esp,4" "fistp dword ptr [esp]" "pop eax" parm [8087] value [eax] modify exact [eax 8087];
#else
#define F2I(f) ((s32)lrintf(f))
#endif

extern float sine[1024 + 256];
#define SIN(a) (sine[(a) & 1023])       /* 1024 to the turn */
#define COS(a) (sine[((a) & 1023) + 256])
float fsin1(float turns);               /* interpolated */
#define fcos1(t) fsin1((t) + .25f)

float clampf(float v, float lo, float hi);
float smooth(float edge0, float edge1, float v);
#define MIX(a, b, t) ((a) + ((b) - (a)) * (t))
u32 mix_rgb(u32 a, u32 b, float t);

typedef float mat3[3][3];
void rotation(mat3 m, float yaw, float pitch, float roll);     /* in turns */

int rnd(void);                          /* 0 to 32767 */
float frnd(void);                       /* -1 to 1 */

/* Depth: 0 at NEAR_Z, rising to 65535 far away, linear on the screen */
#define NEAR_Z 0.5f
#define ZBUF(inv) (F2I((1.0f - NEAR_Z * (inv)) * 2147000000.0f))

/* Textures live in memory and go to the card when a scene starts. */
enum { TX_CLOUD, TX_GLOW, TX_CHROME, TX_GOLD, TX_NEON, TX_TUNNEL, TX_FLOOR, TX_ROCK, TX_WATER, TX_BLUE, TX_AMBER,
       TX_STREET, TX_OFFICE, TX_GLASS, TX_HOMES, TX_ROOF, TX_SIGN, TX_HOOP, TX_CORE, TX_COUNT };
typedef struct {
    u8 *data;
    u32 bytes, base;                    /* base: where it is on the card */
    u32 bits;                           /* the CMD_SET bits: format and size */
    int row;                            /* bytes a row of the largest level */
    int size, mip;                      /* log2 of the side; has all smaller levels */
} tex;
extern tex textures[TX_COUNT];
extern u32 tex_free;                    /* first free byte of video memory */
int find_textures(void);                /* and the tables this file needs */
int make_texture(int index);            /* on the PC; the DOS program carries the result */
void load_textures(const int *list);    /* ends with -1; drops the others */
u32 tex_alloc(u32 bytes);
u32 use(int index);                     /* binds one, returns its bits */

float fbm(float u, float v, int period, int octaves);  /* noise, 0 to 1, repeating */
void word_points(const char *word, float (*out)[3], int count, float width);

/* Text. Sizes: 0 has capitals 26 pixels high, 1 has 11. */
void text_begin(void);
void text_colors(u32 color, u32 shadow);
float text_width(int size, const char *s, float scale, float spacing);
void text(int size, float x, float y, const char *s, float scale, float spacing);
void text_centered(int size, float x, float y, const char *s, float scale, float spacing);

void flat_color(int r, int g, int b, int a);             /* of the light on a texture */
void cover(int r, int g, int b, int a);                 /* blends the whole screen */
void sprite(float x, float y, float size);              /* the bound texture, whole */
void sprite_at(int x, int y, int size);                 /* by its corner; cheap in a row after state() */
#endif
