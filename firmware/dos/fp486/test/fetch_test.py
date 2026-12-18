#!/usr/bin/env python3
"""FP486 FETCH on Linux against tools/sdput.py's server: run by run.sh, which
makes the card and joins the modelled WLAN. COM1 is a pseudo terminal and the
network a socket, behind which a small DHCP server and the PC stand."""
import os
import pty
import random
import socket
import struct
import subprocess
import sys
import threading
import time
import tty

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, '../../../../tools'))
sys.dont_write_bytecode = True
import sdput

work = os.path.abspath(sys.argv[1])
card = os.environ['FP486_CARD']
random.seed(486)
BOARD, PC, NOBODY = bytes([10, 0, 0, 77]), bytes([10, 0, 0, 2]), bytes(4)
PC_MAC, EVERYONE = b'\x02PC486', b'\xff' * 6
fails = 0


def sum16(data):
    total = sum(struct.unpack(f'>{len(data) // 2}H', data))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return total


class Net:
    """The wire: answers ARP and DHCP, and hands FETCH's datagrams to the server."""

    def __init__(self, server):
        self.server = server
        self.loss = 0.0
        self.alive_bytes = None     # the PC's network dies after these
        self.dhcp = True
        self.path = os.path.join(work, 'net.sock')
        if os.path.exists(self.path):
            os.unlink(self.path)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.listener.bind(self.path)
        self.listener.listen(1)
        self.log = set()
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            wire, _ = self.listener.accept()
            threading.Thread(target=self.run, args=(wire,), daemon=True).start()

    def udp(self, wire, mac, src, dst, sport, dport, data):
        head = struct.pack('>BBHHHBBH4s4s', 0x45, 0, 28 + len(data), 1, 0, 64, 17, 0, src, dst)
        head = head[:10] + struct.pack('>H', 0xffff - sum16(head)) + head[12:]
        wire.send(mac + PC_MAC + b'\x08\x00' + head + struct.pack('>HHHH', sport, dport, 8 + len(data), 0) + data)

    def run(self, wire):
        try:
            # Inject unrelated traffic once FETCH owns the card. Sending it
            # on accept can advance the previous driver's ring before takeover.
            frame = wire.recv(2048)
            wire.send(EVERYONE + PC_MAC + b'\x86\xdd' + bytes(60))
            while frame:
                self.take(wire, frame)
                frame = wire.recv(2048)
        except OSError:
            pass

    def take(self, wire, frame):
        kind, body = frame[12:14], frame[14:]
        mac = frame[6:12]
        if kind == b'\x08\x06':
            if body[6:8] == b'\0\1' and body[24:28] == PC:
                self.log.add('arp')
                wire.send(mac + PC_MAC + kind + body[:6] + b'\0\2' + PC_MAC + PC + body[8:18] + bytes(18))
            return
        assert kind == b'\x08\x00' and body[0] == 0x45 and sum16(body[:20]) == 0xffff, frame.hex()
        length, = struct.unpack_from('>H', body, 2)
        sport, dport, ulen, _ = struct.unpack_from('>HHHH', body, 20)
        assert ulen == length - 20 and len(body) >= length
        data = body[28:length]
        if dport == 67:
            if self.dhcp:
                self.offer(wire, mac, data)
            return
        assert dport == sdput.PORT and body[12:16] == BOARD, frame.hex()
        self.log.add('broadcast' if frame[:6] == EVERYONE else 'unicast')
        # The PC looks the board up, as it would.
        wire.send(mac + PC_MAC + b'\x08\x06' + b'\0\1\x08\0\6\4\0\1' + PC_MAC + PC + bytes(6) + BOARD + bytes(18))
        if self.alive_bytes is not None and self.alive_bytes <= 0:
            return
        request = sdput.take_frame(bytearray(data))
        assert request, data.hex()
        for reply in self.server.answer(*request, 'network'):
            if self.alive_bytes is not None:
                self.alive_bytes -= len(reply)
            if random.random() >= self.loss:
                self.udp(wire, mac, PC, BOARD, dport, sport, reply)

    def offer(self, wire, mac, data):
        assert data[0] == 1 and data[28:34] == mac
        options, at = {}, 240
        while data[at] != 255:
            options[data[at]] = data[at + 2:at + 2 + data[at + 1]]
            at += 2 + data[at + 1]
        answer = {b'\1': 2, b'\3': 5}[options[53]]
        if answer == 5:
            assert options[50] == BOARD and options[54] == PC
        reply = (b'\2\1\6\0' + data[4:8] + bytes(8) + BOARD + bytes(8) + mac + bytes(202) + b'\x63\x82\x53\x63' +
                 bytes([0, 53, 1, answer, 1, 4, 255, 255, 255, 0, 3, 4]) + PC + b'\x36\4' + PC + b'\xff')
        self.udp(wire, EVERYONE, PC, b'\xff' * 4, 67, 68, reply)


