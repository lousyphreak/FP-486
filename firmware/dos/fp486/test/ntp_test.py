#!/usr/bin/env python3
"""FP486 TIME on Linux against a modelled network: run by run.sh after the
WLAN is joined. Behind the socket stand a DHCP server, a router, a DNS
server and time servers. The time servers serve a fixed moment that runs
on with the host's clock; the RTC model logs what FP486 writes and when."""
import calendar
import os
import socket
import struct
import subprocess
import sys
import threading
import time

work = os.path.abspath(sys.argv[1])
card = os.environ['FP486_CARD']
BOARD, ROUTER, DNS = bytes([10, 0, 0, 77]), bytes([10, 0, 0, 1]), bytes([10, 0, 0, 53])
SILENT, GOOD, LIAR = bytes([192, 0, 2, 10]), bytes([192, 0, 2, 20]), bytes([192, 0, 2, 30])
ROUTER_MAC, DNS_MAC, EVERYONE = b'\x02ROUTE', b'\x02DNSSV', b'\xff' * 6
NTP_TO_UNIX = 2208988800
# 2026-07-15 10:20:30.250 UTC, a summer day.
BASE = 1784110830.25
fails = 0


def sum16(data):
    total = sum(struct.unpack(f'>{len(data) // 2}H', data))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return total


class Net:
    def __init__(self):
        self.started = time.time()
        self.dns_option = True
        self.records = {}
        self.queries = []
        self.path = os.path.join(work, 'ntp.sock')
        if os.path.exists(self.path):
            os.unlink(self.path)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.listener.bind(self.path)
        self.listener.listen(1)
        threading.Thread(target=self.accept, daemon=True).start()

    def now(self):
        return BASE + time.time() - self.started

    def accept(self):
        while True:
            wire, _ = self.listener.accept()
            threading.Thread(target=self.run, args=(wire,), daemon=True).start()

    def udp(self, wire, to_mac, from_mac, src, dst, sport, dport, data):
        head = struct.pack('>BBHHHBBH4s4s', 0x45, 0, 28 + len(data), 1, 0, 64, 17, 0, src, dst)
        head = head[:10] + struct.pack('>H', 0xffff - sum16(head)) + head[12:]
        wire.send(to_mac + from_mac + b'\x08\x00' + head + struct.pack('>HHHH', sport, dport, 8 + len(data), 0) + data)

    def run(self, wire):
        try:
            frame = wire.recv(2048)
            while frame:
                self.take(wire, frame)
                frame = wire.recv(2048)
        except OSError:
            pass

    def take(self, wire, frame):
        kind, body, mac = frame[12:14], frame[14:], frame[6:12]
        if kind == b'\x08\x06':
            # The router and the name server are on the board's subnet.
            target = body[24:28]
            owner = {ROUTER: ROUTER_MAC, DNS: DNS_MAC}.get(target)
            if body[6:8] == b'\0\1' and owner:
                wire.send(mac + owner + kind + body[:6] + b'\0\2' + owner + target + body[8:18] + bytes(18))
            return
        assert kind == b'\x08\x00' and body[0] == 0x45 and sum16(body[:20]) == 0xffff, frame.hex()
        length, = struct.unpack_from('>H', body, 2)
        sport, dport, _, _ = struct.unpack_from('>HHHH', body, 20)
        data, dst = body[28:length], body[16:20]
        if dport == 67:
            self.offer(wire, mac, data)
        elif dport == 53:
            assert frame[:6] == (DNS_MAC if self.dns_option else ROUTER_MAC), frame.hex()
            assert dst == (DNS if self.dns_option else ROUTER)
            self.dns(wire, mac, dst, sport, data)
        elif dport == 123:
            # Time servers are off the subnet: through the router.
            assert frame[:6] == ROUTER_MAC, frame.hex()
            self.ntp(wire, mac, dst, sport, data)

    def offer(self, wire, mac, data):
        options, at = {}, 240
        while data[at] != 255:
            options[data[at]] = data[at + 2:at + 2 + data[at + 1]]
            at += 2 + data[at + 1]
        assert 6 in options[55], options[55]
        answer = {b'\1': 2, b'\3': 5}[options[53]]
        extra = bytes([6, 8]) + DNS + bytes([10, 0, 0, 54]) if self.dns_option else b''
        reply = (b'\2\1\6\0' + data[4:8] + bytes(8) + BOARD + bytes(8) + mac + bytes(202) + b'\x63\x82\x53\x63' +
                 bytes([53, 1, answer, 1, 4, 255, 255, 255, 0, 3, 4]) + ROUTER + b'\x36\4' + ROUTER + extra + b'\xff')
        self.udp(wire, EVERYONE, ROUTER_MAC, ROUTER, b'\xff' * 4, 67, 68, reply)

    def dns(self, wire, mac, server, port, query):
        at, labels = 12, []
        while query[at]:
            labels.append(query[at + 1:at + 1 + query[at]].decode())
            at += 1 + query[at]
        name = '.'.join(labels)
        self.queries.append(name)
        question = query[12:at + 5]
        ips = self.records.get(name)
        answers = b''
        if ips:
            # A CNAME first, as pools give, then the addresses.
            answers += b'\xc0\x0c' + struct.pack('>HHIH', 5, 1, 60, 7) + b'\x03pool\xc0\x0c'
            for ip in ips:
                answers += b'\xc0\x0c' + struct.pack('>HHIH', 1, 1, 60, 4) + ip
        rcode = 0 if ips is not None else 3
        head = query[:2] + bytes([0x81, 0x80 | rcode]) + struct.pack('>HHHH', 1, len(ips or []) + (1 if ips else 0), 0, 0)
        self.udp(wire, mac, DNS_MAC if self.dns_option else ROUTER_MAC, server, BOARD, 53, port, head + question + answers)

    def ntp(self, wire, mac, server, port, request):
        assert len(request) == 48 and request[0] & 7 == 3, request.hex()
        if server == SILENT:
            return
        now = self.now()
        seconds = int(now) + NTP_TO_UNIX
        fraction = int((now % 1) * 2**32)
        stamp = struct.pack('>II', seconds, fraction)
        first = 0x24 if server == GOOD else 0xe4   # the liar is not synchronized
        reply = bytes([first, 2, 6, 0xec]) + bytes(12) + stamp + request[40:48] + stamp + stamp
        self.udp(wire, mac, ROUTER_MAC, server, BOARD, 123, port, reply)


