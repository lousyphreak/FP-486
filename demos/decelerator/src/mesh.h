/* Meshes for a 486: vertices are turned with tables and additions instead of
 * multiplications, triangles are set up with as few and as short
 * multiplications as the card's registers allow. */
#ifndef MESH_H
#define MESH_H
#include "gfx.h"

typedef struct { float x, y, z, nx, ny, nz; } vert;
typedef struct { s32 x, row, uv, z; } point;    /* 1/16 pixel; line; two 16-bit fractions; 16 bits */

/* The places a coordinate takes in a mesh. The knots' are 256 even steps. */
typedef struct { int count, even; float *at; } levels;
typedef struct {
    int first, count;                   /* vertices */
    levels place[3], normal[3];
} mesh_part;
typedef struct {
    int vertices, triangles, parts;
    u16 (*t)[3];
    u16 (*index)[6];                    /* of each vertex into its part's tables, in bytes */
    mesh_part *part;
} mesh;

#define FOCAL 420.0f
#define MESH_MAX 1024
extern point mesh_point[MESH_MAX], mesh_twin[MESH_MAX];

/* Takes the vertices over; even: more places than fit, so spread them evenly. */
int mesh_make(mesh *m, const vert *v, int vertices, int triangles, int parts, const int (*range)[2], int even);

/* Turns, places and projects a part into mesh_point. u and v look the normals
 * up in a reflection map, shifted a little by where on the screen it is.
 * The twin is a second picture of the same points for little more work. */
enum { TWIN_NONE, TWIN_MIRROR, TWIN_SMALL };
void mesh_transform(const mesh *m, int part, mat3 r, float px, float py, float pz, float scale, int twin, float twin_py);

#define DRAW_Z 1
#define DRAW_FLIPPED 2                  /* the winding is mirrored */
void mesh_draw(const mesh *m, const point *p, int flags);
extern void (*mesh_meanwhile)(void);     /* if set, called now and then by the two below and above */
int mesh_pack(const mesh *m, const point *p, packet *out, int most, u32 *area);

/* A perspective triangle like tri_world, for vertices on whole lines (y a
 * multiple of 16). shift: how far to shift w, u and v to make them 16 bits.
 * z: with depth, which has to be 0x7fffffff - 16 w. */
void tri_world_fast(const vtx *a, const vtx *b, const vtx *c, int shift, int z);
void mesh_tables(void);
#endif