class Usb:
    """COM1's other end, which can mangle bytes."""

    def __init__(self, server):
        self.server = server
        self.alive = True
        self.noise = 0.0
        self.master, slave = pty.openpty()
        tty.setraw(slave)
        self.path = os.ttyname(slave)
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        data = bytearray()
        while True:
            data += os.read(self.master, 4096)
            while request := sdput.take_frame(data):
                if not self.alive:
                    continue
                for reply in self.server.answer(*request, 'USB'):
                    if random.random() < self.noise:
                        reply = bytearray(reply)
                        at = random.randrange(len(reply))
                        if random.random() < 0.5:
                            reply[at] ^= 0x41
                        else:
                            del reply[at:]
                    os.write(self.master, reply)


def check(ok, what):
    global fails
    if not ok:
        print(f'FAIL: {what}')
        fails += 1


def fetch(*args, good=True, show=None, timeout=120, **env):
    """Runs FP486 FETCH: its output."""
    started = time.time()
    e = dict(os.environ, FP486_COM1=usb.path, FP486_NET=net.path, FP486_NIC_OWNED='1')
    r = subprocess.run([f'{work}/fp486', 'FETCH', *args], env=e, capture_output=True, text=True, timeout=timeout)
    lines = [l.split('\r')[-1].rstrip() for l in (r.stdout + r.stderr).split('\n')]
    print(f'$ FP486 FETCH {" ".join(args)}  ({time.time() - started:.1f} s)')
    for l in lines:
        if l:
            print('    ' + l)
    check((r.returncode == 0) == good, f'exit status {r.returncode}')
    check('host:' not in r.stdout + r.stderr, 'the model complains')
    if show:
        check(show in r.stdout, f'output lacks {show!r}')
    return r.stdout


def on_card(path):
    r = subprocess.run(['mcopy', '-n', '-o', '-i', card, '::' + path, f'{work}/back'], capture_output=True)
    return open(f'{work}/back', 'rb').read() if r.returncode == 0 else None


def same(local, path):
    check(on_card(path) == open(f'{work}/pc/{local}', 'rb').read(), f'{path} differs')


def make(name, data):
    with open(f'{work}/pc/{name}', 'wb') as f:
        f.write(data)


os.makedirs(f'{work}/pc', exist_ok=True)
make('PLAIN.BIN', random.randbytes(300_777))
make('EXACT.BIN', random.randbytes(64 * 1024))
make('Sparse disk.img', random.randbytes(5000) + bytes(9 << 20) + random.randbytes(40000) + bytes(12345))
make('FLOPPY.IMG', bytes(1474560))
make('DISC.ISO', random.randbytes(2048 * 300))
make('EMPTY.BIN', b'')
server = sdput.Server(sdput.finder([], f'{work}/pc'))
net, usb = Net(server), Usb(server)

# Each way alone; the broadcast finds the PC, /S goes by ARP.
fetch('PLAIN.BIN', 'PLAIN.BIN', '/USB', '/V', show='copied and verified')
same('PLAIN.BIN', 'PLAIN.BIN')
check(not net.log, 'the network was used')
fetch('EXACT.BIN', 'DEEP/ER/EXACT.BIN', '/NET', '/V', show='copied and verified')
same('EXACT.BIN', 'DEEP/ER/EXACT.BIN')
check(net.log == {'broadcast', 'unicast'}, f'the PC was found by {net.log}')
net.log.clear()
fetch('PLAIN.BIN', 'DEEP', '/NET', '/S:10.0.0.2', show='Over the network')
same('PLAIN.BIN', 'DEEP/PLAIN.BIN')
check(net.log == {'arp', 'unicast'}, f'the PC was found by {net.log}')
report = server.done.get(timeout=1)
while not server.done.empty():
    report = server.done.get()
