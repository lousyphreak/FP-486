#ifndef FP486_RTC_H
#define FP486_RTC_H

#include <stdint.h>

struct rtc_snapshot {
    uint16_t year;
    uint8_t month, day;
    uint8_t hour, minute, second, weekday;
};

void rtc_init(void);
int rtc_read(struct rtc_snapshot *snapshot);
int rtc_set(const struct rtc_snapshot *snapshot);

#endif
