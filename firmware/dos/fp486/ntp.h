/* The clock from a time server (SNTP, RFC 4330), and local time from a
 * POSIX TZ rule. FP486.EXE, the Windows and OS/2 programs and the BIOS
 * share this code (ntp.c); each asks the server its own way (net_time).
 *
 * FP486.CFG keys:
 *   NTP_SERVER=name or a.b.c.d   the time server (default pool.ntp.org)
 *   TZ=rule                      the RTC's local time, as a POSIX TZ rule
 *                                such as CET-1CEST,M3.5.0,M10.5.0/3
 *                                (default UTC0). Windows uses its own zone.
 */
#ifndef FP486_NTP_H
#define FP486_NTP_H

#ifndef FP486_BIOS
#include "hw.h"
#endif

#define NTP_DEFAULT_SERVER "pool.ntp.org"
#define TZ_DEFAULT "UTC0"
enum { NTP_PORT = 123, NTP_SIZE = 48 };

/* A time server's answer: UTC as seconds since 1970 and 1/2^32 parts of a
   second, as it was at BIOS_TICKS ticks. */
struct ntp_time {
    u32 seconds, fraction, ticks;
    u8 address[4];
};

/* A request, with a cookie only its answer carries back. */
void ntp_request(u8 *packet, const u8 cookie[8]);
/* 1 if packet answers the request with cookie, from a synchronized server;
   then *t holds its time (not ticks). */
int ntp_answer(const u8 *packet, unsigned n, const u8 cookie[8], struct ntp_time *t);
/* t's time now: seconds and milliseconds. */
void ntp_now(const struct ntp_time *t, u32 *seconds, unsigned *ms);

/* Asks a time server (a name or a.b.c.d) for the time, over the network.
   NULL or the reason it failed. One per program: netlink.c for DOS and the
   BIOS, links.c for Windows and OS/2. */
const char *net_time(const char *server, struct ntp_time *t);

struct civil {
    unsigned year, month, day, hour, minute, second, weekday;   /* weekday: 0 Sunday */
};
void civil_from_seconds(u32 seconds, struct civil *c);
u32 seconds_from_civil(const struct civil *c);

/* A POSIX TZ rule: std offset [dst [offset] [,start[/time],end[/time]]]. */
struct tz_change {
    char kind;          /* 'M' month.week.day, 'J' Julian day 1-365, 'D' day 0-365 */
    int month, week, day;
    long time;          /* seconds after local midnight */
};
struct tz {
    long std, dst;      /* seconds east of UTC */
    int has_dst;
    char std_name[12], dst_name[12];
    struct tz_change start, end;
};
/* 1 if text is a rule. */
int tz_parse(const char *text, struct tz *z);
/* Seconds east of UTC at utc; *in_dst (may be NULL) says whether summer
   time applies. */
long tz_offset(const struct tz *z, u32 utc, int *in_dst);

/* Common zones, for the setup screens. */
struct tz_zone {
    const char *name, *rule;
};
enum { TZ_ZONES = 16 };
extern const struct tz_zone tz_zones[TZ_ZONES];
/* The zone with this rule, or -1. */
int tz_find(const char *rule);

#ifndef FP486_GUI
/* The RTC (CMOS 70h/71h): its local time; and setting it, at t's half
   second so its first tick falls on the server's second. *drift: how many
   seconds the RTC was ahead before. */
int rtc_get(struct civil *c);
void rtc_set_aligned(const struct ntp_time *t, const struct tz *z, struct civil *set, long *drift);
#endif

#endif
