#!/usr/bin/env python3
"""Where the G3D core (and the Voodoo that draws with it) spends its time.

  tools/g3dstat.py              the next 2 seconds
  tools/g3dstat.py -s 10        the next 10 seconds
  tools/g3dstat.py -w           again and again until Ctrl-C
  tools/g3dstat.py --raw        only the counts

Reads the core's counters over JTAG, through the Pico, while the board runs
whatever it runs. rtl/video/g3d/g3d_pkg.sv has the same list of counters.
"""
import argparse
import ctypes
import re
import sys
import time

LINKS = ['commands', 'vertex threads', 'triangles', 'setup', 'raster', 'tiles', 'depth out', 'colour slot', 'blending']
UNITS = ['command reader', 'vertex fetch', 'vertex engine', 'clipper', 'setup', 'rasterizer', 'depth', 'colour, blending', 'interpolation',
         'texture unit 0', 'texture unit 1', 'combiners', 'memory port', 'any of them']
NAMES = [f'{link} {what}' for link in LINKS for what in ('done', 'waits')] + [f'{unit} busy' for unit in UNITS] + [
    'vertices', 'tiles kept',
    'depth lookups', 'depth misses', 'texture 0 lookups', 'texture 1 lookups', 'texture 0 misses', 'texture 1 misses', 'colour lookups', 'colour misses',
    'tested 1', 'tested 2', 'tested 4', 'passed 1', 'passed 2', 'passed 4', 'drawn 1', 'drawn 2', 'drawn 4',
    'texture room waits', 'texel waits', 'combine waits', 'clearing', 'flushing',
    'read stream', 'read texture 0', 'read texture 1', 'read depth', 'read colour', 'write depth', 'write colour', 'write clear', 'write full', 'memory waits',
    'clocks', 'cpu device', 'cpu ram read', 'cpu ram write',
    'native writes', 'native write waits', 'native reading',
    'host writes', 'host write waits', 'host reading', 'host reads', 'host frame reads',
    'port lines', 'port waits', 'port virge', 'port core reads', 'port core writes', 'port uploads', 'port cpu reads', 'uploads', 'uploads full',
    'v working', 'v triangles', 'v fills', 'v swaps', 'v pixels', 'v texels', 'v registers', 'v queued', 'v core full', 'v stuck',
    'v settings', 'v emit', 'v tables', 'v pixel', 'v fences', 'v swap', 'v reads', 'v all done', 'v core idle', 'v spills', 'v retraces', 'v swap waits']


