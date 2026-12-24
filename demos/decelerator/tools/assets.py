#!/usr/bin/env python3
"""Builds the demo's lettering from one stroke font: the text texture (A4B4,
256x256) with its glyph table, and the logo's solid letters.

    assets.py FONT.h LOGO.h [PREVIEW.png]
"""
import math
import sys
from PIL import Image, ImageDraw, ImageFilter

# Strokes on a grid 4 wide and 6 high, y up.
F = {
    'A': [[(0, 0), (0, 5), (1, 6), (3, 6), (4, 5), (4, 0)], [(0, 2.5), (4, 2.5)]],
    'B': [[(0, 0), (0, 6), (3.2, 6), (4, 5.2), (4, 3.9), (3.2, 3.1), (0, 3.1)], [(3.2, 3.1), (4, 2.3), (4, .8), (3.2, 0), (0, 0)]],
    'C': [[(4, 6), (1, 6), (0, 5), (0, 1), (1, 0), (4, 0)]],
    'D': [[(0, 0), (0, 6), (3, 6), (4, 5), (4, 1), (3, 0), (0, 0)]],
    'E': [[(4, 6), (0, 6), (0, 0), (4, 0)], [(0, 3.1), (3.3, 3.1)]],
    'F': [[(4, 6), (0, 6), (0, 0)], [(0, 3), (3.3, 3)]],
    'G': [[(4, 6), (1, 6), (0, 5), (0, 1), (1, 0), (4, 0), (4, 3), (2.2, 3)]],
    'H': [[(0, 0), (0, 6)], [(4, 0), (4, 6)], [(0, 3), (4, 3)]],
    'I': [[(0, 0), (0, 6)]],
    'J': [[(3.6, 6), (3.6, 1), (2.6, 0), (0, 0)]],
    'K': [[(0, 0), (0, 6)], [(0, 3), (1.4, 3), (4, 6)], [(1.4, 3), (4, 0)]],
    'L': [[(0, 6), (0, 0), (3.8, 0)]],
    'M': [[(0, 0), (0, 6), (2.5, 3), (5, 6), (5, 0)]],
    'N': [[(0, 0), (0, 6), (4, 0), (4, 6)]],
    'O': [[(1, 0), (0, 1), (0, 5), (1, 6), (3, 6), (4, 5), (4, 1), (3, 0), (1, 0)]],
    'P': [[(0, 0), (0, 6), (3, 6), (4, 5), (4, 3.6), (3, 2.6), (0, 2.6)]],
    'Q': [[(1, 0), (0, 1), (0, 5), (1, 6), (3, 6), (4, 5), (4, 1), (3, 0), (1, 0)], [(2.4, 1.8), (4.4, -.4)]],
    'R': [[(0, 0), (0, 6), (3, 6), (4, 5), (4, 3.6), (3, 2.6), (0, 2.6)], [(1.8, 2.6), (4, 0)]],
    'S': [[(4, 6), (1, 6), (0, 5), (0, 4), (1, 3), (3, 3), (4, 2), (4, 1), (3, 0), (0, 0)]],
    'T': [[(0, 6), (4.4, 6)], [(2.2, 6), (2.2, 0)]],
    'U': [[(0, 6), (0, 1), (1, 0), (3, 0), (4, 1), (4, 6)]],
    'V': [[(0, 6), (2.1, 0), (4.2, 6)]],
    'W': [[(0, 6), (1.3, 0), (2.8, 4), (4.3, 0), (5.6, 6)]],
    'X': [[(0, 0), (4, 6)], [(0, 6), (4, 0)]],
    'Y': [[(0, 6), (2.1, 3), (4.2, 6)], [(2.1, 3), (2.1, 0)]],
    'Z': [[(0, 6), (4, 6), (0, 0), (4, 0)]],
    '0': [[(1, 0), (0, 1), (0, 5), (1, 6), (3, 6), (4, 5), (4, 1), (3, 0), (1, 0)]],
    '1': [[(.9, 4.8), (2.1, 6), (2.1, 0)]],
    '2': [[(0, 6), (3, 6), (4, 5), (4, 4), (3, 3.1), (1, 3.1), (0, 2.1), (0, 0), (4, 0)]],
    '3': [[(0, 6), (3, 6), (4, 5), (4, 4), (3.1, 3.1), (4, 2.2), (4, 1), (3, 0), (0, 0)], [(1.2, 3.1), (3.1, 3.1)]],
    '4': [[(3.2, 0), (3.2, 6), (0, 1.8), (4.3, 1.8)]],
    '5': [[(4, 6), (0, 6), (0, 3.5), (3, 3.5), (4, 2.5), (4, 1), (3, 0), (0, 0)]],
    '6': [[(3.8, 6), (1, 6), (0, 5), (0, 1), (1, 0), (3, 0), (4, 1), (4, 2.5), (3, 3.5), (0, 3.5)]],
    '7': [[(0, 6), (4, 6), (1.6, 0)]],
    '8': [[(1, 3.1), (0, 4), (0, 5), (1, 6), (3, 6), (4, 5), (4, 4), (3, 3.1), (1, 3.1), (0, 2.2), (0, 1), (1, 0), (3, 0), (4, 1), (4, 2.2), (3, 3.1)]],
    '9': [[(.2, 0), (3, 0), (4, 1), (4, 5), (3, 6), (1, 6), (0, 5), (0, 3.5), (1, 2.5), (4, 2.5)]],
    '.': [[(0, 0), (0, .02)]], ',': [[(.3, .1), (-.3, -1.2)]], ':': [[(0, .9), (0, .92)], [(0, 4), (0, 4.02)]],
    '-': [[(0, 3), (2.2, 3)]], '/': [[(0, -.6), (2.8, 6.6)]], "'": [[(0, 6.2), (0, 4.6)]],
    '!': [[(0, 6), (0, 2)], [(0, 0), (0, .02)]],
    '?': [[(0, 6), (3, 6), (4, 5), (4, 4), (2.2, 2.6), (2.2, 1.9)], [(2.2, 0), (2.2, .02)]],
    '+': [[(0, 3), (3, 3)], [(1.5, 1.5), (1.5, 4.5)]], '=': [[(0, 2), (3, 2)], [(0, 4), (3, 4)]],
    '%': [[(0, 0), (4, 6)], [(.3, 5.6), (.3, 5.2)], [(3.7, .8), (3.7, .4)]],
    '&': [[(4.2, 0), (.8, 4.2), (.8, 5.2), (1.5, 6), (2.3, 6), (3, 5.2), (3, 4.4), (0, 2.2), (0, 1), (1, 0), (2.4, 0), (4.2, 2.4)]],
    '(': [[(1.2, 7), (0, 5.4), (0, .6), (1.2, -1)]], ')': [[(0, 7), (1.2, 5.4), (1.2, .6), (0, -1)]],
}
SHEET = 256
OVER = 8


