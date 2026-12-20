/* FP486 TIME: the clock, its time zone, and setting it from a time server.
 * DOS sets the RTC and DOS's own clock; Windows and OS/2 set theirs, which
 * write the RTC. Windows keeps the RTC in its own time zone. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(FP486_WIN)
#include <windows.h>
#elif defined(FP486_PM)
#define INCL_DOSDATETIME
#include <os2.h>
#define QWORD FAT_QWORD     /* FatFs has its own */
#elif !defined(FP486_HOST)
#include <dos.h>
#endif

#include "cfg.h"
#include "fp486.h"
#include "ntp.h"

static const char *setting(const char *key, const char *fallback)
{
    const char *value = !fs_open() && !cfg_load() ? cfg_get(key) : NULL;
    return value && *value ? value : fallback;
}

static void zone_text(char *text, size_t size, const char *rule)
{
    int i = tz_find(rule);
    if (i >= 0)
        snprintf(text, size, "%s", tz_zones[i].name);
    else
        snprintf(text, size, "TZ=%s", rule);
}

/* The time zone of the RTC: FP486.CFG's TZ=, or UTC. */
static const char *zone_rule(struct tz *z)
{
    const char *rule = setting("TZ", TZ_DEFAULT);
    if (!tz_parse(rule, z)) {
        out("%s has TZ=%s, which is not a time zone rule; using UTC.\n", CFG_NAME, rule);
        rule = TZ_DEFAULT;
        tz_parse(rule, z);
    }
    return rule;
}

static void print_civil(const struct civil *c, const char *zone)
{
    out("%04u-%02u-%02u %02u:%02u:%02u%s%s", c->year, c->month, c->day, c->hour, c->minute, c->second,
        zone ? " " : "", zone ? zone : "");
}

/* ---- The clock, each system's own way ------------------------------------------------ */

/* The clock's local time now: 1, or 0 when it cannot be read. */
static int clock_get(struct civil *c)
{
#if defined(FP486_WIN)
    SYSTEMTIME s;
    GetLocalTime(&s);
    c->year = s.wYear, c->month = s.wMonth, c->day = s.wDay;
    c->hour = s.wHour, c->minute = s.wMinute, c->second = s.wSecond;
    return 1;
#elif defined(FP486_PM)
    DATETIME d;
    if (DosGetDateTime(&d))
        return 0;
    c->year = d.year, c->month = d.month, c->day = d.day;
    c->hour = d.hours, c->minute = d.minutes, c->second = d.seconds;
    return 1;
#else
    return rtc_get(c);
#endif
}

/* Sets the clock to t: what it now shows and how far ahead it was. */
static const char *clock_set(const struct ntp_time *t, const struct tz *z, struct civil *set, long *drift)
{
#if defined(FP486_WIN) || defined(FP486_PM)
    u32 utc, local;
    unsigned ms;
    struct civil old;
    int have_old = clock_get(&old);
#ifdef FP486_WIN
    SYSTEMTIME s;
    TIME_ZONE_INFORMATION info;
    long bias;
    ntp_now(t, &utc, &ms);
    civil_from_seconds(utc, set);
    s.wYear = (WORD)set->year, s.wMonth = (WORD)set->month, s.wDay = (WORD)set->day;
    s.wDayOfWeek = (WORD)set->weekday;
    s.wHour = (WORD)set->hour, s.wMinute = (WORD)set->minute, s.wSecond = (WORD)set->second;
    s.wMilliseconds = (WORD)ms;
    if (!SetSystemTime(&s))
        return "Windows did not take the time";
    /* Windows' zone, for the report. */
    switch (GetTimeZoneInformation(&info)) {
    case TIME_ZONE_ID_DAYLIGHT: bias = info.Bias + info.DaylightBias; break;
    case TIME_ZONE_ID_STANDARD: bias = info.Bias + info.StandardBias; break;
    default: bias = info.Bias; break;
    }
    local = utc - (u32)(bias * 60);
    (void)z;
#else
    DATETIME d;
    ntp_now(t, &utc, &ms);
    local = utc + (u32)tz_offset(z, utc, NULL);
    civil_from_seconds(local, set);
    if (DosGetDateTime(&d))
        return "OS/2 did not give its time";
    d.year = (USHORT)set->year, d.month = (UCHAR)set->month, d.day = (UCHAR)set->day;
    d.hours = (UCHAR)set->hour, d.minutes = (UCHAR)set->minute, d.seconds = (UCHAR)set->second;
    d.hundredths = (UCHAR)(ms / 10);
    d.weekday = (UCHAR)set->weekday;
    if (DosSetDateTime(&d))
        return "OS/2 did not take the time";
#endif
    civil_from_seconds(local, set);
    *drift = have_old ? (long)(int)(seconds_from_civil(&old) - local) : 0;
    return NULL;
#else
    rtc_set_aligned(t, z, set, drift);
#ifndef FP486_HOST
    {
        /* The RTC has just started, half a second before its next tick. */
        struct dosdate_t date;
        struct dostime_t time;
        date.year = (unsigned short)set->year;
        date.month = (unsigned char)set->month;
        date.day = (unsigned char)set->day;
        date.dayofweek = (unsigned char)set->weekday;
        time.hour = (unsigned char)set->hour;
        time.minute = (unsigned char)set->minute;
        time.second = (unsigned char)set->second;
        time.hsecond = 50;
        if (_dos_setdate(&date) || _dos_settime(&time))
            return "DOS did not take the time";
    }
#endif
    return NULL;
#endif
}

