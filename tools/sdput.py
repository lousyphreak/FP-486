#!/usr/bin/env python3
"""Copy files between this PC and the FP-486.

  sdput.py --guest GAME.ZIP 'D:\\GAME.ZIP'     PC to a guest drive
  sdput.py --get 'D:\\SAVE.DAT' save.dat       guest drive to PC
  sdput.py --receive DIR                      accept files from FP486 SEND

  sdput.py WIN95.ISO ISO/WIN95.ISO --mount    one file, to a path on the card
  sdput.py -d IMAGES WIN95.IMG WIN98.IMG      files, into a directory on the card
  sdput.py --serve DIR                        only serve: run FP486 FETCH on the board

The board runs FP486 FETCH or SEND over the network or COM1 over USB.
Unless --serve or --receive is given, this tool types the command
on the BIOS console, so the board has to be at a DOS prompt with FP486 in
its path. The protocol is described in firmware/dos/fp486/fetch.c.
"""
import argparse
import glob
import ipaddress
import ntpath
import os
import queue
import re
import select
import socket
import struct
import sys
import termios
import tempfile
import threading
import time
import zlib

PORT = 4860
BLOCK, WINDOW = 1024, 32 * 1024
PAYLOAD_MAX = 8 + BLOCK
ZERO_MAX = 4 << 20
OPEN, READ, SUM, DONE, CREATE, WRITE = 1, 2, 3, 4, 5, 6
WRITTEN = 0x87
OPENED, DATA, SUMMED, NOTED, ZERO, UNKNOWN = 0x81, 0x82, 0x83, 0x84, 0x85, 0x86
NOTHING = bytes(WINDOW)


def frame(kind, payload):
    body = struct.pack('<BBH', kind, 0, len(payload)) + payload
    return b'F4' + body + struct.pack('<I', zlib.crc32(body))


def take_frame(data):
    """The first whole, good frame in a bytearray, removed from it: (type, payload), or None."""
    while True:
        start = data.find(b'F4')
        if start < 0:
            del data[:len(data) - 1 if data.endswith(b'F') else len(data)]
            return None
        del data[:start]
        if len(data) < 6:
            return None
        length = data[4] | data[5] << 8
        if length <= PAYLOAD_MAX:
            if len(data) < 10 + length:
                return None
            body = bytes(data[2:6 + length])
            if zlib.crc32(body) == struct.unpack_from('<I', data, 6 + length)[0]:
                del data[:10 + length]
                return body[0], body[4:]
        del data[:1]


class Served:
    def __init__(self, path):
        self.path = path
        self.file = open(path, 'rb')
        st = os.fstat(self.file.fileno())
        self.size = st.st_size
        self.handle = zlib.crc32(f'{os.path.abspath(path)}\0{st.st_size}\0{st.st_mtime_ns}'.encode()) or 1
        self.crc = None
        self.crc_started = False

    def read(self, offset, length):
        return os.pread(self.file.fileno(), length, offset)

    def zeros(self, offset):
        """How many bytes from offset on are zeros, in whole windows or to the end."""
        run = 0
        while offset + run < self.size and run < ZERO_MAX:
            data = self.read(offset + run, WINDOW)
            if not data or data != NOTHING[:len(data)]:
                break
            run += len(data)
        return run

    def start_crc(self):
        if not self.crc_started:
            self.crc_started = True
            threading.Thread(target=self._crc, daemon=True).start()

    def _crc(self):
        crc = offset = 0
        while data := self.read(offset, 1 << 20):
            crc = zlib.crc32(data, crc)
            offset += len(data)
        self.crc = crc


class Upload:
    """One guest file, published only once the last block arrives."""
    def __init__(self, path, size, force):
        self.path, self.size, self.force = path, size, force
        if not force and os.path.lexists(path):
            raise FileExistsError('file already exists on the PC')
        self.handle = int.from_bytes(os.urandom(4), 'little') or 1
        self.temp = tempfile.TemporaryDirectory(dir=os.path.dirname(os.path.abspath(path)))
        self.file = open(os.path.join(self.temp.name, 'upload'), 'wb')

    def write(self, offset, data):
        # Lost acknowledgements cause the same block to arrive again.
        if self.file.closed or offset < self.file.tell():
            return
        if offset != self.file.tell() or offset + len(data) > self.size:
            raise OSError('unexpected file offset')
        self.file.write(data)
        if self.file.tell() == self.size:
            self.file.close()
            if self.force:
                os.replace(self.file.name, self.path)
            else:
                os.link(self.file.name, self.path)

    def close(self):
        self.file.close()
        self.temp.cleanup()