check(report[1:] == (0, ''), f'reported {report}')
# Long zero runs, a long name.
fetch('Sparse disk.img', 'DEEP/Sparse disk.img', '/V', show='copied and verified')
same('Sparse disk.img', 'DEEP/Sparse disk.img')
# A bad network, a bad cable.
net.loss = 0.05
fetch('PLAIN.BIN', 'LOSS.BIN', '/NET', '/V')
same('PLAIN.BIN', 'LOSS.BIN')
net.loss = 0
usb.noise = 0.03
fetch('PLAIN.BIN', 'NOISE.BIN', '/USB', '/V')
same('PLAIN.BIN', 'NOISE.BIN')
usb.noise = 0
# The network dies on the way: USB goes on from there; or it was never there.
net.alive_bytes = 100_000
text = fetch('PLAIN.BIN', 'SWITCH.BIN', '/V', show='Over USB')
check('Over the network' in text, 'did not start on the network')
same('PLAIN.BIN', 'SWITCH.BIN')
fetch('EXACT.BIN', 'NONET.BIN', show='no PC running sdput.py answers')
same('EXACT.BIN', 'NONET.BIN')
net.dhcp = False
fetch('EXACT.BIN', 'NODHCP.BIN', show='no address from DHCP')
same('EXACT.BIN', 'NODHCP.BIN')
net.dhcp, net.alive_bytes = True, None
# What it refuses, leaving what is there.
fetch('EXACT.BIN', 'PLAIN.BIN', good=False, show='on the card already')
same('PLAIN.BIN', 'PLAIN.BIN')
fetch('EXACT.BIN', 'PLAIN.BIN', '/Y')
same('EXACT.BIN', 'PLAIN.BIN')
fetch('NONE.BIN', good=False, show='does not offer')
fetch('../card.img', good=False, show='does not offer')
fetch('EMPTY.BIN', good=False, show='is empty')
fetch('EXACT.BIN', 'DEEP', '/S:10.0.0', good=False)
# The PC goes away: no half file stays.
usb.alive = False
threading.Timer(0.5, lambda: setattr(usb, 'alive', True)).start()
fetch('PLAIN.BIN', 'LATE.BIN', '/USB')       # it was only late
timer = threading.Thread(target=lambda: (time.sleep(0.3), setattr(usb, 'alive', False)), daemon=True)
make('BIG.BIN', random.randbytes(48 << 20))
timer.start()
fetch('BIG.BIN', 'BIG2.BIN', '/USB', good=False, show='lost the PC')
usb.alive = True
check(on_card('BIG2.BIN') is None and on_card('FETCH.$$$') is None, 'a half file stayed')
# Mounting, and a mounted image as the target.
fetch('FLOPPY.IMG', 'DEEP/FLOPPY.IMG', '/M', show='Drive A: DEEP/FLOPPY.IMG')
fetch('FLOPPY.IMG', 'DEEP/FLOPPY.IMG', '/Y', good=False, show='eject it first')
fetch('DISC.ISO', 'DEEP/', '/M', show='CD-ROM: DEEP/DISC.ISO')
config = on_card('FP486.CFG').decode()
check('FDD=DEEP/FLOPPY.IMG' in config and 'CD=DEEP/DISC.ISO' in config and 'WLAN_SSID=Home' in config, 'FP486.CFG')
fetch('PLAIN.BIN', 'PLAIN2.BIN', '/M', good=False, show='not an image')

# sdput.py's own reading of frames.
data = bytearray(b'noiseF' + sdput.frame(1, b'abc')[:-1] + b'F4' + sdput.frame(2, b'F4F4') + b'F')
check(sdput.take_frame(data) == (2, b'F4F4') and data == b'F', 'take_frame')

print('FETCH test passed' if not fails else f'{fails} FETCH check(s) failed')
sys.exit(fails != 0)
