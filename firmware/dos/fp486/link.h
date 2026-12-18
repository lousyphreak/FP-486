/* FP486 FETCH's two ways to the PC: the network and COM1 over USB. Both
 * carry the same frames (tools/sdput.py is the other end):
 *
 *   "F4", type, 0, payload length (16 bits), payload, CRC-32 of all from
 *   the type on; numbers are little-endian
 */
#ifndef FP486_LINK_H
#define FP486_LINK_H

#ifndef FP486_BIOS
#include "hw.h"
#endif

enum { FRAME_HEAD = 6, FRAME_TAIL = 4, PAYLOAD_MAX = 8 + 1024,
       FRAME_MAX = FRAME_HEAD + PAYLOAD_MAX + FRAME_TAIL };

struct link {
    const char *name;
    /* Ticks of silence after which to ask again. */
    u32 patience;
    /* NULL, or why this way is not open. */
    const char *(*open)(void);
    void (*close)(void);
    void (*send)(const u8 *frame, unsigned length);
    /* The next whole frame with a good CRC: its length, or 0 for none yet. */
    unsigned (*poll)(u8 *frame);
};
extern const struct link usb_link, net_link;
#ifdef FP486_PM
extern unsigned com_frames;
#endif

/* The PC for the network (text a.b.c.d[:port]); without one, FETCH's
   frames are broadcast until a PC answers. 0 if the text is neither. */
int net_server(const char *text);

u32 crc32(u32 crc, const u8 *p, unsigned n);
/* A frame's length once n bytes of it hold all of it and its CRC is good;
   otherwise 0. */
unsigned frame_check(const u8 *frame, unsigned n);

u32 le32(const u8 *p);
void put_le32(u8 *p, u32 v);

#endif