class Server:
    """Answers the board's requests, whichever way they came."""

    def __init__(self, find, receive=None, force=False):
        self.receive, self.force = receive, force
        self.upload = None
        self.find = find            # a name the board asked for: a path or None
        self.handles = {}
        self.done = queue.Queue()   # (handle, status, message) as the board reports
        self.lock = threading.Lock()
        self.reported = None
        self.last = {}              # way: when a request last came
        self.sent = 0

    def answer(self, kind, payload, way):
        """The frames that answer a request."""
        with self.lock:
            self.last[way] = time.time()
            try:
                return self._answer(kind, payload)
            except (struct.error, UnicodeDecodeError):
                return []

    def _answer(self, kind, payload):
        if kind == CREATE:
            size, = struct.unpack_from('<I', payload)
            name = payload[4:].decode('latin-1')
            try:
                if not self.receive:
                    raise OSError('start sdput.py --receive DIR on the PC')
                if name in ('', '.', '..') or '/' in name or '\\' in name or '\0' in name:
                    raise OSError('expected a filename without a directory')
                if self.upload:
                    self.upload.close()
                    self.upload = None
                self.upload = Upload(self.receive(name), size, self.force)
                return [frame(OPENED, struct.pack('<BII', 0, self.upload.handle, size))]
            except OSError as e:
                return [frame(OPENED, b'\x01' + str(e).encode('ascii', 'replace')[:120])]
        if kind == OPEN:
            name = payload.decode('latin-1')
            path = self.find(name)
            if path is None:
                return [frame(OPENED, b'\x01' + b'the PC does not offer that file')]
            try:
                served = Served(path)
            except OSError as e:
                return [frame(OPENED, b'\x01' + f'the PC cannot read it ({e.strerror})'.encode('ascii', 'replace'))]
            if served.size > 0xffffffff:
                return [frame(OPENED, b'\x01' + b'the file is larger than FAT32 holds (4 GB)')]
            self.handles.setdefault(served.handle, served)
            return [frame(OPENED, struct.pack('<BII', 0, served.handle, served.size))]
        handle = struct.unpack_from('<I', payload)[0]
        if kind == WRITE:
            if not self.upload or self.upload.handle != handle:
                return [frame(WRITTEN, payload[:8] + b'unknown upload')]
            try:
                self.upload.write(struct.unpack_from('<I', payload, 4)[0], payload[8:])
                return [frame(WRITTEN, payload[:8])]
            except OSError as e:
                self.upload.close()
                self.upload = None
                return [frame(WRITTEN, payload[:8] + str(e).encode('ascii', 'replace')[:120])]
        if kind == DONE:
            if self.upload and self.upload.handle == handle:
                self.upload.close()
            report = (handle, payload[4], payload[5:].decode('latin-1'))
            if report != self.reported:     # it may come again
                self.reported = report
                self.done.put(report)
            return [frame(NOTED, payload[:4])]
        served = self.handles.get(handle)
        if served is None:
            return [frame(UNKNOWN, payload[:4])]
        if kind == SUM:
            served.start_crc()
            crc = served.crc
            return [frame(SUMMED, struct.pack('<IBI', handle, crc is None, crc or 0))]
        if kind == READ:
            offset, blocks = struct.unpack_from('<II', payload, 4)
            window = served.read(offset, WINDOW)
            if window and window == NOTHING[:len(window)]:
                return [frame(ZERO, struct.pack('<III', handle, offset, served.zeros(offset)))]
            out = []
            for i in range(32):
                data = window[i * BLOCK:(i + 1) * BLOCK]
                if blocks >> i & 1 and data:
                    out.append(frame(DATA, struct.pack('<II', handle, offset + i * BLOCK) + data))
            self.sent += sum(map(len, out))
            return out
        return []

    def serve_udp(self, port):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(('', port))

        def run():
            while True:
                data, peer = sock.recvfrom(2048)
                request = take_frame(bytearray(data))
                if request:
                    for reply in self.answer(*request, 'network'):
                        try:
                            sock.sendto(reply, peer)
                        except OSError:
                            break
        threading.Thread(target=run, daemon=True).start()

    def serve_tty(self, fd):
        def run():
            data = bytearray()
            while True:
                try:
                    got = os.read(fd, 4096)
                    data += got
                    while request := take_frame(data):
                        for reply in self.answer(*request, 'USB'):
                            view = memoryview(reply)
                            while view:
                                view = view[os.write(fd, view):]
                except OSError:
                    return      # unplugged
        threading.Thread(target=run, daemon=True).start()


