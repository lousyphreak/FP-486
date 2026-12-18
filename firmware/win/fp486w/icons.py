#!/usr/bin/env python3
"""Draws FP486W.EXE's icons, in Windows' 16 colours: icons.py DIR."""
import os
import struct
import sys

# The standard palette, by the letters used below ('.' is transparent).
COLOURS = {'k': (0, 0, 0), 'r': (128, 0, 0), 'g': (0, 128, 0), 'o': (128, 128, 0), 'b': (0, 0, 128),
           'p': (128, 0, 128), 't': (0, 128, 128), 's': (192, 192, 192), 'd': (128, 128, 128), 'R': (255, 0, 0),
           'G': (0, 255, 0), 'Y': (255, 255, 0), 'B': (0, 0, 255), 'P': (255, 0, 255), 'C': (0, 255, 255),
           'w': (255, 255, 255)}
INDEX = {c: i for i, c in enumerate(COLOURS)}


class Picture:
    def __init__(self, size):
        self.size = size
        self.rows = [['.'] * size for _ in range(size)]

    def rect(self, x, y, w, h, c):
        for j in range(y, y + h):
            for i in range(x, x + w):
                self.rows[j][i] = c
        return self

    def ellipse(self, cx, cy, rx, ry, c):
        for j in range(self.size):
            for i in range(self.size):
                if ((i + .5 - cx) / rx) ** 2 + ((j + .5 - cy) / ry) ** 2 <= 1:
                    self.rows[j][i] = c
        return self

    def wedge(self, cx, cy, rx, ry, test, c):
        """Recolours the part of the ellipse where test(dx, dy) holds."""
        for j in range(self.size):
            for i in range(self.size):
                dx, dy = i + .5 - cx, j + .5 - cy
                if (dx / rx) ** 2 + (dy / ry) ** 2 <= 1 and test(dx, dy):
                    self.rows[j][i] = c
        return self

    def text(self, x, y, lines, c):
        for j, line in enumerate(lines):
            for i, mark in enumerate(line):
                if mark == '#':
                    self.rows[y + j][x + i] = c
        return self

    def image(self):
        n = self.size
        xor = and_ = b''
        for row in reversed(self.rows):
            nibbles = [INDEX.get(c, 0) for c in row]
            line = bytes(nibbles[i] << 4 | nibbles[i + 1] for i in range(0, n, 2))
            xor += line + bytes(-len(line) % 4)
            bits = int(''.join('1' if c == '.' else '0' for c in row), 2)
            line = bits.to_bytes(n // 8, 'big')
            and_ += line + bytes(-len(line) % 4)
        palette = b''.join(bytes((b, g, r, 0)) for r, g, b in COLOURS.values())
        return struct.pack('<IiiHHIIiiII', 40, n, 2 * n, 1, 4, 0, len(xor) + len(and_), 0, 0, 16, 0) + palette + xor + and_


def write(path, *pictures):
    images = [p.image() for p in pictures]
    out, at = struct.pack('<HHH', 0, 1, len(images)), 6 + 16 * len(images)
    for p, image in zip(pictures, images):
        out += struct.pack('<BBBBHHII', p.size, p.size, 16, 0, 1, 4, len(image), at)
        at += len(image)
    with open(path, 'wb') as f:
        f.write(out + b''.join(images))


FOUR_EIGHT_SIX = ['#.#.###.###', '#.#.#.#.#..', '###.###.###', '..#.#.#.#.#', '..#.###.###']


def chip16():
    p = Picture(16)
    for i in (3, 6, 9, 12):
        p.rect(0, i, 16, 1, 'd').rect(i, 0, 1, 16, 'd')
    p.rect(2, 2, 12, 12, 'k').rect(3, 3, 10, 10, 't').rect(3, 3, 10, 1, 'C').rect(3, 3, 1, 10, 'C')
    return p.text(4, 6, ['#.#.###', '#.#.#..', '###.###', '..#.#.#', '..#.###'], 'w')


def chip32():
    p = Picture(32)
    for i in range(5, 28, 3):
        p.rect(0, i, 32, 1, 'd').rect(i, 0, 1, 32, 'd').rect(0, i + 1, 32, 1, 's').rect(i + 1, 0, 1, 32, 's')
    p.rect(3, 3, 26, 26, 'k').rect(4, 4, 24, 24, 't').rect(4, 4, 24, 1, 'C').rect(4, 4, 1, 24, 'C')
    big = [''.join(c * 2 for c in line) for line in FOUR_EIGHT_SIX for _ in (0, 1)]
    p.rect(6, 6, 3, 3, 'C')
    return p.text(5, 11, big, 'w')


def box(p, x, y, w, h):
    return p.rect(x, y, w, h, 'k').rect(x + 1, y + 1, w - 2, h - 2, 's').rect(x + 1, y + 1, w - 2, 1, 'w') \
        .rect(x + 1, y + 1, 1, h - 2, 'w').rect(x + 1, y + h - 2, w - 2, 1, 'd')


def disc(p, cx, cy, rx, ry):
    p.ellipse(cx, cy, rx, ry, 'k').ellipse(cx, cy, rx - 1, ry - 1, 's')
    p.wedge(cx, cy, rx - 1, ry - 1, lambda x, y: x < 0 and y < 0 and abs(x) * ry > abs(y) * rx * .4
            and abs(x) * ry < abs(y) * rx * 2, 'Y')
    p.wedge(cx, cy, rx - 1, ry - 1, lambda x, y: x > 0 and y > 0 and x * ry > y * rx * .4 and x * ry < y * rx * 2, 'C')
    return p.ellipse(cx, cy, rx / 4 + .5, ry / 4 + .5, 'k').ellipse(cx, cy, rx / 4 - .4, ry / 4 - .4, 'w')


def folder(up=False):
    p = Picture(16).rect(1, 2, 6, 2, 'k').rect(0, 3, 15, 11, 'k').rect(2, 3, 4, 1, 'Y').rect(1, 4, 13, 9, 'Y')
    p.rect(1, 4, 13, 1, 'w').rect(1, 4, 1, 9, 'w')
    p.rect(2, 12, 12, 1, 'o').rect(13, 5, 1, 8, 'o')
    if up:
        p.text(5, 6, ['..#..', '.###.', '#####', '..#..', '..#..', '..#..'], 'k')
    return p


def sheet():
    p = Picture(16).rect(2, 0, 9, 16, 'k').rect(2, 3, 12, 13, 'k').rect(3, 1, 7, 14, 'w').rect(3, 4, 10, 11, 'w')
    p.rect(10, 1, 1, 4, 'k').rect(11, 2, 1, 1, 'k').rect(12, 3, 1, 1, 'k').rect(11, 3, 1, 1, 'w')
    for y in (6, 8, 10, 12):
        p.rect(5, y, 6, 1, 'd')
    return p


def diskette():
    p = Picture(16).rect(1, 1, 14, 14, 'k').rect(2, 2, 12, 12, 'b').rect(4, 1, 8, 5, 's').rect(9, 2, 2, 3, 'b')
    return p.rect(4, 8, 8, 6, 'w').rect(5, 10, 6, 1, 'd').rect(5, 12, 6, 1, 'd')


def notes():
    return sheet().rect(4, 5, 7, 9, 'w').text(5, 5, ['..####', '..#..#', '..#..#', '..#..#', '###.##', '###.##'], 'b')


def bars(colour):
    p = Picture(32)
    for i in range(4):
        x, h = 4 + 6 * i, 6 + 5 * i
        p.rect(x + 1, 28 - h, 4, h, 'd').rect(x, 27 - h, 4, h, colour)
    return p


out = sys.argv[1]
os.makedirs(out, exist_ok=True)
if sys.argv[2:] == ['--os2']:
    # Warp's color icon has two OS/2 1.x bitmap headers. The first
    # describes a monochrome XOR/AND pair, the second the 4-bit pixels.
    def header(offset, height, depth):
        return struct.pack('<2sIHHIIHHHH', b'CI', 26, 0, 0, offset, 12, 32, height, 1, depth)

    pixels = chip32().image()[40 + 16 * 4:]
    palette = b''.join(bytes((b, g, r)) for r, g, b in COLOURS.values())
    with open(f'{out}/fp486.ico', 'wb') as icon:
        icon.write(header(106, 64, 1) + bytes(3) + bytes([255] * 3))
        icon.write(header(362, 32, 4) + palette)
        icon.write(bytes(128) + pixels[512:] + pixels[:512])
    sys.exit()

write(f'{out}/app.ico', chip32(), chip16())
floppy = box(Picture(32), 2, 9, 28, 14).rect(6, 14, 20, 2, 'k').rect(13, 13, 6, 4, 'd').rect(6, 19, 3, 2, 'G')
write(f'{out}/fdd.ico', floppy.rect(20, 18, 6, 3, 'd').rect(20, 18, 5, 2, 'w'))
cdrom = box(Picture(32), 2, 16, 28, 11).rect(5, 20, 22, 2, 'd').rect(24, 24, 3, 1, 'k').rect(5, 24, 2, 1, 'G')
write(f'{out}/cd.ico', disc(cdrom, 16, 11, 13, 8))
hard = box(Picture(32), 2, 10, 28, 13).rect(24, 18, 3, 2, 'G')
for y in (14, 16, 18):
    hard.rect(6, y, 14, 1, 'd')
write(f'{out}/hdd.ico', hard)
module = box(Picture(32), 1, 8, 30, 16).rect(2, 9, 28, 14, 'k').rect(4, 11, 15, 6, 'g').rect(5, 12, 13, 4, 'G')
module.rect(6, 13, 7, 1, 'g').rect(5, 20, 14, 1, 'd')
for x in (21, 25):
    for y in (11, 14, 17, 20):
        module.rect(x, y, 3, 2, 's')
write(f'{out}/synth.ico', module)
write(f'{out}/wlan.ico', bars('g'))
write(f'{out}/wlanoff.ico', bars('s'))
write(f'{out}/folder.ico', folder())
write(f'{out}/up.ico', folder(True))
write(f'{out}/file.ico', sheet())
write(f'{out}/imgfdd.ico', diskette())
write(f'{out}/imgcd.ico', disc(Picture(16), 8, 8, 7.5, 7.5))
write(f'{out}/imghdd.ico', box(Picture(16), 0, 4, 16, 9).rect(11, 9, 2, 2, 'G').rect(3, 7, 6, 1, 'd').rect(3, 9, 6, 1, 'd'))
write(f'{out}/imgsynth.ico', notes())
