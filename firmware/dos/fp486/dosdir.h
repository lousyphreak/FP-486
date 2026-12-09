/* DOS's own directories (dosdir.c). */
#ifndef FP486_DOSDIR_H
#define FP486_DOSDIR_H

#include <stddef.h>
#include "hw.h"

/* The current directory. 0 or -1. */
int dos_cwd(char *path, size_t size);
/* Calls found for each entry of dir but ".". 0, or -1 when it cannot be read. */
int dos_list(const char *dir, void (*found)(void *context, const char *name, u32 bytes, int is_dir), void *context);

#endif