def check(ok, what):
    global fails
    if not ok:
        fails += 1
        print('FAIL:', what)


log = os.path.join(work, 'rtc.log')


def fp(*args, good=True):
    env = dict(os.environ, FP486_NET=net.path, FP486_RTC_LOG=log)
    r = subprocess.run([f'{work}/fp486', 'TIME', *args], env=env, capture_output=True, text=True, timeout=120)
    print(f'$ FP486 TIME {" ".join(args)}\n{r.stdout}', end='')
    check((r.returncode == 0) == good, f'TIME {" ".join(args)} returned {r.returncode}')
    return r.stdout


def cfg(*settings):
    subprocess.run([f'{work}/fp486', 'CFG', *settings], capture_output=True, check=True)


def last_start():
    """The time the RTC got and when its divider started, as the served clock."""
    with open(log) as f:
        line = f.read().splitlines()[-1]
    stamp, at = line.split(' at ')
    when = time.strptime(stamp.split(' wd')[0], '%Y-%m-%d %H:%M:%S')
    return when, int(line.split(' wd')[1][0]), BASE + float(at) - net.started


net = Net()
net.records['pool.ntp.org'] = [SILENT, GOOD]
net.records['liar.test'] = [LIAR]

# The default server, in Central European summer time.
cfg('TZ=CET-1CEST,M3.5.0,M10.5.0/3')
out = fp('/SYNC')
check('Asking pool.ntp.org' in out and 'CEST' in out and '192.0.2.20' in out, 'synced from the pool in CEST')
check(net.queries[-1] == 'pool.ntp.org', 'asked DNS for pool.ntp.org')
when, weekday, served = last_start()
# The divider starts at the served half second, 500 ms before its first tick.
check(abs(served - (calendar.timegm(when) - 7200 + 0.5)) < 0.15,
      f'RTC started at {served:.3f} for {time.strftime("%H:%M:%S", when)} local')
check(when.tm_hour == 12 and when.tm_mon == 7 and when.tm_mday == 15 and weekday == 4, 'local summer time, Wednesday')

# NTP_SERVER= overrides; a server out of sync is not believed.
cfg('NTP_SERVER=liar.test')
out = fp('/SYNC', good=False)
check('does not answer' in out, 'unsynchronized server refused')
# A server on the command line, as an address; UTC without TZ=.
cfg('TZ=')
out = fp('/SYNC', '192.0.2.20')
check('UTC' in out and '192.0.2.20' in out, 'synced by address in UTC')
when, _, _ = last_start()
check(when.tm_hour == 10, 'UTC hour')
out = fp('/SYNC', 'nowhere.test', good=False)
check('unknown' in out, 'unknown name')
# Without a name server from DHCP, the router answers names.
net.dns_option = False
out = fp('/SYNC', 'pool.ntp.org')
check('192.0.2.20' in out, 'router as name server')
net.dns_option = True
# Zones.
out = fp('/ZONE', '9')
check('Sydney' in out, 'zone by number')
out = fp()
check('Sydney' in out and 'liar.test' in out, 'TIME shows zone and server')
fp('/ZONE', 'NOTAZONE', good=False)
fp('/ZONE', '<+0545>-5:45')
out = fp('/SYNC', '192.0.2.20')
when, _, _ = last_start()
check(when.tm_hour == 16 and when.tm_min == 5, 'Nepal is 5:45 ahead')
cfg('TZ=', 'NTP_SERVER=')
sys.exit(1 if fails else 0)
