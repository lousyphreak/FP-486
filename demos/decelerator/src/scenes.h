#ifndef SCENES_H
#define SCENES_H
#include "gfx.h"

/* 150 beats a minute at 60 frames a second */
#define BEAT 24
#define BAR (4 * BEAT)

typedef struct {
    int bar;                            /* where it starts */
    void (*start)(void);                /* textures, at the cut */
    void (*draw)(float t);              /* t: frames since the start */
    const char *title, *detail;         /* the caption; 0 for none */
    int step;                           /* 1: 60 frames a second, 2: 30 */
} scene;
extern const scene scenes[];
extern const int scene_count, demo_bars;
extern int detail;                      /* 256: all of it. The main loop lowers it to hold 60 fps */


int build_scenes(void);                 /* meshes; not 0 without memory */
void demo_frame_prepare(float frame);           /* loads its scene */
void demo_frame(float frame);                   /* draws one, without the flip */

extern float stat_fps;                  /* the main loop's measurement */
#endif
