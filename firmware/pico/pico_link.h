#ifndef FP486_PICO_LINK_H
#define FP486_PICO_LINK_H

#include <stdbool.h>

void pico_link_init(void);
bool pico_link_active(void);
bool pico_link_online(void);
void pico_link_poll(void);
void pico_link_command(const char *args);

#endif
