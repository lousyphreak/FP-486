// Where the G3D core has the texels of a Voodoo texture (TEXn+3 bit 1). Whoever
// downloads textures writes them there; g3d_tmu.sv and g3d_model.cpp read them there.
//
// The levels follow each other as in the Voodoo: 0 is 256 texels long, 8 is 1x1.
// Every level has at least 4 texels, 8x1 and 4x1 (1x8, 1x4) count double. With
// `split` only the even or odd levels are there. A level starts at a multiple
// of its own size.
//
// Within a level the order is our own. Texels are in blocks of 4x4, which the
// core reads whole; the blocks are row by row, and so are the texels in a block:
//
//     at least 4 texels wide and high:  16 a block, {t[1:0], s[1:0]} is the place in it
//     at least 4 wide, 1 or 2 high:      8 a block, {t[0], s[1:0]}
//     1 or 2 wide:                       8 a block, {t[1:0], s[0]}
//
// So the four (8 bits a texel) or two (16 bits) texels of a dword that the
// CPU writes stay together in an aligned dword, unless the level is only 1 or
// 2 texels wide: then a dword of 8-bit texels has only two that count, and they go
// to the upper or lower half of a dword (byte enables).
//
// Bytes: base + offset, where bits 27-22 are the base's and bits 21-0 those of
// the sum: 4 MiB belong to a texture unit and addresses wrap within them. A
// block that crosses the end does not wrap; no texture of Glide's does.
#pragma once
#include <algorithm>
#include <cstdint>

namespace g3d_voodoo {
struct Texture {
    int aspect = 0;                         // log2 of the long side to the short one, 0 to 3 (tLOD 22-21)
    bool s_wider = true;                    // tLOD bit 20
    bool split = false, odd = false;        // tLOD bits 19 and 18
    bool wide = false;                      // 16 bits a texel (tformat >= 8)
};
// log2 of a level's width and height, 0 to 8. Level 9 (split and odd, LOD 8) is 1x1.
inline int log_width(const Texture &x, int level) { return std::max(0, 8 - (x.s_wider ? 0 : x.aspect) - level); }
inline int log_height(const Texture &x, int level) { return std::max(0, 8 - (x.s_wider ? x.aspect : 0) - level); }

// Texels that a level takes (Glide: _grMipMapSize)
inline uint32_t level_size(int aspect, int level) {
    int w = std::max(0, 8 - level), h = std::max(0, w - aspect), n = w + h;
    if ((w == 2 || w == 3) && h == 0) n++;
    return 1u << std::max(2, n);
}
// Texels before a level
inline uint32_t level_start(const Texture &x, int level) {
    uint32_t n = 0;
    for (int k = 0; k < level; k++) if (!x.split || (k & 1) == x.odd) n += level_size(x.aspect, k);
    return n;
}
// A LOD's level: with `split`, LODs without a level of their own use the next smaller picture.
inline int level_of(const Texture &x, int lod) { return x.split && (lod & 1) != x.odd ? lod + 1 : lod; }

// The byte of texel s, t of a level, from the texture's base
inline uint32_t texel_offset(const Texture &x, int level, int s, int t) {
    int lw = log_width(x, level), lh = log_height(x, level);
    uint32_t n = level_start(x, level);
    if (lw < 2) n += (t >> 2) * 8 + (t & 3) * 2 + s;
    else n += ((uint32_t)(t >> 2) << (lw - 2)) * (lh < 2 ? 8 : 16) + (s >> 2) * (lh < 2 ? 8 : 16) + (t & 3) * 4 + (s & 3);
    return x.wide ? 2 * n : n;
}
// Its address in DDR3; base as in register TEXn
inline uint32_t texel_address(const Texture &x, uint32_t base, int level, int s, int t) {
    return (base & 0xfc00000) | ((base + texel_offset(x, level, s, t)) & 0x3fffff);
}
}
