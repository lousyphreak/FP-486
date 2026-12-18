// The same FAT32 volume and code page as FP486.EXE.
#ifndef QMTECH_FAT_H
#define QMTECH_FAT_H
#include "../../../dos/fp486/ffconf.h"
#undef FF_USE_STRFUNC
#define FF_USE_STRFUNC 0
#include "ff.h"
#include "diskio.h"
#endif
