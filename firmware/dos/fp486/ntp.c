/* SNTP, calendar arithmetic, POSIX TZ rules and the RTC (see ntp.h). */
#ifndef FP486_BIOS
#include <stdlib.h>
#include <string.h>
#endif
#include "ntp.h"

/* ---- SNTP ------------------------------------------------------------------------- */

/* NTP counts from 1900, Unix time from 1970. Unsigned arithmetic carries
   NTP's 2036 wrap through to Unix time's 2106 one. */
#define NTP_TO_UNIX 2208988800u

static u32 get_be32(const u8 *p)
{
    return (u32)p[0] << 24 | (u32)p[1] << 16 | (u32)p[2] << 8 | p[3];
}

void ntp_request(u8 *packet, const u8 cookie[8])
{
    memset(packet, 0, NTP_SIZE);
    packet[0] = 0x23;   /* no leap warning, version 4, client */
    memcpy(packet + 40, cookie, 8);
}

int ntp_answer(const u8 *packet, unsigned n, const u8 cookie[8], struct ntp_time *t)
{
    unsigned mode = packet[0] & 7, version = packet[0] >> 3 & 7, stratum = packet[1];
    u32 seconds;
    if (n < NTP_SIZE || mode != 4 || version < 3 || packet[0] >> 6 == 3 || stratum == 0 || stratum > 15 ||
        memcmp(packet + 24, cookie, 8))
        return 0;
    seconds = get_be32(packet + 40);
    if (!seconds)
        return 0;
    t->seconds = seconds - NTP_TO_UNIX;
    t->fraction = get_be32(packet + 44);
    return 1;
}

void ntp_now(const struct ntp_time *t, u32 *seconds, unsigned *ms)
{
    /* A tick is 65536 / 1193182 s, 54.9254 ms. */
    u32 elapsed = (BIOS_TICKS - t->ticks) * 549254u / 10000u + (t->fraction >> 16) * 1000u / 65536u;
    *seconds = t->seconds + elapsed / 1000;
    *ms = elapsed % 1000;
}

/* ---- The calendar ------------------------------------------------------------------- */

static int leap(unsigned year)
{
    return !(year % 4) && (year % 100 || !(year % 400));
}

static unsigned month_days(unsigned year, unsigned month)
{
    static const u8 days[] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return days[month - 1] + (month == 2 && leap(year));
}

/* Days since 1970-01-01 (H. Hinnant's days_from_civil, years from 1970). */
static u32 days_from_civil(unsigned y, unsigned m, unsigned d)
{
    u32 era, yoe, doy;
    y -= m <= 2;
    era = y / 400;
    yoe = y - era * 400;
    doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
    return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
}

u32 seconds_from_civil(const struct civil *c)
{
    return days_from_civil(c->year, c->month, c->day) * 86400u + c->hour * 3600u + c->minute * 60u + c->second;
}

void civil_from_seconds(u32 seconds, struct civil *c)
{
    u32 days = seconds / 86400, z = days + 719468, era = z / 146097, doe = z - era * 146097;
    u32 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    u32 mp = (5 * doy + 2) / 153;
    c->day = doy - (153 * mp + 2) / 5 + 1;
    c->month = mp < 10 ? mp + 3 : mp - 9;
    c->year = yoe + era * 400 + (c->month <= 2);
    seconds %= 86400;
    c->hour = seconds / 3600;
    c->minute = seconds / 60 % 60;
    c->second = seconds % 60;
    c->weekday = (days + 4) % 7;    /* 1970-01-01 was a Thursday */
}

/* ---- Time zones ------------------------------------------------------------------------ */

const struct tz_zone tz_zones[TZ_ZONES] = {
    { "UTC", "UTC0" },
    { "London, Dublin, Lisbon", "GMT0BST,M3.5.0/1,M10.5.0" },
    { "Central Europe (Berlin, Paris, Vienna)", "CET-1CEST,M3.5.0,M10.5.0/3" },
    { "Eastern Europe (Athens, Helsinki, Kyiv)", "EET-2EEST,M3.5.0/3,M10.5.0/4" },
    { "Moscow, Istanbul", "<+03>-3" },
    { "India", "IST-5:30" },
    { "China, Singapore, Perth", "<+08>-8" },
    { "Japan, Korea", "<+09>-9" },
    { "Sydney, Melbourne", "AEST-10AEDT,M10.1.0,M4.1.0/3" },
    { "New Zealand", "NZST-12NZDT,M9.5.0,M4.1.0/3" },
    { "Brazil, Argentina", "<-03>3" },
    { "US Eastern", "EST5EDT,M3.2.0,M11.1.0" },
    { "US Central", "CST6CDT,M3.2.0,M11.1.0" },
    { "US Mountain", "MST7MDT,M3.2.0,M11.1.0" },
    { "Arizona", "MST7" },
    { "US Pacific", "PST8PDT,M3.2.0,M11.1.0" },
};

