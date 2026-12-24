#ifndef CITY_H
#define CITY_H
#include "gfx.h"
int make_city(void);                    /* not 0 without memory */
void city_start(void);
void city_draw(float x, float z, float unit, float yaw, float tilt, float t, int beat);
#endif