def outline(points, half, closed):
    """The left and right side of a stroke, with mitred corners."""
    n = len(points)
    left, right = [], []
    for i, (x, y) in enumerate(points):
        prev = points[i - 1] if i else (points[-2] if closed else None)
        following = points[i + 1] if i + 1 < n else (points[1] if closed else None)
        d = []
        for a, b in ((prev, (x, y)), ((x, y), following)):
            if a and b:
                length = math.hypot(b[0] - a[0], b[1] - a[1])
                d.append(((b[0] - a[0]) / length, (b[1] - a[1]) / length))
        if len(d) == 1:
            nx, ny = -d[0][1], d[0][0]
        else:
            nx, ny = -d[0][1] - d[1][1], d[0][0] + d[1][0]
            scale = nx * -d[0][1] + ny * d[0][0]
            scale = max(scale, .35 * math.hypot(nx, ny))
            nx, ny = nx / scale, ny / scale
        left.append((x + nx * half, y + ny * half))
        right.append((x - nx * half, y - ny * half))
    return left, right


def pieces(char, half):
    """The strokes of a letter as quads that share their mitred edges, with
    open ends lengthened to square corners."""
    out = []
    for stroke in F[char]:
        points = [tuple(map(float, p)) for p in stroke]
        closed = points[0] == points[-1]
        if not closed:
            for end, other in ((0, 1), (-1, -2)):
                (x, y), (ox, oy) = points[end], points[other]
                length = math.hypot(x - ox, y - oy)
                touch = any(abs(x - px) < 1e-6 for s in F[char] if s is not stroke for px, _ in s) and \
                    any(on_stroke((x, y), s) for s in F[char] if s is not stroke)
                grow = 0 if touch else half
                points[end] = (x + (x - ox) / length * grow, y + (y - oy) / length * grow)
        left, right = outline(points, half, closed)
        out.append((left, right, closed))
    return out


def on_stroke(p, stroke):
    for a, b in zip(stroke, stroke[1:]):
        length = math.hypot(b[0] - a[0], b[1] - a[1])
        cross = (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])
        along = ((p[0] - a[0]) * (b[0] - a[0]) + (p[1] - a[1]) * (b[1] - a[1])) / length
        if abs(cross) < 1e-6 and -1e-6 <= along <= length + 1e-6:
            return True
    return False