def open_port(interface):
    """A serial port of the board's Pico: 1 its console, 4 COM1, 6 the BIOS console. None if there is none."""
    found = glob.glob(f'/dev/serial/by-id/usb-1209_FP-486_Pico_*-if{interface:02d}')
    if not found:
        return None
    try:
        fd = os.open(found[0], os.O_RDWR | os.O_NOCTTY)
    except OSError:
        return None
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = a[2] & ~termios.CSIZE | termios.CS8 | termios.CLOCAL | termios.CREAD
    a[6][termios.VMIN], a[6][termios.VTIME] = 1, 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    return fd


# Windows 9x's DOS writes mostly to the screen itself, past the BIOS: of its
# prompt, as of all else, only the end shows here.
PROMPT = re.compile(rb'> ?$')
ESCAPE = re.compile(rb'\x1b\[[0-9;?]*[a-zA-Z]')


class Console:
    """The BIOS console: what DOS shows, and its keyboard."""

    def __init__(self, fd):
        self.fd = fd

    def read(self, seconds):
        if select.select([self.fd], [], [], seconds)[0]:
            return os.read(self.fd, 65536)
        return b''

    def type(self, text):
        os.write(self.fd, text.encode('cp437'))

    def at_prompt(self):
        while self.read(0.1):
            pass
        self.type('\r')
        seen, end = b'', time.time() + 3
        while time.time() < end:
            seen += self.read(0.1)
            if PROMPT.search(ESCAPE.sub(b'', seen)):
                return True
        return False

    def run(self, command, server):
        """Types a command, showing its output until the prompt is back: the
        board's report (status, message), or None if it made none."""
        while not server.done.empty():
            server.done.get()
        server.reported = None
        self.type(command + '\r')
        seen, report, quiet = b'', None, time.time()
        shown = 0
        while True:
            got = self.read(0.2)
            if got:
                seen += got
                quiet = time.time()
            text = ESCAPE.sub(b'', seen)
            if len(text) > shown:
                sys.stdout.write(text[shown:].decode('cp437', 'replace').replace('\r\n', '\n'))
                sys.stdout.flush()
                shown = len(text)
            if report is None and not server.done.empty():
                report = server.done.get()
            if time.time() - quiet > 0.5 and shown > len(command) + 2 and \
                    (PROMPT.search(text) or report and time.time() - quiet > 5):
                print(flush=True)
                return report[1:] if report else None
            # A request keeps the board's silence from meaning it is lost.
            if time.time() - max([quiet, *server.last.values()]) > 60:
                print(flush=True)
                return report[1:] if report else (1, 'the board has gone quiet')


