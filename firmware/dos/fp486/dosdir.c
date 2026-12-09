/* DOS's own directories, for the setup's file picker. Apart from the card
 * code: the C library's DIR is not FatFs's. */
#include <stdio.h>
#include <string.h>
#ifdef FP486_HOST
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#else
#include <direct.h>
#include <dos.h>
#endif

#include "dosdir.h"

int dos_cwd(char *path, size_t size)
{
    return getcwd(path, size) ? 0 : -1;
}

int dos_list(const char *dir, void (*found)(void *context, const char *name, u32 bytes, int is_dir), void *context)
{
#ifdef FP486_HOST
    DIR *d = opendir(dir[0] ? dir : ".");
    struct dirent *de;
    if (!d)
        return -1;
    while ((de = readdir(d)) != NULL) {
        struct stat st;
        char path[600];
        if (!strcmp(de->d_name, "."))
            continue;
        snprintf(path, sizeof(path), "%s/%s", dir[0] ? dir : ".", de->d_name);
        if (!stat(path, &st))
            found(context, de->d_name, (u32)st.st_size, S_ISDIR(st.st_mode));
    }
    closedir(d);
#else
    struct find_t f;
    char pattern[300];
    size_t n = strlen(dir);
    unsigned rc;
    snprintf(pattern, sizeof(pattern), "%s%s*.*", dir, n && dir[n - 1] != '\\' && dir[n - 1] != ':' ? "\\" : "");
    for (rc = _dos_findfirst(pattern, _A_NORMAL | _A_RDONLY | _A_ARCH | _A_SUBDIR, &f); !rc; rc = _dos_findnext(&f))
        if (strcmp(f.name, "."))
            found(context, f.name, f.size, (f.attrib & _A_SUBDIR) != 0);
    _dos_findclose(&f);
#endif
    return 0;
}
