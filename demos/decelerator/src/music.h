#ifndef MUSIC_H
#define MUSIC_H
/* The soundtrack through an MPU-401 in UART mode, from the timer interrupt */
#define TICKS 600                       /* a second; 10 to the video frame */

int music_init(int port);               /* not 0 without an MPU-401 */
void music_setup(void);                 /* the MT-32's timbres and parts; takes a second or two */
unsigned long clock_now(void);           /* 1,193,182 a second, with interrupts off */
void timer_start(void);
void music_play(int from_tick);
void music_stop(void);
void timer_stop(void);
extern volatile unsigned int music_tick;
unsigned int counts(void);              /* of the PC's 1.193 MHz timer; wraps after an hour */
#define MICROSECONDS(n) ((n) * 858u >> 10)      /* up to 4 seconds */
#endif
