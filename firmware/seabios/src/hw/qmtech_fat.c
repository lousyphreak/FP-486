// Include FatFs last in the 32-bit POST build, so SeaBIOS's whole-program
// compilation drops unused filesystem operations.
#include "hw/qmtech_fat.h"
#include "ff.c"
#include "ffunicode.c"