def own_address():
    """This PC's address on the network it reaches the world by."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect(('192.0.2.1', 9))
        return sock.getsockname()[0]
    except OSError:
        return None
    finally:
        sock.close()


def finder(files, directory=None):
    """Looks a name up among the files to serve, or inside a directory."""
    names = {os.path.basename(f).lower(): f for f in files}

    def find(name):
        name = name.replace('\\', '/')
        if name.lower() in names:
            return names[name.lower()]
        if directory is None:
            return None
        root = os.path.realpath(directory)
        path = root
        for part in name.split('/'):
            if part in ('', '.'):
                continue
            exact = os.path.join(path, part)
            if not os.path.exists(exact):       # DOS's names have no case
                try:
                    part = next((e for e in os.listdir(path) if e.lower() == part.lower()), part)
                except OSError:
                    return None
            path = os.path.join(path, part)
        path = os.path.realpath(path)
        return path if path.startswith(root + os.sep) and os.path.isfile(path) else None
    return find


def quoted(text):
    if '"' in text or any(not ' ' <= c <= '~' for c in text):
        raise SystemExit(f'sdput: {text!r}: plain ASCII names only')
    return f'"{text}"' if ' ' in text else text


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('files', nargs='*', metavar='FILE', help='source file and optional destination')
    parser.add_argument('-d', '--dir', metavar='DIR', help='put every FILE into this card or guest directory')
    parser.add_argument('-f', '--force', action='store_true', help='replace the destination file')
    parser.add_argument('-m', '--mount', action='store_true',
                        help='mount the last file and save that in FP486.CFG (a hard disk: at the next boot)')
    parser.add_argument('-v', '--verify', action='store_true', help='read back from the card or guest and compare')
    way = parser.add_mutually_exclusive_group()
    way.add_argument('--net', action='store_true', help='over the network only')
    way.add_argument('--usb', action='store_true', help='over USB only')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--guest', action='store_true', help='write directly to a guest path instead of the card')
    mode.add_argument('--get', action='store_true', help='copy a guest file to this PC, optionally naming the destination')
    mode.add_argument('--receive', metavar='DIR', help='accept files from FP486 SEND in DIR until Ctrl-C')
    mode.add_argument('--serve', metavar='DIR', help='serve the files in DIR until Ctrl-C, for FP486 FETCH typed on the board')
    parser.add_argument('--address', help="this PC's address, if the board should use another than the default route's")
    args = parser.parse_args()

    if args.mount and (args.guest or args.get):
        parser.error('--mount needs an SD card destination')
    if args.get:
        if len(args.files) not in (1, 2) or args.dir is not None or args.verify:
            parser.error('--get takes GUEST_FILE [PC_FILE]')
        guest = args.files[0]
        leaf = ntpath.basename(guest)
        local = args.files[1] if len(args.files) == 2 else leaf
        if os.path.isdir(local):
            local = os.path.join(local, leaf)
        jobs = [(local, guest)]
        server = Server(finder([]), lambda name: local, args.force)
    elif args.receive:
        if args.files or not os.path.isdir(args.receive):
            parser.error('--receive needs an existing directory and no files')
        server = Server(finder([]), lambda name: os.path.join(args.receive, name))
    elif args.serve:
        if args.files:
            parser.error('--serve takes no files')
        jobs = []
        server = Server(finder([], args.serve))
    else:
        if not args.files:
            parser.error('no file')
        if args.dir is not None:
            base = args.dir.rstrip('/\\')
            jobs = [(f, f'{base}/{os.path.basename(f)}' if base else os.path.basename(f)) for f in args.files]
        elif len(args.files) > 2:
            parser.error('several files need -d DIR')
        else:
            local = args.files[0]
            jobs = [(local, args.files[1] if len(args.files) == 2 else os.path.basename(local))]
            if jobs[0][1].endswith(('/', '\\')):
                jobs = [(local, jobs[0][1] + os.path.basename(local))]
        for local, _ in jobs:
            if not os.path.isfile(local):
                parser.error(f'{local}: no such file')
        if len({os.path.basename(f).lower() for f, _ in jobs}) < len(jobs):
            parser.error('two files have the same name')
        server = Server(finder([f for f, _ in jobs]))

    if not args.usb:
        try:
            server.serve_udp(PORT)
        except OSError as e:
            sys.exit(f'sdput: UDP port {PORT}: {e.strerror} (is another sdput.py running?)')
    if not args.net:
        com1 = open_port(4)
        if com1 is None:
            if args.usb:
                sys.exit('sdput: no board on USB')
            print('sdput: no board on USB: the network only', file=sys.stderr)
        else:
            server.serve_tty(com1)

    if args.serve or args.receive:
        if args.receive:
            print(f'Receiving into {args.receive}. On the board: FP486 SEND path')
        else:
            print(f'Serving {args.serve}. On the board: FP486 FETCH name [path] [/G]')
        try:
            while True:
                handle, status, message = server.done.get()
                file = server.upload if args.receive else server.handles.get(handle)
                name = file.path if file else 'a file'
                print(f'{name}: {message or "done"}')
        except KeyboardInterrupt:
            return 0

    manual = '--receive DIR and FP486 SEND' if args.get else '--serve DIR and FP486 FETCH'
    fd = open_port(6)
    if fd is None:
        sys.exit(f"sdput: the board's BIOS console is not on USB. Use {manual} instead.")
    console = Console(fd)
    if not console.at_prompt():
        sys.exit(f'sdput: no DOS prompt on the BIOS console. Use {manual} instead.')
    address = None if args.usb else args.address or own_address()
    for i, (local, card) in enumerate(jobs):
        if args.get:
            command = f'FP486 SEND {quoted(card)}'
        else:
            if args.guest:
                card = card.replace('/', '\\')
            command = f'FP486 FETCH {quoted(os.path.basename(local))} {quoted(card)}'
            command += ' /G' * args.guest
            command += ' /Y' * args.force + ' /V' * args.verify + ' /M' * (args.mount and i == len(jobs) - 1)
        command += ' /NET' if args.net else ' /USB' if args.usb else ''
        command += f' /S:{ipaddress.ip_address(address)}' if address else ''
        if len(command) > 120:
            sys.exit(f'sdput: the command is too long for DOS: {command}')
        try:
            report = console.run(command, server)
        except KeyboardInterrupt:
            console.type('\x1b')        # FETCH stops and removes the part it has
            print('\nsdput: stopped', file=sys.stderr)
            time.sleep(2)
            return 130
        if report is None or report[0]:
            print(f'sdput: {local}: {report[1] if report and report[1] else "not copied: see the board's screen"}',
                  file=sys.stderr)
            return 1
        if args.get:
            print(f'sdput: {card} copied to {local}')
        else:
            where = 'in the guest' if args.guest else 'on the card'
            print(f'sdput: {local}: {where} as {card}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
