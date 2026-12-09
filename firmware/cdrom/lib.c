/* What the firmware needs from a C library, and the CD sector arithmetic
 * 86Box uses: FRAMES_TO_MSF on 64-bit values, the EDC (86Box's cdrom_crc32
 * in src/utils/crc32.c, polynomial D8018001h reflected) and the ECC
 * (cdrom_compute_ecc_block in src/cdrom/cdrom.c, 86Box v6.0, by Miran Grca
 * and the other 86Box authors).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

#ifndef CD_NATIVE
void *
memset(void *d, int c, size_t n)
{
    uint8_t *p = d;
    while (n--)
        *p++ = (uint8_t) c;
    return d;
}

void *
memcpy(void *d, const void *s, size_t n)
{
    uint8_t       *p = d;
    const uint8_t *q = s;
    while (n--)
        *p++ = *q++;
    return d;
}

void *
memmove(void *d, const void *s, size_t n)
{
    uint8_t       *p = d;
    const uint8_t *q = s;
    if (p < q)
        while (n--)
            *p++ = *q++;
    else
        while (n--)
            p[n] = q[n];
    return d;
}

int
memcmp(const void *a, const void *b, size_t n)
{
    const uint8_t *p = a, *q = b;
    for (; n; n--, p++, q++)
        if (*p != *q)
            return *p - *q;
    return 0;
}

size_t
strlen(const char *s)
{
    size_t n = 0;
    while (s[n])
        n++;
    return n;
}
#endif

/* 64-bit by 32-bit division without libgcc. */
uint64_t
u64_divmod(uint64_t n, uint32_t d, uint32_t *rem)
{
    uint64_t q = 0, r = 0;
    for (int i = 63; i >= 0; i--) {
        r = (r << 1) | ((n >> i) & 1);
        if (r >= d) {
            r -= d;
            q |= (uint64_t) 1 << i;
        }
    }
    if (rem)
        *rem = (uint32_t) r;
    return q;
}

void
frames_to_msf(uint64_t value, int *m, int *s, int *f)
{
    uint32_t r;
    if (!(value >> 32)) {
        uint32_t v = (uint32_t) value;
        *f = (v % 75) & 0xff;
        v /= 75;
        *s = (v % 60) & 0xff;
        v /= 60;
        *m = v & 0xff;
        return;
    }
    value = u64_divmod(value, 75, &r);
    *f    = r & 0xff;
    value = u64_divmod(value, 60, &r);
    *s    = r & 0xff;
    *m    = (int) (value & 0xff);
}

static uint32_t edc_table[256];
static uint8_t  f_lut[256], b_lut[256];

static void
lib_init_tables(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t p = i;
        for (int k = 0; k < 8; k++)
            p = (p & 1) ? (p >> 1) ^ 0xd8018001u : p >> 1;
        edc_table[i] = p;
        f_lut[i]     = (uint8_t) ((i << 1) ^ (i & 0x80 ? 0x11d : 0));
        b_lut[i ^ f_lut[i]] = (uint8_t) i;
    }
}

/* cdrom_crc32(0xffffffff, p, n) ^ 0xffffffff of 86Box: the EDC. */
uint32_t
edc_crc32(uint32_t crc, const uint8_t *p, uint32_t n)
{
    if (!edc_table[1])
        lib_init_tables();
    while (n--)
        crc = (crc >> 8) ^ edc_table[(crc ^ *p++) & 0xff];
    return crc;
}

void
ecc_block(uint8_t *parity, const uint8_t *data, uint32_t major_count, uint32_t minor_count,
          uint32_t major_mult, uint32_t minor_inc, int m2f1)
{
    uint32_t size = major_count * minor_count;

    if (!edc_table[1])
        lib_init_tables();
    for (uint32_t major = 0; major < major_count; ++major) {
        uint32_t index = (major >> 1) * major_mult + (major & 1);
        uint8_t  ecc_a = 0;
        uint8_t  ecc_b = 0;

        for (uint32_t minor = 0; minor < minor_count; ++minor) {
            uint8_t temp = data[index];

            if (m2f1 && (index < 4))
                temp = 0x00;

            index += minor_inc;

            if (index >= size)
                index -= size;

            ecc_a ^= temp;
            ecc_b ^= temp;
            ecc_a = f_lut[ecc_a];
        }

        parity[major]               = b_lut[f_lut[ecc_a] ^ ecc_b];
        parity[major + major_count] = parity[major] ^ ecc_b;
    }
}