def width(char):
    return max(x for s in F[char] for x, _ in s) if char in F else 2


def sheet():
    """Two sizes: capitals 26 and 11 pixels high. High nibble alpha (glyph and
    a soft shadow), low nibble 0 shadow to 15 glyph."""
    alpha = Image.new('L', (SHEET, SHEET))
    shade = Image.new('L', (SHEET, SHEET))
    glyphs = []
    x = y = 0
    for cap, half, pad, row in ((26, .5, 3, 34), (11, .56, 2, 17)):
        unit = (cap - 2 * half * cap / 7) / 6
        first = {}
        for code in range(33, 97):
            char = chr(code)
            if char not in F:
                first[code] = (0, 0, 0, 0)
                continue
            w = math.ceil(width(char) * unit + 2 * half * unit) + 2 * pad
            if x + w > SHEET:
                x, y = 0, y + row
            big = Image.new('L', (w * OVER, row * OVER))
            draw = ImageDraw.Draw(big)
            # The descenders of , ( ) / Q take the lower padding.
            base = pad + 1 + cap - half * unit
            for left, right, _ in pieces(char, half):
                place = lambda p: ((pad + (p[0] + half) * unit) * OVER, (base - p[1] * unit) * OVER)
                for i in range(len(left) - 1):
                    draw.polygon([place(q) for q in (left[i], left[i + 1], right[i + 1], right[i])], fill=255)
            if cap == 26:
                shadow = big.filter(ImageFilter.GaussianBlur(1.6 * OVER)).resize((w, row), Image.BOX)
                gain = 1.5
            else:
                shadow = big.filter(ImageFilter.GaussianBlur(.8 * OVER)).resize((w, row), Image.BOX)
                gain = 1.8
            glyph = big.resize((w, row), Image.BOX)
            both = Image.eval(shadow, lambda v: min(255, int(v * gain)))
            for j in range(row):
                for i in range(w):
                    g, s = glyph.getpixel((i, j)), both.getpixel((i, j))
                    a = max(g, s)
                    alpha.putpixel((x + i, y + j), a)
                    shade.putpixel((x + i, y + j), 255 * g // a if a else 0)
            first[code] = (x, y, w, w - 2 * pad)
            x += w
        x, y = 0, y + row
        glyphs.append(first)
    data = bytes((((a + 8) * 15 // 255) & 15) << 4 | (((b + 8) * 15 // 255) & 15)
                 for a, b in zip(alpha.tobytes(), shade.tobytes()))
    assert y <= SHEET, y
    return data, glyphs, alpha, shade


def logo(text, half=.62, depth=1.3):
    """Vertices (x, y, z, nx, ny, nz; from the letter's centre) and triangles of
    the solid letters. The
    normals of the faces lean outwards, so reflections run across the strokes
    like on a bevel."""
    vertices, triangles, letters = [], [], []
    pen = 0

    def vertex(*v):
        length = math.sqrt(sum(c * c for c in v[3:]))
        v = tuple(round(c, 4) for c in v[:3]) + tuple(round(c / length, 4) for c in v[3:])
        if v in index:
            return index[v]
        index[v] = len(vertices)
        vertices.append(v)
        return index[v]

    for char in text:
        index = {}
        half_width = width(char) / 2
        first = (len(vertices), len(triangles))
        for left, right, closed in pieces(char, half):
            n = len(left)
            for i in range(n - 1):
                quad = left[i], left[i + 1], right[i + 1], right[i]
                # front (z = -depth) and back
                middle = [((left[k][0] + right[k][0]) / 2, (left[k][1] + right[k][1]) / 2) for k in (i, i + 1)]
                lean = [(q[0] - m[0], q[1] - m[1]) for q, m in zip(quad, (middle[0], middle[1], middle[1], middle[0]))]
                front = [vertex(q[0] - half_width, q[1] - 3, -depth, l[0] * 1.5, l[1] * 1.5 + .42, -1) for q, l in zip(quad, lean)]
                back = [vertex(q[0] - half_width, q[1] - 3, depth, l[0] * 1.5, l[1] * 1.5 + .42, 1) for q, l in zip(quad, lean)]
                triangles += [(front[0], front[1], front[2]), (front[0], front[2], front[3])]
                triangles += [(back[0], back[2], back[1]), (back[0], back[3], back[2])]
                sides = [(left[i + 1], left[i]), (right[i], right[i + 1])]
                if not closed and i == 0:
                    sides.append((left[0], right[0]))
                if not closed and i == n - 2:
                    sides.append((right[-1], left[-1]))
                for a, b in sides:
                    nx, ny = b[1] - a[1], a[0] - b[0]
                    length = math.hypot(nx, ny)
                    nx, ny = -nx / length, -ny / length
                    s = [vertex(p[0] - half_width, p[1] - 3, z, nx, ny, nz) for p, z, nz in
                         ((a, -depth, -.35), (b, -depth, -.35), (b, depth, .35), (a, depth, .35))]
                    triangles += [(s[0], s[1], s[2]), (s[0], s[2], s[3])]
        letters.append((*first, len(vertices) - first[0], len(triangles) - first[1], pen + width(char) / 2))
        pen += width(char) + 2 * half + .75
    middle = (pen - .75 - 2 * half) / 2
    letters = [(*l[:4], l[4] - middle) for l in letters]
    # Wind every triangle so that its normal agrees with its vertices'.
    fixed = []
    for a, b, c in triangles:
        va, vb, vc = vertices[a], vertices[b], vertices[c]
        u = [vb[i] - va[i] for i in range(3)]
        w = [vc[i] - va[i] for i in range(3)]
        normal = (u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0])
        facing = sum(normal[i] * (va[3 + i] + vb[3 + i] + vc[3 + i]) for i in range(3))
        if sum(c * c for c in normal) > 1e-9:
            fixed.append((a, b, c) if facing > 0 else (a, c, b))
        else:
            fixed.append((a, a, a))
    return vertices, fixed, letters


def rows(values, per_line=16):
    values = list(values)
    return ',\n'.join('    ' + ', '.join(map(str, values[i:i + per_line])) for i in range(0, len(values), per_line))


def main():
    data, glyphs, alpha, shade = sheet()
    out = ['/* Built by tools/assets.py. */',
           'typedef struct { unsigned char x, y, w, advance; } glyph;',
           'static const glyph font_glyphs[2][64] = {']
    for size in glyphs:
        out.append('{\n' + ',\n'.join('    {%d, %d, %d, %d}' % size[c] for c in range(33, 97)) + '\n},')
    out.append('};')
    words = [int.from_bytes(data[i:i + 4], 'little') for i in range(0, len(data), 4)]
    # Runs of equal words: (count, word)
    runs = []
    for w in words:
        if runs and runs[-1][1] == w and runs[-1][0] < 65535:
            runs[-1][0] += 1
        else:
            runs.append([1, w])
    literal, packed = [], []
    for count, word in runs:
        if count > 1:
            if literal:
                packed += [len(literal) | 0x10000] + literal
                literal = []
            packed += [count, word]
        else:
            literal.append(word)
    if literal:
        packed += [len(literal) | 0x10000] + literal
    out.append('/* Runs: a count and a word, or 10000h + n and n words. */')
    out.append('static const unsigned int font_runs[%d] = {\n%s\n};' % (len(packed), rows(map(hex, packed), 10)))
    open(sys.argv[1], 'w').write('\n'.join(out) + '\n')
    vertices, triangles, letters = logo('DECELERATOR')
    out = ['/* Built by tools/assets.py. */']
    out.append('#define LOGO_VERTICES %d\n#define LOGO_TRIANGLES %d\n#define LOGO_LETTERS %d' %
               (len(vertices), len(triangles), len(letters)))
    out.append('static const float logo_vertices[LOGO_VERTICES][6] = {\n%s\n};' %
               ',\n'.join('    {%s}' % ', '.join('%.4ff' % c for c in v) for v in vertices))
    out.append('static const unsigned short logo_triangles[LOGO_TRIANGLES][3] = {\n%s\n};' %
               rows(('{%d, %d, %d}' % t for t in triangles), 6))
    out.append('/* first vertex, first triangle, their numbers; centre */')
    out.append('static const struct { int vertex, triangle, vertices, triangles; float x; } logo_letters[LOGO_LETTERS] = {\n%s\n};' %
               ',\n'.join('    {%d, %d, %d, %d, %.3ff}' % l for l in letters))
    open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
    if len(sys.argv) > 3:
        picture = Image.composite(shade, Image.new('L', shade.size, 90), alpha)
        picture.resize((1024, 1024), Image.NEAREST).save(sys.argv[3])
    print('font %d bytes, logo %d vertices, %d triangles' % (len(packed) * 4, len(vertices), len(triangles)))


main()