class Jtag:
    """The FPGA's USER3 register through the Pico's DirtyJTAG interface."""

    def __init__(self):
        self.usb = ctypes.CDLL('libusb-1.0.so.0')
        self.usb.libusb_open_device_with_vid_pid.restype = ctypes.c_void_p
        self.usb.libusb_open_device_with_vid_pid.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_uint16]
        self.usb.libusb_claim_interface.argtypes = [ctypes.c_void_p, ctypes.c_int]
        self.usb.libusb_bulk_transfer.argtypes = [ctypes.c_void_p, ctypes.c_ubyte, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.c_uint]
        self.usb.libusb_init(None)
        self.device = self.usb.libusb_open_device_with_vid_pid(None, 0x1209, 0xc0ca)
        if not self.device or self.usb.libusb_claim_interface(self.device, 0):
            sys.exit('g3dstat: the Pico with DirtyJTAG is not there, or in use')
        self.packet = b''
        while self.receive(20):
            pass
        self.add(bytes([2, 4000 >> 8, 4000 & 255]))         # kHz
        self.clock(1, 0, 6)
        self.clock(0, 0, 1)
        self.instruction(0x22)                              # USER3

    def receive(self, timeout=2000):
        data, got = ctypes.create_string_buffer(64), ctypes.c_int()
        self.usb.libusb_bulk_transfer(self.device, 0x82, data, 64, ctypes.byref(got), timeout)
        return data.raw[:got.value]

    def flush(self):
        packet, got = self.packet + b'\0', ctypes.c_int()
        if self.usb.libusb_bulk_transfer(self.device, 1, packet, len(packet), ctypes.byref(got), 2000) or got.value != len(packet):
            sys.exit('g3dstat: the Pico does not answer')
        self.packet = b''

    def add(self, command):
        if len(self.packet) + len(command) > 62:
            self.flush()
        self.packet += command

    def clock(self, tms, tdi, count):
        self.add(bytes([6, tms << 4 | tdi << 2, count]))

    def instruction(self, value):
        self.clock(1, 0, 2)
        self.clock(0, 0, 2)
        for bit in range(6):
            self.clock(int(bit == 5), value >> bit & 1, 1)
        self.clock(1, 0, 1)
        self.clock(0, 0, 1)

    def register(self, value):
        """Shifts 64 bits in and returns the 64 that come out."""
        self.clock(1, 0, 1)
        self.clock(0, 0, 2)
        self.flush()
        bits = [value >> i & 1 for i in range(64)]
        data = bytearray(8)
        for i in range(56):
            data[i // 8] |= bits[i] << 7 - i % 8
        self.packet = bytes([3, 56]) + bytes(data[:7])
        self.flush()
        reply = self.receive()
        out = sum((reply[i // 8] >> 7 - i % 8 & 1) << i for i in range(56))
        for i in range(56, 64):                             # the last one leaves the state
            self.add(bytes([0x86, int(i == 63) << 4 | bits[i] << 2, 1]))
        self.flush()
        reply = b''
        while len(reply) < 8:
            reply += self.receive()
        out |= sum(int(reply[i] != 0) << 56 + i for i in range(8))
        self.clock(1, 0, 1)
        self.clock(0, 0, 1)
        self.flush()
        return out

    def snapshot(self):
        self.register(0x80)
        values = []
        for i in range(len(NAMES)):
            word = self.register(i + 1)
            if word >> 56 != 0xc3 or word >> 48 & 0x7f != i:
                sys.exit('g3dstat: no counters there: is it a bitstream with VOODOO=1 or G3D=1?')
            values.append(word & (1 << 48) - 1)
        return values


def report(count, width=30):
    clocks = max(count['clocks'], 1)
    seconds = clocks / 100e6

    def share(name):
        return f'{100 * count[name] / clocks:5.1f} %'

    def bar(name):
        return '#' * round(width * count[name] / clocks)

    def rate(value, unit='/s'):
        value /= seconds
        for factor, letter in ((1e9, 'G'), (1e6, 'M'), (1e3, 'k')):
            if value >= factor:
                return f'{value / factor:7.2f} {letter}{unit}'
        return f'{value:7.1f}  {unit}'

    def pixels(name):
        return count[name + ' 1'] + 2 * count[name + ' 2'] + 4 * count[name + ' 4']

    def cache(lookups, misses):
        return f'{100 - 100 * count[misses] / count[lookups]:5.1f} % hits of {rate(count[lookups])}' if count[lookups] else '    -'

    out = [f'{seconds:.3f} s']
    frames = count['v swaps']
    if count['v working']:
        out += ['', 'Voodoo',
                f'  frames          {rate(frames)}   ({rate(count["v retraces"])} retraces)']
        if frames:
            out += [f'  in a frame       {count["v triangles"] / frames:.0f} triangles, {count["v registers"] / frames:.0f} registers, '
                    f'{4 * count["v texels"] / frames / 1024:.1f} KiB of texels, {count["v pixels"] / frames:.0f} pixel writes, '
                    f'{count["host frame reads"] / frames:.0f} pixel reads']
        out += [f'  nothing to do   {share("v all done")}   the 486 is slower than the card',
                f'  swap waits      {share("v swap waits")}   for the retrace',
                f'  queue holds     {share("v queued")}   writes that wait; {rate(16 * count["v spills"], "B/s")} through DDR3',
                f'  translator only {share("v core idle")}   the core waits for it']
        out += ['  the translator:']
        for name, what in (('v settings', 'settings'), ('v emit', 'triangles'), ('v tables', 'palettes, fog'), ('v pixel', 'pixels of the 486'), ('v fences', 'waits for the core'),
                           ('v swap', 'waits at a swap'), ('v reads', 'reads'), ('v stuck', 'waits for uploads'), ('v core full', '(core takes no more)')):
            out.append(f'    {what:22} {share(name)} {bar(name)}')
    out += ['', '486',
            f'  bus to devices  {share("cpu device")}   RAM reads {share("cpu ram read")}, writes {share("cpu ram write")}, the rest is in its cache',
            f'  Voodoo writes   {rate(count["host writes"])}   waiting {share("host write waits")}',
            f'  Voodoo reads    {rate(count["host reads"])}   waiting {share("host reading")}',
            f'  native writes   {rate(count["native writes"])}   waiting {share("native write waits")}, reads {share("native reading")}']
    out += ['', 'Throughput',
            f'  vertices        {rate(count["vertices"])}',
            f'  triangles       {rate(count["triangles done"])}   to the rasterizer {rate(count["raster done"])}',
            f'  tiles           {rate(count["tiles done"])}   {count["tiles kept"] / max(count["tiles done"], 1):.0%} get past Hi-Z',
            f'  pixels          {rate(pixels("tested"))} tested, {rate(pixels("passed"))} passed, {rate(pixels("drawn"))} drawn',
            f'  pixels a quad    {pixels("drawn") / max(count["blending done"], 1):.2f} of 4',
            f'  bilinear texels {rate(4 * count["texture 0 lookups"])} unit 0, {rate(4 * count["texture 1 lookups"])} unit 1']
    out += ['', 'Caches',
            f'  texture 0       {cache("texture 0 lookups", "texture 0 misses")}   (quads)',
            f'  texture 1       {cache("texture 1 lookups", "texture 1 misses")}',
            f'  depth           {cache("depth lookups", "depth misses")}   (tiles)',
            f'  colour          {cache("colour lookups", "colour misses")}   (quads)']
    out += ['', 'Units busy']
    out += [f'  {unit:18} {share(unit + " busy")} {bar(unit + " busy")}' for unit in UNITS]
    out += [f'  clearing {share("clearing")}, flushing {share("flushing")}']
    out += ['', 'Work that waits for the unit behind it']
    for name, what in ((LINKS[0], 'commands'), (LINKS[1], 'vertices for the vertex engine'), (LINKS[2], 'triangles for the clipper'), (LINKS[3], 'triangles for the setup'),
                       (LINKS[4], 'triangles for the rasterizer'), (LINKS[5], 'tiles for the depth test'), (LINKS[6], 'quads for the colour cache'),
                       (LINKS[7], 'quads for interpolation'), (LINKS[8], 'quads for blending')):
        out.append(f'  {what:30} {share(name + " waits")} {bar(name + " waits")}')
    for name, what in (('texture room waits', 'quads for a texture unit'), ('texel waits', 'quads for their texels'), ('combine waits', 'quads for the combiners')):
        out.append(f'  {what:30} {share(name)} {bar(name)}')
    line = 16
    out += ['', 'DDR3 port of the graphics',
            f'  {rate(line * count["port lines"], "B/s")}, lines wait {share("port waits")}, the core\'s {share("memory waits")}']
    for name, what in (('port virge', 'ViRGE'), ('read stream', 'commands, vertices'), ('read texture 0', 'texture 0'), ('read texture 1', 'texture 1'), ('read depth', 'depth, read'),
                       ('write depth', 'depth, written'), ('read colour', 'colour, read'), ('write colour', 'colour, written'), ('write clear', 'clears'),
                       ('port uploads', 'texels, uploads, queue'), ('port cpu reads', 'reads of the 486, queue')):
        out.append(f'    {what:24} {rate(line * count[name], "B/s")}')
    writes = count['port core writes']
    if writes:
        out.append(f'  {count["write full"] / writes:.0%} of the core\'s written lines are full')
    if count['uploads']:
        out.append(f'  {count["uploads full"] / count["uploads"]:.0%} of the uploaded lines are full')
    return '\n'.join(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('-s', '--seconds', type=float, default=2)
    parser.add_argument('-w', '--watch', action='store_true', help='until Ctrl-C')
    parser.add_argument('--raw', action='store_true', help='only the counts')
    parser.add_argument('--counts', metavar='FILE', help='from "counter N VALUE" lines instead, as the simulation prints them')
    options = parser.parse_args()
    if options.counts:
        with open(options.counts) as file:
            values = dict(re.findall(r'counter (\d+) (\d+)', file.read()))
        count = {name: int(values.get(str(i), 0)) for i, name in enumerate(NAMES)}
        print(report(count))
        return
    jtag = Jtag()
    before = jtag.snapshot()
    try:
        while True:
            time.sleep(options.seconds)
            after = jtag.snapshot()
            count = {name: (b - a) % (1 << 48) for name, a, b in zip(NAMES, before, after)}
            before = after
            if options.watch:
                print('\x1b[H\x1b[2J', end='')
            print('\n'.join(f'{name:28} {value}' for name, value in count.items()) if options.raw else report(count), flush=True)
            if not options.watch:
                break
    except KeyboardInterrupt:
        pass


if __name__ == '__main__':
    main()
