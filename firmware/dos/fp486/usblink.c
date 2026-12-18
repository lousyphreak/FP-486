/* FETCH over USB: COM1, whose bytes the Pico carries to and from a USB
 * serial port. Port 520h runs the board's UART at 3 Mbaud with 512-byte
 * FIFOs (rtl/io/uart16550.sv); the link to the PC is flow-controlled the
 * whole way, so nothing is lost while the card is written. */
#ifndef FP486_BIOS
#include <string.h>
#endif

#include "link.h"

enum { COM = 0x3f8, RBR = COM, IER = COM + 1, FCR = COM + 2, LCR = COM + 3, MCR = COM + 4, LSR = COM + 5,
       COM_RATE = 0x520, RATE_3M = 3, LSR_DATA = 0x01, LSR_EMPTY = 0x20 };

static u8 frame_in[FRAME_MAX];
static unsigned have;

#ifdef FP486_GUI
/* Use the operating system COM1 driver. */
const char *com_open(void);
void com_close(void);
void com_send(const u8 *frame, unsigned length);
unsigned com_burst(u8 *buffer, unsigned max);
#define usb_close com_close
#define usb_send com_send

static const char *usb_open(void)
{
    have = 0;
    return com_open();
}
#else
static u8 old_ier, old_lcr, old_mcr, old_dll, old_dlm;

/* Bytes from COM1 until max, or none for about a millisecond. */
#if defined(FP486_HOST) || defined(FP486_BIOS)
static unsigned com_burst(u8 *buffer, unsigned max)
{
    unsigned n = 0, spin = 0;
    while (n < max && spin < 50)
        if (inp(LSR) & LSR_DATA) {
            buffer[n++] = (u8)inp(RBR);
            spin = 0;
        } else
            spin++;
    return n;
}
#else
unsigned com_burst(u8 *buffer, unsigned max);
#pragma aux com_burst = \
    "mov ebx, ecx" \
    "mov edx, 3fdh" \
    "next: mov esi, 400h" \
    "wait1: in al, dx" \
    "test al, 1" \
    "jnz got" \
    "dec esi" \
    "jnz wait1" \
    "jmp done" \
    "got: mov dl, 0f8h" \
    "in al, dx" \
    "mov [edi], al" \
    "inc edi" \
    "mov dl, 0fdh" \
    "dec ecx" \
    "jnz next" \
    "done: sub ebx, ecx" \
    parm [edi] [ecx] value [ebx] modify exact [eax ebx ecx edx esi edi];
#endif

static const char *usb_open(void)
{
    if (inp(LSR) == 0xff)
        return "no COM1";
    old_ier = (u8)inp(IER);
    old_lcr = (u8)inp(LCR);
    old_mcr = (u8)inp(MCR);
    outp(LCR, 0x80);
    old_dll = (u8)inp(RBR);
    old_dlm = (u8)inp(IER);
    outp(RBR, 1);
    outp(IER, 0);
    outp(LCR, 3);
    outp(IER, 0);
    outp(MCR, 3);
    outp(FCR, 7);
    /* A board without the port stays at 115,200 baud. */
    outp(COM_RATE, RATE_3M);
    have = 0;
    return NULL;
}

static void usb_close(void)
{
    u32 start = BIOS_TICKS;
    while (!(inp(LSR) & LSR_EMPTY) && BIOS_TICKS - start < 4)
        ;
    /* Writing the divisor ends the fast rate. */
    outp(LCR, 0x80);
    outp(RBR, old_dll);
    outp(IER, old_dlm);
    outp(LCR, old_lcr & 0x7f);
    outp(FCR, 7);
    outp(FCR, 0);
    outp(IER, old_ier);
    outp(MCR, old_mcr);
}

static void usb_send(const u8 *frame, unsigned length)
{
    u32 start = BIOS_TICKS;
    while (!(inp(LSR) & LSR_EMPTY))
        if (BIOS_TICKS - start > 4)
            return;
    /* At most the FIFO's 512 bytes; at 115,200 baud it is 16. */
    while (length--) {
        if (!(inp(COM_RATE) & 3))
            while (!(inp(LSR) & LSR_EMPTY) && BIOS_TICKS - start < 9)
                ;
        outp(RBR, *frame++);
    }
}
#endif

/* Drops bytes up to the next frame's start. */
static void resync(unsigned from)
{
    while (from < have && !(frame_in[from] == 'F' && (from + 1 == have || frame_in[from + 1] == '4')))
        from++;
    have -= from;
    memmove(frame_in, frame_in + from, have);
}

static unsigned usb_poll(u8 *frame)
{
    for (;;) {
        unsigned want = FRAME_HEAD, got, n;
        if (have >= FRAME_HEAD) {
            want = FRAME_HEAD + (frame_in[4] | frame_in[5] << 8) + FRAME_TAIL;
            if (want > FRAME_MAX) {
                resync(1);
                continue;
            }
        }
        if (have >= want && have > FRAME_HEAD) {
            n = frame_check(frame_in, have);
            if (!n) {
                resync(1);
                continue;
            }
            memcpy(frame, frame_in, n);
            have -= n;
            memmove(frame_in, frame_in + n, have);
            return n;
        }
        got = com_burst(frame_in + have, want - have);
        if (!got)
            return 0;
        have += got;
        resync(0);
    }
}

const struct link usb_link = { "USB", 18, usb_open, usb_close, usb_send, usb_poll };
