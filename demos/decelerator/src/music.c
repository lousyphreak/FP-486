#include "music.h"
#include <conio.h>
#include <dos.h>
#include <i86.h>
#include "song.h"
#include "virge.h"

/* song.h: song_setup, SysEx messages one after another, and song_events:
 * a time step in ticks (one byte; 255 adds 255 and goes on), a byte count,
 * MIDI bytes. A count of 0 ends it. */

#define DIVISOR (1193182 / TICKS)
volatile unsigned int music_tick;
static volatile unsigned int clock_counts, tick_counts, bios_count;
static unsigned int clock_last;
static volatile int playing;
static const unsigned char *event;
static unsigned int due;
static int mpu;
static unsigned char queue[4096];
static volatile unsigned int queue_in, queue_out;
static void (__interrupt __far *old_timer)(void);

static void drain(int most)
{
    while (queue_out != queue_in && most-- && !(inp(mpu + 1) & 0x40)) {
        outp(mpu, queue[queue_out & 4095]);
        queue_out++;
    }
}
static unsigned int step_time(void)
{
    unsigned int t = 0;
    while (*event == 255) { t += 255; event++; }
    return t + *event++;
}

/* The time comes from the timer's channel 2, which runs freely. A write to the
 * card can hold the bus for some milliseconds while a large fill runs, and
 * interrupts get lost meanwhile. Called with interrupts off. */
static void clock_read(void)
{
    unsigned int now;
    outp(0x43, 0x80);
    now = inp(0x42); now |= inp(0x42) << 8;
    clock_counts += clock_last - now & 0xffff;
    clock_last = now;
}
unsigned long clock_now(void)           /* 1,193,182 a second, with interrupts off */
{
    clock_read();
    return clock_counts;
}
static void __interrupt __far timer(void)
{
    clock_read();
    while (clock_counts - tick_counts >= DIVISOR) {
        tick_counts += DIVISOR;
        bios_count += DIVISOR;
        if (playing) music_tick++;
    }
    if (playing) {
        while (event && music_tick >= due) {
            int n = *event++;
            if (!n) { event = 0; break; }
            while (n--) queue[queue_in++ & 4095] = *event++;
            due += step_time();
        }
    }
    if (mpu) drain(48);
    frame_poll();
    if (bios_count >= 65536) {
        bios_count -= 65536;
        _chain_intr(old_timer);
    }
    outp(0x20, 0x20);
}

void timer_start(void)
{
    old_timer = _dos_getvect(8);
    _disable();
    _dos_setvect(8, timer);
    outp(0x61, inp(0x61) & ~2 | 1);
    outp(0x43, 0xb4); outp(0x42, 0); outp(0x42, 0);
    clock_last = 0;
    outp(0x43, 0x34);
    outp(0x40, DIVISOR & 255); outp(0x40, DIVISOR >> 8);
    _enable();
}
void timer_stop(void)
{
    _disable();
    outp(0x43, 0x34);
    outp(0x40, 0); outp(0x40, 0);
    _dos_setvect(8, old_timer);
    outp(0x61, inp(0x61) & ~3);
    _enable();
}

unsigned int counts(void)
{
    unsigned int now;
    _disable();
    clock_read();
    now = clock_counts;
    _enable();
    return now;
}

/* After a reset the MPU-401 keeps the next command waiting for 14 ms: give it
 * three to four ticks of the BIOS clock. */
#define BIOS_CLOCK (*(volatile unsigned int *)0x46c)
static int mpu_command(int value)
{
    unsigned int start = BIOS_CLOCK;
    while (inp(mpu + 1) & 0x40) if (BIOS_CLOCK - start > 3) return 1;
    outp(mpu + 1, value);
    while (BIOS_CLOCK - start <= 3)
        if (!(inp(mpu + 1) & 0x80) && inp(mpu) == 0xfe) return 0;
    return 1;
}
int music_init(int port)
{
    mpu = port;
    if ((mpu_command(0xff) && mpu_command(0xff)) || mpu_command(0x3f)) { mpu = 0; return 1; }
    return 0;
}

static void send(int value)
{
    long i;
    for (i = 0; i < 200000 && (inp(mpu + 1) & 0x40); i++) ;
    outp(mpu, value);
}
static void quiet(void)
{
    int i;
    for (i = 0xb1; i <= 0xb9; i++) { send(i); send(123); send(0); send(i); send(121); send(0); }
}
void music_setup(void)
{
    const unsigned char *p = song_setup, *end = song_setup + sizeof song_setup;
    if (!mpu) return;
    quiet();
    while (p < end) {
        int n = 0;
        do { send(*p); n++; } while (*p++ != 0xf7);
        delay(n * 32 / 100 + 45);               /* old MT-32s need the pause */
    }
}
void music_play(int from_tick)
{
    unsigned int t = 0;
    _disable();
    event = song_events;
    due = step_time();
    /* Starting later, skip the notes but keep programs and controllers. */
    while (*event && due < (unsigned int)from_tick) {
        int n = *event++;
        const unsigned char *p = event;
        while (p < event + n) {
            int size = (*p & 0xe0) == 0xc0 ? 2 : 3;
            if ((*p & 0xf0) != 0x90 && (*p & 0xf0) != 0x80)
                for (t = 0; t < (unsigned int)size; t++) queue[queue_in++ & 4095] = p[t];
            p += size;
        }
        event += n;
        due += step_time();
    }
    music_tick = from_tick;
    playing = 1;
    if (!mpu) event = 0;
    _enable();
}
void music_stop(void)
{
    playing = 0;
    if (!mpu) return;
    queue_out = queue_in;
    quiet();
}
