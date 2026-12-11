/* FP486.EXE built for Linux against a model of the board's ports
 * (host.c), to test it with a card image: see run.sh. */
#ifndef FP486_HOST_H
#define FP486_HOST_H

#ifndef _WIN32
#include <strings.h>

#define stricmp strcasecmp
#define strnicmp strncasecmp

char *strupr(char *s);
#endif

unsigned inp(unsigned port);
unsigned inpw(unsigned port);
unsigned in32(unsigned port);
void outp(unsigned port, unsigned value);
void outpw(unsigned port, unsigned value);
void out32(unsigned port, unsigned value);
void in_block(unsigned port, void *buffer, unsigned count);
void out_block(unsigned port, const void *buffer, unsigned count);
unsigned host_ticks(void);
#ifndef FP486_WIN
#define BIOS_TICKS host_ticks()
#endif

#endif
