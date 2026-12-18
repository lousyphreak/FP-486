// FP-486 startup configuration shared between POST and Setup.
#ifndef QMTECH_SD_H
#define QMTECH_SD_H

#define CFG_FILE "FP486.CFG"
#define CFG_SIZE 4096
#define CFG_PATH 256

extern const char *QmtechCardError;
extern const char *QmtechMedia[3];
extern const char *const QmtechBootNames[3];
int qmtech_same(const char *a, const char *b);
int qmtech_get(const char *key, char *dest, int size, const char *fallback);
const char *qmtech_set(const char *key, const char *value);
const char *qmtech_save(void);
const char *qmtech_cd_setup(const char *path, int mount);
const char *qmtech_extent(const char *name, unsigned *bytes, unsigned *sector);
void qmtech_boot_order(int *order);
void qmtech_apply_settings(void);
#endif