int tz_find(const char *rule)
{
    int i;
    for (i = 0; i < TZ_ZONES; i++)
        if (!strcmp(tz_zones[i].rule, rule))
            return i;
    return -1;
}

static const char *tz_name(const char *p, char *name)
{
    unsigned n = 0;
    if (*p == '<') {
        for (p++; *p && *p != '>'; p++)
            if (n < 11)
                name[n++] = *p;
        if (*p++ != '>')
            return NULL;
    } else
        for (; (*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z'); p++)
            if (n < 11)
                name[n++] = *p;
    name[n] = 0;
    return n >= 3 ? p : NULL;
}

static const char *tz_number(const char *p, unsigned max, unsigned *value)
{
    unsigned n = 0;
    if (*p < '0' || *p > '9')
        return NULL;
    while (*p >= '0' && *p <= '9') {
        n = n * 10 + *p++ - '0';
        if (n > max)
            return NULL;
    }
    *value = n;
    return p;
}

/* [+-]hh[:mm[:ss]], up to max_hours. */
static const char *tz_time(const char *p, unsigned max_hours, long *seconds)
{
    unsigned h, m = 0, s = 0;
    int negative = *p == '-';
    if (*p == '+' || *p == '-')
        p++;
    if (!(p = tz_number(p, max_hours, &h)))
        return NULL;
    if (*p == ':' && (!(p = tz_number(p + 1, 59, &m)) || (*p == ':' && !(p = tz_number(p + 1, 59, &s)))))
        return NULL;
    *seconds = (long)(h * 3600 + m * 60 + s);
    if (negative)
        *seconds = -*seconds;
    return p;
}

static const char *tz_rule(const char *p, struct tz_change *c)
{
    unsigned n;
    c->time = 7200;
    if (*p == 'M') {
        unsigned w, d;
        if (!(p = tz_number(p + 1, 12, &n)) || !n || *p != '.' || !(p = tz_number(p + 1, 5, &w)) || !w ||
            *p != '.' || !(p = tz_number(p + 1, 6, &d)))
            return NULL;
        c->kind = 'M';
        c->month = (int)n;
        c->week = (int)w;
        c->day = (int)d;
    } else if (*p == 'J') {
        if (!(p = tz_number(p + 1, 365, &n)) || !n)
            return NULL;
        c->kind = 'J';
        c->day = (int)n;
    } else {
        if (!(p = tz_number(p, 365, &n)))
            return NULL;
        c->kind = 'D';
        c->day = (int)n;
    }
    if (*p == '/')
        p = tz_time(p + 1, 167, &c->time);
    return p;
}

int tz_parse(const char *text, struct tz *z)
{
    const char *p = text;
    long west;
    memset(z, 0, sizeof(*z));
    if (!p || !(p = tz_name(p, z->std_name)) || !(p = tz_time(p, 24, &west)))
        return 0;
    z->std = z->dst = -west;
    if (!*p)
        return 1;
    if (!(p = tz_name(p, z->dst_name)))
        return 0;
    z->has_dst = 1;
    z->dst = z->std + 3600;
    if (*p && *p != ',') {
        if (!(p = tz_time(p, 24, &west)))
            return 0;
        z->dst = -west;
    }
    /* No rule: the US one, as glibc assumes. */
    if (!*p)
        p = ",M3.2.0,M11.1.0";
    if (*p != ',' || !(p = tz_rule(p + 1, &z->start)) || *p != ',' || !(p = tz_rule(p + 1, &z->end)))
        return 0;
    return !*p;
}

/* When a change happens in year, in seconds since 1970 as local time. */
static u32 tz_change_at(const struct tz_change *c, unsigned year)
{
    u32 days = days_from_civil(year, 1, 1);
    if (c->kind == 'J')
        days += (u32)c->day - 1 + (leap(year) && c->day >= 60);
    else if (c->kind == 'D')
        days += (u32)c->day;
    else {
        u32 first = days_from_civil(year, (unsigned)c->month, 1);
        unsigned weekday = (first + 4) % 7, last = month_days(year, (unsigned)c->month);
        unsigned day = 1 + ((unsigned)c->day + 7 - weekday) % 7 + 7 * ((unsigned)c->week - 1);
        while (day > last)
            day -= 7;
        days = first + day - 1;
    }
    return days * 86400u + (u32)c->time;
}

long tz_offset(const struct tz *z, u32 utc, int *in_dst)
{
    struct civil c;
    u32 start, end;
    int dst;
    if (!z->has_dst) {
        if (in_dst)
            *in_dst = 0;
        return z->std;
    }
    civil_from_seconds(utc + (u32)z->std, &c);
    /* Start comes in standard time, the end in summer time. */
    start = tz_change_at(&z->start, c.year) - (u32)z->std;
    end = tz_change_at(&z->end, c.year) - (u32)z->dst;
    dst = start < end ? utc >= start && utc < end : utc < end || utc >= start;
    if (in_dst)
        *in_dst = dst;
    return dst ? z->dst : z->std;
}

/* ---- The RTC ------------------------------------------------------------------------------ */

#ifndef FP486_GUI
enum { RTC_INDEX = 0x70, RTC_DATA = 0x71, RTC_A = 0x0a, RTC_B = 0x0b, RTC_CENTURY = 0x32,
       A_UPDATING = 0x80, B_SET = 0x80, B_BINARY = 0x04, B_24H = 0x02 };

static unsigned cmos_in(unsigned index)
{
    outp(RTC_INDEX, index);
    return inp(RTC_DATA);
}

static void cmos_out(unsigned index, unsigned value)
{
    outp(RTC_INDEX, index);
    outp(RTC_DATA, value);
}

static unsigned cmos_number(unsigned value, unsigned b)
{
    return b & B_BINARY ? value : (value >> 4) * 10 + (value & 15);
}

static unsigned cmos_value(unsigned n, unsigned b)
{
    return b & B_BINARY ? n : n / 10 * 16 + n % 10;
}

int rtc_get(struct civil *c)
{
    unsigned b, hour, century, i;
    for (i = 0; i < 100000 && cmos_in(RTC_A) & A_UPDATING; i++)
        ;
    b = cmos_in(RTC_B);
    c->second = cmos_number(cmos_in(0), b);
    c->minute = cmos_number(cmos_in(2), b);
    hour = cmos_in(4);
    c->hour = cmos_number(hour & 0x7f, b);
    if (!(b & B_24H))
        c->hour = c->hour % 12 + (hour & 0x80 ? 12 : 0);
    c->day = cmos_number(cmos_in(7), b);
    c->month = cmos_number(cmos_in(8), b);
    century = cmos_number(cmos_in(RTC_CENTURY), b);
    c->year = (century >= 19 && century <= 21 ? century : 20) * 100 + cmos_number(cmos_in(9), b);
    c->weekday = 0;
    return c->month >= 1 && c->month <= 12 && c->day >= 1 && c->day <= month_days(c->year, c->month) &&
           c->hour < 24 && c->minute < 60 && c->second < 60;
}

void rtc_set_aligned(const struct ntp_time *t, const struct tz *z, struct civil *set, long *drift)
{
    struct civil old;
    u32 utc, local;
    unsigned ms, a, b, hour;
    /* The divider restarts 500 ms before its first tick: start it at the
       server's half second, which a 55 ms tick cannot step over. */
    do
        ntp_now(t, &utc, &ms);
    while (ms < 500 || ms >= 600);
    local = utc + (u32)tz_offset(z, utc, NULL);
    *drift = rtc_get(&old) ? (long)(int)(seconds_from_civil(&old) - local) : 0;
    civil_from_seconds(local, set);
    a = cmos_in(RTC_A);
    b = cmos_in(RTC_B);
    cmos_out(RTC_B, b | B_SET);
    cmos_out(RTC_A, (a & 0x0f) | 0x60);
    hour = cmos_value(b & B_24H ? set->hour : (set->hour + 11) % 12 + 1, b);
    if (!(b & B_24H) && set->hour >= 12)
        hour |= 0x80;
    cmos_out(0, cmos_value(set->second, b));
    cmos_out(2, cmos_value(set->minute, b));
    cmos_out(4, hour);
    cmos_out(6, set->weekday + 1);
    cmos_out(7, cmos_value(set->day, b));
    cmos_out(8, cmos_value(set->month, b));
    cmos_out(9, cmos_value(set->year % 100, b));
    cmos_out(RTC_CENTURY, cmos_value(set->year / 100, b));
    cmos_out(RTC_B, b & ~B_SET);
    cmos_out(RTC_A, (a & 0x0f) | 0x20);
}
#endif
