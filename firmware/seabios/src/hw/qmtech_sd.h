// FP-486 startup configuration shared between POST and Setup.
#ifndef QMTECH_SD_H
#define QMTECH_SD_H

#include "fp486_ports.h"

#define CFG_FILE "FP486.CFG"
#define CFG_SIZE 4096
#define CFG_PATH 256

extern const char *QmtechCardError;
extern const char *QmtechMedia[SLOT_COUNT];
extern const char *const QmtechBootNames[SLOT_COUNT];
int qmtech_same(const char *a, const char *b);
int qmtech_get(const char *key, char *dest, int size, const char *fallback);
const char *qmtech_set(const char *key, const char *value);
const char *qmtech_save(void);
const char *qmtech_cd_setup(const char *path, int mount);
const char *qmtech_extent(const char *name, unsigned *bytes, unsigned *sector);
void qmtech_boot_order(int *order);
void qmtech_apply_settings(void);
const char *qmtech_fs_error(int result);
const char *qmtech_mounted(const char *path);
const char *qmtech_fetch(const char *source, const char *path, int transport, const char *server);
void award_transfer_status(char *line);
void award_transfer_progress(const char *what, unsigned done, unsigned size, unsigned ticks);
int qmtech_disconnect(void);
// FP486.CFG TZ= as a zone's name (or the rule), and the zones to pick.
const char *qmtech_zone_name(const char *rule);
int qmtech_zones(const char **names, int max, const char *rule, int *current);
const char *qmtech_zone_rule(int index);
// Sets the RTC from the time server (NTP_SERVER=, else pool.ntp.org) in
// zone TZ=: NULL, or why not. text gets what it was set to.
const char *qmtech_sync_clock(char *text, int size);
void qmtech_startup_path(int slot, char *path);
void qmtech_card_info(char *buf, int length);
void qmtech_wlan_connect(const char *ssid, const char *key, const char *mode);
const char *qmtech_change_file(const char *path, const char *name);
#endif
