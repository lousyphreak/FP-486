/* FP486.CFG: kept as its lines, so comments and other keys survive. */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "card.h"
#include "cfg.h"
#include "fp486.h"

#define MAX_LINES 128
#define LINE_LEN 256

static char lines[MAX_LINES][LINE_LEN];
static int line_count, loaded, changed;

/* The key of a line (upper case) and where its value starts; 0 if the line
   sets none. */
static int line_key(const char *line, char *key, const char **value)
{
    const char *eq = strchr(line, '='), *semi = strchr(line, ';'), *p = line;
    int n = 0;
    if (!eq || (semi && semi < eq))
        return 0;
    while (*p == ' ' || *p == '\t')
        p++;
    while (p < eq && n < 31)
        key[n++] = (char)toupper((unsigned char)*p++);
    while (n && (key[n - 1] == ' ' || key[n - 1] == '\t'))
        n--;
    key[n] = 0;
    for (p = eq + 1; *p == ' ' || *p == '\t'; p++)
        ;
    *value = p;
    return n != 0;
}

const char *cfg_load(void)
{
    static FIL f;
    static char text[CFG_MAX_BYTES + 1];
    const char *error = fs_open();
    FRESULT r;
    UINT got;
    char *p;
    if (error)
        return error;
    if (loaded)
        return NULL;
    line_count = 0;
    r = f_open(&f, CFG_NAME, FA_READ);
    if (r == FR_NO_FILE) {
        loaded = 1;
        return NULL;
    }
    if (r != FR_OK)
        return fs_error(r);
    if (f_size(&f) > CFG_MAX_BYTES) {
        f_close(&f);
        return CFG_NAME " is larger than the BIOS reads (4096 bytes)";
    }
    r = f_read(&f, text, CFG_MAX_BYTES, &got);
    f_close(&f);
    if (r != FR_OK)
        return fs_error(r);
    text[got] = 0;
    for (p = text; *p && line_count < MAX_LINES;) {
        char *eol = strchr(p, '\n'), *end;
        if (!eol)
            eol = p + strlen(p);
        end = eol;
        if (end > p && end[-1] == '\r')
            end--;
        if (end - p >= LINE_LEN)
            end = p + LINE_LEN - 1;
        memcpy(lines[line_count], p, (size_t)(end - p));
        lines[line_count++][end - p] = 0;
        p = *eol ? eol + 1 : eol;
    }
    loaded = 1;
    return NULL;
}

void cfg_forget(void)
{
    loaded = changed = 0;
}

const char *cfg_get(const char *key)
{
    static char value[LINE_LEN];
    char k[32];
    const char *v;
    int i;
    for (i = line_count - 1; i >= 0; i--)
        if (line_key(lines[i], k, &v) && !stricmp(k, key)) {
            const char *semi = strchr(v, ';');
            size_t n = semi ? (size_t)(semi - v) : strlen(v);
            while (n && (v[n - 1] == ' ' || v[n - 1] == '\t'))
                n--;
            memcpy(value, v, n);
            value[n] = 0;
            return value;
        }
    return NULL;
}

void cfg_set(const char *key, const char *value)
{
    char k[32];
    const char *v;
    int i, found = -1;
    for (i = 0; i < line_count; i++)
        if (line_key(lines[i], k, &v) && !stricmp(k, key)) {
            if (found < 0)
                found = i;
            else
                lines[i][0] = 0x7f;  /* a later duplicate: dropped */
        }
    if (found < 0 && !value)
        return;
    if (found < 0) {
        if (line_count == MAX_LINES)
            return;
        found = line_count++;
    }
    if (value)
        snprintf(lines[found], LINE_LEN, "%s=%s", key, value);
    else
        lines[found][0] = 0x7f;
    /* Drop the removed lines. */
    for (i = 0; i < line_count;)
        if (lines[i][0] == 0x7f) {
            memmove(lines[i], lines[i + 1], (size_t)(line_count - i - 1) * LINE_LEN);
            line_count--;
        } else
            i++;
    changed = 1;
}

const char *cfg_save(void)
{
    static FIL f;
    static char text[CFG_MAX_BYTES + 1];
    size_t n = 0;
    UINT put;
    FRESULT r;
    int i;
    if (!changed)
        return NULL;
    for (i = 0; i < line_count; i++) {
        size_t len = strlen(lines[i]);
        if (n + len + 2 > CFG_MAX_BYTES)
            return CFG_NAME " would grow beyond the 4096 bytes the BIOS reads";
        memcpy(text + n, lines[i], len);
        n += len;
        text[n++] = '\r';
        text[n++] = '\n';
    }
    /* A new contiguous file next to the old one, then the swap. */
    f_unlink("FP486.NEW");
    r = f_open(&f, "FP486.NEW", FA_WRITE | FA_CREATE_NEW);
    if (r == FR_OK && n)
        r = f_expand(&f, (FSIZE_t)n, 1);
    if (r == FR_OK)
        r = f_write(&f, text, (UINT)n, &put);
    if (r == FR_OK && put != n)
        r = FR_DENIED;
    if (r == FR_OK)
        r = f_close(&f);
    else
        f_close(&f);
    if (r == FR_OK) {
        r = f_unlink(CFG_NAME);
        if (r == FR_NO_FILE)
            r = FR_OK;
    }
    if (r == FR_OK)
        r = f_rename("FP486.NEW", CFG_NAME);
    if (r != FR_OK)
        return fs_error(r);
    changed = 0;
    return NULL;
}

void cfg_print(void)
{
    int i;
    if (!line_count)
        out("%s is empty or missing: the BIOS mounts HDD.IMG, FDD.IMG and CD.CUE or CD.ISO.\n", CFG_NAME);
    for (i = 0; i < line_count; i++)
        out("%s\n", lines[i]);
}
