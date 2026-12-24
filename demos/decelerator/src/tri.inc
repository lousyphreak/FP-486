/* One triangle set-up routine, by what the includer defines:
 *   A_UV, A_W, A_RGB, A_ALPHA, A_Z   the attributes
 *
 * The card walks the scan lines upwards from the lowest vertex along the
 * long edge (a to c) and steps the attributes along that edge, then across
 * the line. There is no division here: inverse[n] is 2^30 / n for lengths in
 * 1/16 pixel. Lengths under a pixel count as one pixel, which keeps every
 * slope in range. */
#define NONE
#define ATTRIBUTE(M, ALONG, ACROSS, START) \
    ALONG = MUL26(c->M - a->M, inv02); \
    d = MUL26(b->M - a->M - MUL4(ALONG, h01), invw); \
    ACROSS = d; \
    START = a->M + MUL4(ALONG, py);
{
    const vtx *t;
    s32 r0, r1, r2, h02, h01, h12, py, inv02, invw, s02, d, along, across, start, ltr;

    if (a->y < b->y) { t = a; a = b; b = t; }
    if (b->y < c->y) {
        t = b; b = c; c = t;
        if (a->y < b->y) { t = a; a = b; b = t; }
    }
    r0 = (a->y + 15) >> 4;                      /* one below the lowest line */
    r2 = (c->y + 15) >> 4;                      /* the highest line */
    if (r0 == r2 || r2 >= SH || r0 <= 0) return NONE;
    if ((a->x & b->x & c->x) < 0) return NONE;
    if (a->x >= SW * 16 && b->x >= SW * 16 && c->x >= SW * 16) return NONE;
    r1 = (b->y + 15) >> 4;
    h02 = a->y - c->y;
    h01 = a->y - b->y;
    h12 = b->y - c->y;
    py = a->y - ((r0 - 1) << 4);                /* 1 to 16 */
    inv02 = inverse[h02];
    s02 = MUL10(c->x - a->x, inv02);
    d = b->x - a->x - (MUL4(s02, h01) >> 16);   /* the widest scan line */
    ltr = 0x80000000;
    if (d < 0) { d = -d; ltr = 0; }
    if (d == 0) return NONE;
    stat_pixels += tri_visible(a, b, c, (u32)(d >> 1) * h02 >> 8);
    invw = inverse[d];

#ifdef A_W
    ATTRIBUTE(w, along, across, start)
    TRI(T_WX, across); TRI(T_WY, along); TRI(T_WS, start);
#endif
#ifdef A_UV
    ATTRIBUTE(u, along, across, start)
    TRI(T_UX, across); TRI(T_UY, along); TRI(T_US, start);
    ATTRIBUTE(v, along, across, start)
    TRI(T_VX, across); TRI(T_VY, along); TRI(T_VS, start);
#endif
#ifdef A_RGB
    {
        s32 along2, across2, start2;
        ATTRIBUTE(g, along, across, start)
        ATTRIBUTE(b, along2, across2, start2)
        TRI(T_GBX, PACK(across, across2)); TRI(T_GBY, PACK(along, along2)); TRI(T_GBS, PACK(start, start2));
        ATTRIBUTE(r, along2, across2, start2)
#ifdef A_ALPHA
        ATTRIBUTE(a, along, across, start)
#else
        along = across = 0; start = 0x7f80;
#endif
        TRI(T_ARX, PACK(across, across2)); TRI(T_ARY, PACK(along, along2)); TRI(T_ARS, PACK(start, start2));
    }
#endif
#ifdef A_Z
    ATTRIBUTE(z, along, across, start)
    TRI(T_ZX, across); TRI(T_ZY, along); TRI(T_ZS, start);
#endif

    /* The short edges, bottom to middle and middle to top */
    along = across = 0;
    start = d = b->x << 16;
    if (h01) {
        along = MUL10(b->x - a->x, inverse[h01]);
        start = (a->x << 16) + MUL4(along, py);
    }
    if (h12) {
        across = MUL10(c->x - b->x, inverse[h12]);
        d += MUL4(across, b->y - ((r1 - 1) << 4));
    }
    TRI(T_X12, across); TRI(T_XE12, d); TRI(T_X01, along); TRI(T_XE01, start);
    TRI(T_X02, s02); TRI(T_XS, (a->x << 16) + MUL4(s02, py)); TRI(T_YS, r0 - 1);
    TRI(T_GO, ltr | (r0 - r1) << 16 | (r1 - r2));
    stat_tris++;
}
#undef ATTRIBUTE
#undef NONE
#undef A_UV
#undef A_W
#undef A_RGB
#undef A_ALPHA
#undef A_Z