/* ---- The command ------------------------------------------------------------------------ */

static int sync_clock(const char *server)
{
    struct ntp_time t;
    struct tz z;
    struct civil set;
    long drift;
    const char *error;
#ifndef FP486_WIN
    int dst;
#endif
    /* Each setting() reuses cfg_get's buffer: done with the zone first. */
    zone_rule(&z);
    if (!server)
        server = setting("NTP_SERVER", NTP_DEFAULT_SERVER);
#ifndef FP486_GUI
    out("Asking %s for the time...\n", server);
#endif
    if ((error = net_time(server, &t)) != NULL) {
        out("No time: %s.\n", error);
        return 1;
    }
    if ((error = clock_set(&t, &z, &set, &drift)) != NULL) {
        out("%s.\n", error);
        return 1;
    }
    out("Clock set to ");
#ifdef FP486_WIN
    print_civil(&set, "in Windows' time zone");
#else
    tz_offset(&z, t.seconds, &dst);
    print_civil(&set, dst ? z.dst_name : z.std_name);
#endif
    out(" from %u.%u.%u.%u", t.address[0], t.address[1], t.address[2], t.address[3]);
    if (drift)
        out(" (it was %ld s %s).\n", drift < 0 ? -drift : drift, drift < 0 ? "slow" : "fast");
    else
        out(" (it was right).\n");
    return 0;
}

static int set_zone(const char *text)
{
    struct tz z;
    const char *error, *rule = text;
    char *end;
    long n = strtol(text, &end, 10);
    int i;
    if (end != text && !*end) {
        if (n < 1 || n > TZ_ZONES) {
            out("Pick a zone from 1 to %d.\n", TZ_ZONES);
            return 2;
        }
        rule = tz_zones[n - 1].rule;
    } else if (!tz_parse(text, &z)) {
        out("%s is not a POSIX TZ rule such as CET-1CEST,M3.5.0,M10.5.0/3.\n", text);
        return 2;
    }
    if ((error = fs_open()) != NULL || (error = cfg_load()) != NULL) {
        out("SD card: %s\n", error);
        return 1;
    }
    cfg_set("TZ", rule);
    if ((error = cfg_save()) != NULL) {
        out("%s: %s\n", CFG_NAME, error);
        return 1;
    }
    i = tz_find(rule);
    out("Time zone %s (TZ=%s). FP486 TIME /SYNC sets the clock in it.\n", i >= 0 ? tz_zones[i].name : "set",
        rule);
    return 0;
}

static void list_zones(const char *current)
{
    int i;
    outs("Time zones (FP486 TIME /ZONE n, or /ZONE with a POSIX TZ rule):");
    for (i = 0; i < TZ_ZONES; i++)
        out("%c%2d  %-40s %s\n", strcmp(tz_zones[i].rule, current) ? ' ' : '*', i + 1, tz_zones[i].name,
            tz_zones[i].rule);
}

int cmd_time(int argc, char **argv)
{
    struct tz z;
    struct civil now;
    char zone[48];
    const char *rule;
    if (argc >= 1 && !stricmp(argv[0], "/SYNC") && argc <= 2)
        return sync_clock(argc == 2 ? argv[1] : NULL);
    if (argc >= 1 && !stricmp(argv[0], "/ZONE") && argc <= 2) {
        if (argc == 2)
            return set_zone(argv[1]);
        list_zones(zone_rule(&z));
        return 0;
    }
    if (argc)
        return usage_error(argv[0]);
    rule = zone_rule(&z);
    zone_text(zone, sizeof(zone), rule);
    out("Clock        ");
    if (clock_get(&now)) {
        u32 local = seconds_from_civil(&now);
        int dst;
        /* Close enough to UTC to tell summer time. */
        tz_offset(&z, local - (u32)z.std, &dst);
        print_civil(&now, dst ? z.dst_name : z.std_name);
        out("\n");
    } else
        out("unreadable\n");
#ifdef FP486_WIN
    out("Time zone    Windows' own (TZ: %s)\n", zone);
#else
    out("Time zone    %s\n", zone);
#endif
    out("Time server  %s\n", setting("NTP_SERVER", NTP_DEFAULT_SERVER));
    return 0;
}
