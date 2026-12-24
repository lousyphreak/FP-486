#!/usr/bin/env python3
"""The DECELERATOR soundtrack for the Roland MT-32: song.py SONG.h BEATS.h

150 beats a minute; 600 ticks a second, so 60 to the sixteenth note. The song
brings its own timbres and follows the demo's scenes bar by bar. The second file tells the pictures where the drums hit.
"""
import random
import sys

S = 60                                  # ticks in a sixteenth
BAR = 16 * S
random.seed(486)

# --- the synthesizer: timbres, patches, parts ------------------------------------

SETUP = []


def sysex(address, data):
    body = list(address) + [int(v) for v in data]
    assert all(0 <= v < 128 for v in body), body
    SETUP.append([0xf0, 0x41, 0x10, 0x16, 0x12] + body + [-sum(body) & 127, 0xf7])


def partial(wave='saw', coarse=36, fine=50, follow=16, width=0,
            pitch=(0, 0, 0, 0, 0, 0, 0, 50, 50, 50, 50, 50), lfo=(0, 0, 0),
            cutoff=100, resonance=0, key=9, env=0, touch=0, shape=(0, 0, 0, 0, 0, 100, 100, 100, 100),
            level=100, velocity=75, amp=(0, 0, 0, 0, 20, 100, 100, 100, 100)):
    """One partial: a square or saw wave through the LA32's resonant filter, or
    a PCM sample. shape and amp are five envelope times, then four levels."""
    pcm = wave if isinstance(wave, int) else 0
    return ([coarse, fine, follow, 1, 1 if wave == 'saw' else 0, pcm, width, 7]
            + list(pitch) + list(lfo)
            + [cutoff, resonance, key, 64, 7, env, touch, 0, 0] + list(shape)
            + [level, velocity, 64, 12, 64, 12, 0, 0] + list(amp))


OFF = partial(level=0)
timbres = {}


def timbre(name, structure, *partials, sustain=True):
    """structure: 0 two synth waves, 1 the same with ring modulation, 2 sample
    and synth wave, 5 two samples"""
    n = len(timbres)
    timbres[name] = n
    p = list(partials) + [OFF] * (4 - len(partials))
    data = ([ord(c) for c in name.ljust(10)[:10]] + [structure, structure if len(partials) > 2 else 0,
            (1 << len(partials)) - 1, 0 if sustain else 1] + [v for q in p for v in q])
    assert len(data) == 246
    sysex((8, n * 2, 0), data)


def fall(depth, *times_levels):
    """a pitch envelope: depth, four times, five levels"""
    return (depth, 0, 0) + times_levels


sysex((0x7f, 0, 0), [0])                # everything back to its defaults

timbre('Decel Pump', 0,                 # swells up after the kick, with an octave below
       partial('saw', 36, 54, cutoff=58, resonance=12, env=60, touch=70, key=5,
               shape=(8, 34, 44, 50, 16, 80, 100, 70, 56), velocity=80, amp=(6, 30, 40, 50, 10, 80, 100, 96, 92)),
       partial('square', 24, 48, cutoff=60, resonance=2, env=30, touch=40, key=4,
               shape=(4, 34, 44, 50, 16, 90, 100, 86, 80), velocity=80, amp=(4, 30, 40, 50, 10, 85, 100, 98, 96)))
timbre('Decel Stab', 0,
       partial('saw', 36, 55, cutoff=66, resonance=10, env=64, touch=60, key=8,
               shape=(0, 42, 44, 48, 30, 100, 66, 44, 30), velocity=70, amp=(0, 38, 48, 54, 30, 100, 90, 72, 50)),
       partial('square', 48, 45, width=30, cutoff=66, resonance=10, env=64, touch=60, key=8,
               shape=(0, 42, 44, 48, 30, 100, 66, 44, 30), level=88, velocity=70, amp=(0, 38, 48, 54, 30, 100, 90, 72, 50)))
timbre('Decel Rise', 5,                 # looped cymbals, swelling and climbing
       partial(59, 34, 50, follow=3, pitch=(8, 0, 0, 72, 74, 74, 0, 20, 45, 70, 95, 50), velocity=60,
               amp=(66, 74, 74, 60, 10, 60, 84, 100, 100)),
       partial(61, 38, 50, follow=3, pitch=(7, 0, 0, 72, 74, 74, 0, 20, 45, 70, 95, 50), velocity=60,
               amp=(66, 74, 74, 60, 10, 60, 84, 100, 100)))
# Drums play at their own pitch whatever the key.
timbre('Decel Kick', 2,
       partial(54, 34, 50, follow=3, pitch=fall(5, 3, 6, 20, 60, 75, 60, 52, 50, 50), velocity=60,
               amp=(0, 30, 30, 30, 0, 100, 70, 30, 0)),
       partial('square', 12, 50, follow=3, pitch=fall(10, 8, 20, 30, 30, 100, 68, 56, 51, 50), cutoff=66, resonance=0,
               key=3, velocity=55, amp=(0, 30, 40, 42, 0, 100, 96, 72, 0)), sustain=False)
timbre('Decel Snar', 5,
       partial(56, 35, 50, follow=3, pitch=fall(4, 6, 20, 40, 60, 66, 54, 50, 48, 45), velocity=70,
               amp=(0, 100, 100, 100, 0, 100, 100, 100, 0)),
       partial(55, 38, 50, follow=3, level=94, velocity=72, amp=(0, 100, 100, 100, 0, 100, 100, 100, 0)), sustain=False)
timbre('Decel Clap', 5,
       partial(64, 34, 50, follow=3, velocity=70, amp=(0, 100, 100, 100, 0, 100, 100, 100, 0)), sustain=False)
timbre('Decel Boom', 5,                 # two slow toms for the big hits
       partial(57, 18, 50, follow=3, pitch=fall(5, 10, 40, 60, 80, 80, 60, 50, 45, 40), velocity=60,
               amp=(0, 60, 60, 60, 0, 100, 90, 70, 0)),
       partial(54, 26, 50, follow=3, velocity=60, amp=(0, 60, 60, 60, 0, 100, 90, 70, 0)), sustain=False)

LEAD, ECHO, BASS, ARP, ARP2, PAD, HIT, FX, DRUM = range(1, 10)
RESERVE = {LEAD: 3, ECHO: 3, BASS: 2, ARP: 3, ARP2: 2, PAD: 6, HIT: 4, FX: 3, DRUM: 6}
assert sum(RESERVE.values()) == 32
# System area: hall reverb, reserves, channels 2-10, master volume
sysex((0x10, 0, 0), [64, 1, 5, 5] + [RESERVE[p] for p in range(1, 10)] + list(range(1, 10)) + [87])

PRESETS = {'Piano': 0, 'EPiano': 3, 'Clavinet': 19, 'SynBass': 28, 'Chorale': 34, 'Soundtrack': 36, 'IceRain': 41,
           'EchoPan': 43, 'DoctorSolo': 44, 'Strings': 48, 'Strings3': 50, 'Pizzicato': 51, 'Violin': 52,
           'Contrabass': 56, 'Harp': 57, 'Guitar': 59, 'Sitar': 63, 'PickBass': 66, 'Slap': 68, 'Fretless': 70,
           'Flute': 72, 'PanPipes': 77, 'Sax': 79, 'Oboe': 84, 'Trumpet': 88, 'Trombone': 90, 'FrHorn': 92,
           'BrassSect': 95, 'Vibes': 97, 'SynMallet': 99, 'Glock': 101, 'TubeBell': 102, 'Xylophone': 103, 'Marimba': 104,
           'Koto': 105, 'Sho': 106, 'Shakuhachi': 107, 'Breath': 111, 'Timpani': 112, 'Taiko': 117, 'Hit': 122, 'WaterBell': 126}
OWN = 5                                 # programs 5 and up: the timbres above
patches = []
for name, n in timbres.items():
    if n < 3:
        PRESETS[name] = OWN + n
        patches += [2, n, 24, 50, 2, 0, 1, 0]
sysex((5, 0, OWN * 8), patches)

# Rhythm keys: timbre (0-63 memory, 64- ROM rhythm), level, pan, reverb
SIDE, ASNARE, TAMB, COWB, BONGO1, BONGO2, TIMB1, TIMB2, CABASA, CLAVE = 37, 38, 54, 56, 60, 61, 65, 66, 69, 75
KICK, SNARE, CLAP, HAT, OPEN, CRASH, RIDE, TOM1, TOM2, TOM3, BOOM, CONGA1, CONGA2, SHAKE = 36, 40, 39, 42, 46, 49, 51, 50, 47, 43, 35, 62, 63, 70
for key, tone, level, pan, wet in ((KICK, timbres['Decel Kick'], 100, 7, 0), (SNARE, timbres['Decel Snar'], 100, 7, 1),
                                   (CLAP, timbres['Decel Clap'], 92, 7, 1), (BOOM, timbres['Decel Boom'], 100, 7, 1)):
    sysex((3, 1 + ((key - 24) * 4 + 16 >> 7), (key - 24) * 4 + 16 & 127), [tone, level, pan, wet])
sysex((0x20, 0, 0), [ord(c) for c in 'FP-486  DECELERATOR '])

# --- the score -------------------------------------------------------------------

events = []                             # tick, order, bytes


def put(tick, order, *data):
    events.append((int(tick), order, [int(v) for v in data]))


beats = [0] * (96 * 16)                 # how hard each sixteenth hits, 0 to 9
playing = {}                            # the parts' programs


def accent(part, at, key, velocity):
    """What the pictures should answer to: drums that one feels, and hits"""
    weight = {KICK: 1, BOOM: 1, SNARE: .85, ASNARE: .8, CLAP: .7, TOM1: .6, TOM2: .6, TOM3: .6}.get(key, 0) if part == DRUM else \
        {'Hit': 1, 'Timpani': .8, 'Taiko': .55}.get(playing.get(part), 0)
    i = round(at)
    if i < len(beats):
        beats[i] = max(beats[i], min(9, round(9 * weight * (velocity / 122) ** 1.6)))


def note(part, at, length, key, velocity):
    """at and length in sixteenths from the start of the song"""
    if part == DRUM:
        length = .5
    a = round(at * S)
    b = max(a + 6, round((at + length) * S) - 4)
    if a >= 96 * BAR:
        return
    velocity = max(1, min(127, round(velocity)))
    accent(part, at, key, velocity)
    put(a, 2, 0x90 | part, key, velocity)
    put(b, 0, 0x80 | part, key, 64)


# Balance between the sounds, on top of each part's volume
TRIM = {'Decel Rise': 1.4, 'FrHorn': .8, 'Trumpet': 1.2, 'Sax': 1.25, 'Taiko': .78, 'Strings': .88, 'Guitar': .84,
        'Slap': .92, 'Fretless': .88, 'EPiano': .86, 'PickBass': .94, 'Trombone': .92, 'Violin': 1.15, 'Oboe': 1.1, 'Strings3': .95}


def program(part, bar, name, volume, pan=64):
    volume = min(127, volume * TRIM.get(name, 1) * (1 if name in ('Hit', 'Timpani', 'Taiko') else .9))
    playing[part] = name
    t = round(bar * BAR) - 12
    t = max(t, 0)
    put(t, 1, 0xc0 | part, PRESETS[name])
    control(part, 7, volume, t)
    control(part, 10, pan, t)
    control(part, 11, 127, t)


def control(part, number, value, tick):
    put(tick, 1, 0xb0 | part, number, max(0, min(127, round(value))))


def swell(part, a, b, first, last, steps=32, number=11):
    """a controller from bar a to bar b"""
    old = None
    for i in range(steps + 1):
        v = round(first + (last - first) * i / steps)
        if v != old:
            control(part, number, v, round((a + (b - a) * i / steps) * BAR) - (6 if i == steps else 0))
        old = v


def pump(part, a, b, depth=80):
    """Duck a part under the kick on every beat."""
    for beat in range(round(a * 4), round(b * 4)):
        for i in range(6):
            control(part, 11, 127 - depth * (1 - i / 5) ** 1.3, beat * 4 * S + i * 26)


NAMES = {n: i for i, n in enumerate(['c', 'c#', 'd', 'd#', 'e', 'f', 'f#', 'g', 'g#', 'a', 'a#', 'b'])}
NAMES.update({'db': 1, 'eb': 3, 'gb': 6, 'ab': 8, 'bb': 10})


def key(text):
    return NAMES[text[:-1]] + 12 * int(text[-1]) + 12


def tune(part, bar, text, velocity=100, shift=0, late=0, gate=1.0, accent=8):
    """'d5:6 r:2 f5:4': notes and their sixteenths"""
    at = bar * 16
    for word in text.replace('|', ' | ').split():
        if word == '|':
            assert (at - bar * 16) % 16 == 0, (text, at)
            continue
        name, length = word.split(':')
        length = float(length)
        if name != 'r':
            note(part, at + late, length * gate, key(name) + shift, velocity + (accent if at % 4 == 0 else 0))
        at += length
    return at


CHORDS = {'m9': (0, 3, 10, 14), 'maj7': (0, 4, 7, 11), '9': (0, 4, 10, 14), '': (0, 4, 7), 'm': (0, 3, 7), '7': (0, 4, 10), 'm7': (0, 3, 10), 'sus': (0, 5, 7), 'o': (0, 3, 6)}


def chord(name):
    root = name[:2] if len(name) > 1 and name[1] in '#b' and name[:2].lower() in NAMES else name[:1]
    return NAMES[root.lower()], CHORDS[name[len(root):]]


def voicing(name, low):
    """The chord's three notes, each in the octave above low"""
    r, c = chord(name)
    return sorted(low + (r + i - low) % 12 for i in c)


def pads(part, bar, names, low, velocity, each=1, wide=False, gate=.99):
    for i, name in enumerate(names.split()):
        v = voicing(name, low)
        if wide:
            v = v + [min(v) - 12]
        for k in v:
            note(part, (bar + i * each) * 16, 16 * each * gate, k, velocity)


def drums(bar, count, last_fill=False, **lines):
    """lines: key name -> pattern of sixteenths; 1-9 velocities, x = 9, . = rest"""
    for b in range(count):
        for name, pattern in lines.items():
            k = globals()[name.upper()]
            p = pattern.replace(' ', '')
            for i in range(16):
                c = p[(b * 16 + i) % len(p)]
                if c != '.':
                    if last_fill and b == count - 1 and i >= 8 and k in (SNARE, HAT, OPEN, CLAP):
                        continue
                    note(DRUM, (bar + b) * 16 + i, .5, k, 127 if c == 'x' else 20 + int(c) * 12)


def fill(bar, start=8):
    """Toms and snares to the end of the bar"""
    seq = [SNARE, SNARE, TOM1, TOM1, SNARE, TOM2, TOM3, TOM3, SNARE, SNARE, SNARE, SNARE, TOM1, TOM2, TOM3, TOM3]
    for i in range(start, 16):
        note(DRUM, bar * 16 + i, .5, seq[i - start], 88 + 39 * (i - start) / (15 - start))


def roll(bar, bars, low=30, high=127, rate=1.0, stop=0):
    n = round((bars * 16 - stop) / rate)
    for i in range(n):
        note(DRUM, bar * 16 + i * rate, .4, SNARE, low + (high - low) * (i / n) ** 1.4 + (6 if i % 4 == 0 else -4))


def boom(bar, hit=True):
    note(DRUM, bar * 16, 1, BOOM, 127)
    note(DRUM, bar * 16, 1, CRASH, 110)


def bass(bar, names, pattern, velocity=104, low=26, gate=.85):
    """pattern: one character a sixteenth; 0 root, 1 octave, 5 fifth, 7 seventh, . rest"""
    offsets = {'0': 0, '1': 12, '5': 7, '7': 10, '3': None, '2': 24}
    pattern = pattern.replace(' ', '')
    for i, name in enumerate(names.split()):
        r, c = chord(name)
        root = low + (r - low) % 12
        for j in range(16):
            ch = pattern[(i * 16 + j) % len(pattern)]
            if ch != '.':
                o = c[1] if ch == '3' else offsets[ch]
                note(BASS, (bar + i) * 16 + j, gate, root + o, velocity + (12 if j % 4 == 0 else 0))


def pumping(part, bar, names, volume=127, velocity=118):
    """The bass between the kicks: nothing on the beat, then three
    sixteenths that swell up to the next one"""
    program(part, bar, 'Decel Pump', volume)
    for i, name in enumerate(names.split()):
        r, _ = chord(name)
        root = 33 + (r - 33) % 12
        for j in range(16):
            if j % 4:
                note(part, (bar + i) * 16 + j, .9, root + (12 if j == 15 else 0), velocity * (.72, .88, 1)[j % 4 - 1])
    pump(part, bar, bar + len(names.split()), 100)


def arp(bar, names, order, low, velocity, rate=1, part=ARP, echo=3, gate=.9, wave=0, each=1):
    """order: indices into the chord over several octaves; echoes go to ARP2"""
    order = [int(c, 16) for c in order.replace(' ', '')]
    n = 0
    for i, name in enumerate(names.split()):
        v = voicing(name, low)
        ladder = [k + 12 * o for o in range(4) for k in v]
        for j in range(round(16 * each / rate)):
            at = (bar + i * each) * 16 + j * rate
            loud = velocity if not callable(velocity) else velocity(at / 16)
            loud += (10 if j % 4 == 0 else 0) - (8 if j & 1 else 0)
            k = ladder[order[n % len(order)]]
            n += 1
            note(part, at, rate * gate, k, loud)
            if echo:
                note(ARP2, at + echo, rate * gate, k, loud * .72)


def hits(part, bar, names, pattern, low, velocity, length=1.5):
    pattern = pattern.replace(' ', '')
    for i, name in enumerate(names.split()):
        for j in range(16):
            c = pattern[(i * 16 + j) % len(pattern)]
            if c != '.':
                for k in voicing(name, low):
                    note(part, (bar + i) * 16 + j, length, k, velocity - (0 if c == 'x' else 22))


def riser(bar, bars, velocity=120):
    note(FX, bar * 16, bars * 16 - .5, 60, velocity)


# The two themes: eight bars in D minor, and the bright one in D major
THEME = '''d5:3 e5:3 f5:2 a5:6 g5:2 | f5:3 g5:3 f5:2 d5:6 c5:2 | c5:3 f5:3 a5:2 c6:6 a5:2 | g5:3 a5:3 g5:2 e5:8 |
           d6:3 c6:3 a5:2 f5:4 a5:4 | a#5:3 a5:3 f5:2 d5:4 f5:4 | g5:3 a5:3 a#5:2 d6:4 a#5:4 | a5:3 g5:3 e5:2 c#5:4 e5:4 |'''
THEME_LOW = '''a4:3 a4:3 d5:2 f5:6 e5:2 | d5:3 d5:3 d5:2 a#4:6 a4:2 | a4:3 c5:3 f5:2 a5:6 f5:2 | e5:3 e5:3 e5:2 c5:8 |
               a5:3 a5:3 f5:2 d5:4 f5:4 | f5:3 f5:3 d5:2 a#4:4 d5:4 | d5:3 d5:3 g5:2 a#5:4 g5:4 | e5:3 e5:3 c#5:2 a4:4 c#5:4 |'''
CHANGES = 'Dm Bb F C Dm Bb Gm A'
BRIGHT = '''f#5:8 e5:4 d5:4 | e5:6 c#5:2 a4:8 | d5:6 f#5:2 b5:8 | a5:6 g5:2 b4:4 d5:4 |
            f#5:8 a5:4 d6:4 | c#6:6 a5:2 e5:8 | f#5:6 a5:2 d6:4 c#6:4 | b5:6 a5:2 g5:4 f#5:4 |
            g5:6 f#5:2 e5:4 g5:4 | a5:6 g5:2 f#5:4 a5:4 | b5:6 a5:2 d6:4 b5:4 | c#6:4 e6:4 a5:4 c#6:4 |'''
BRIGHT_LOW = '''d5:8 a4:8 | c#5:8 a4:8 | b4:8 f#5:8 | d5:8 g4:8 | d5:8 f#5:8 | e5:8 c#5:8 | d5:8 f#5:8 | g5:8 d5:8 |
                b4:8 g4:4 b4:4 | c#5:8 a4:4 c#5:4 | d5:8 b5:4 g5:4 | e5:8 c#5:8 |'''
BRIGHT_CHANGES = 'D A Bm G D A Bm G Em F#m G A'


def riff(part, bar, names, pattern, low, velocity, gate=.8, each=1):
    """A figure over the chords: one character a sixteenth; a digit is a rung
    of the chord's ladder (a-c go on above 9), - holds the note, . rests."""
    pattern = pattern.replace(' ', '')
    for i, name in enumerate(names.split()):
        v = voicing(name, low)
        ladder = [k + 12 * o for o in range(5) for k in v]
        for j in range(16 * each):
            c = pattern[(i * 16 * each + j) % len(pattern)]
            if c in '.-':
                continue
            n = 1
            while (j + n) % 16 and pattern[(i * 16 * each + j + n) % len(pattern)] == '-':
                n += 1
            loud = velocity(bar + i * each + j / 16) if callable(velocity) else velocity
            loud += (12 if j % 8 == 0 else 5 if j % 4 == 0 else -6 if j & 1 else 0) + random.randint(-4, 4)
            note(part, (bar + i * each) * 16 + j, n * gate if n == 1 else n - .2, ladder[int(c, 16)], loud)


def strum(part, bar, names, pattern, low, velocity):
    """Guitar: D strokes down, U up, the strings a little apart"""
    pattern = pattern.replace(' ', '')
    for i, name in enumerate(names.split()):
        v = voicing(name, low)
        v = v + [v[0] + 12]
        for j in range(16):
            c = pattern[(i * 16 + j) % len(pattern)]
            if c in 'DUdu':
                order = v if c in 'Dd' else v[:0:-1]
                for n, k in enumerate(order):
                    note(part, (bar + i) * 16 + j + n * .13, 1.7, k, velocity - (0 if c in 'DU' else 22) - n * 3)


def run(part, at, length, first, last, scale, velocity, end=None):
    """A run through a scale; at and length in sixteenths"""
    steps = [k for k in range(min(first, last), max(first, last) + 1) if k % 12 in scale]
    if first > last:
        steps.reverse()
    for i, k in enumerate(steps):
        note(part, at + length * i / len(steps), length / len(steps) * 1.5, k, velocity + ((end or velocity) - velocity) * i / len(steps))


D_MINOR, D_MAJOR, E_MINOR, G_MINOR = {2, 4, 5, 7, 9, 10, 0}, {2, 4, 6, 7, 9, 11, 1}, {4, 6, 7, 9, 11, 0, 2}, {7, 9, 10, 0, 2, 3, 5}


def bend(part, at, length, first, last=0, steps=10):
    """Slide the pitch, in semitones; at and length in sixteenths"""
    for i in range(steps + 1):
        v = round(8192 + (first + (last - first) * i / steps) * 8192 / 12)
        v = max(0, min(16383, v))
        put((at + length * i / steps) * S - (3 if i == 0 else 0), 1, 0xe0 | part, v & 127, v >> 7)


def scoop(part, bar, places, depth=-1.2, length=1.1):
    """Slide into the notes at these sixteenths, as a player would"""
    for p in places:
        bend(part, bar * 16 + p, length, depth, 0, 6)


def vibrato(part, bar, places, depth=60):
    """The modulation wheel on long notes: (start, end) in sixteenths"""
    for a, b in places:
        control(part, 1, 0, (bar * 16 + a) * S)
        swell(part, bar + (a + 1.5) / 16, bar + b / 16, 0, depth, 8, 1)
        control(part, 1, 0, (bar * 16 + b) * S - 4)


def timpani(part, bar, count, first, last, key=38, rate=1):
    for i in range(count):
        note(part, bar * 16 + i * rate, rate, key, first + (last - first) * i / count)


def rock(bar, bars, filled=True):
    """A drummer with an acoustic snare"""
    drums(bar, bars, filled, kick='x...x...x..7x...', snare='....x.......x...', asnare='....x..2.2..x..3',
          hat='7.4.7.4.7.4.7.4.', open='..7...7...7...7.')
    if filled:
        fill(bar + bars - 1)


def intro():
    program(PAD, 0, 'Soundtrack', 92); program(FX, 0, 'Timpani', 118); program(HIT, 0, 'Chorale', 100)
    program(ECHO, 0, 'TubeBell', 96, 40); program(LEAD, 0, 'FrHorn', 96); program(BASS, 0, 'Contrabass', 104)
    program(ARP, 0, 'Harp', 110, 28); program(ARP2, 0, 'Strings3', 80, 92)
    control(DRUM, 7, 110, 0)
    # Out of the dark: basses and a drone, then a choir
    note(BASS, 0, 63, 26, 92); note(BASS, 64, 31.5, 26, 100); note(BASS, 96, 15.5, 34, 104); note(BASS, 112, 15, 33, 112)
    swell(BASS, 0, 3, 30, 120)
    for k in (50, 57):
        note(PAD, 0, 62, k, 84)
    swell(PAD, 0, 4, 50, 118)
    pads(HIT, 2, 'Dm Bb Dm Bb Gm A', 57, 88, gate=.97); swell(HIT, 2, 7.9, 60, 127)
    # One stroke with every line on the screen
    for b in (.5, 2, 4, 6):
        boom(b)
        note(FX, b * 16, 6, 38, 124); note(FX, b * 16 + 1.5, 2, 38, 70)
    # The theme's first notes, far off
    tune(ECHO, 1, 'd5:4 a5:4 g5:8 | r:16 | f5:4 d5:4 e5:8 |', 92)
    run(ARP, 1 * 16 + 8, 8, 50, 86, {2, 5, 9}, 52, 84); run(ARP, 3 * 16 + 8, 8, 86, 50, {10, 2, 5}, 80, 52)
    tune(LEAD, 4, 'd4:3 e4:3 f4:2 a4:6 g4:2 | f4:3 g4:3 f4:2 d4:8 | g4:3 a4:3 a#4:2 d5:8 | e5:8 c#5:8 |', 104)
    vibrato(LEAD, 4, [(8, 14), (24, 32), (40, 48)], 40)
    riff(ARP2, 4, 'Dm Bb Gm', '0.00 1.00 2.00 1.00', 50, lambda b: 66 + 14 * (b - 4), gate=.55)
    riff(ARP2, 7, 'A', '0000 1111 2222 3333', 57, lambda b: 104 + 20 * (b - 7), gate=.55)
    drums(4, 2, kick='8.......8.......'); drums(6, 1, kick='8...8...8...8...')
    timpani(FX, 7, 14, 50, 127, 33)
    roll(6.5, 1.5, 24, 124, stop=2)
    run(ARP, 7 * 16 + 6, 9, 57, 93, {9, 1, 4}, 70, 124)
    note(DRUM, 7 * 16 + 8, 1, CRASH, 60)


def title(b=8):
    """Orchestra and band"""
    program(LEAD, b, 'Trumpet', 116, 74); program(ECHO, b, 'FrHorn', 96, 44); program(PAD, b, 'Strings', 92)
    program(ARP, b, 'Strings3', 92, 24); pumping(ARP2, b, CHANGES); program(HIT, b, 'Hit', 118)
    program(FX, b, 'TubeBell', 92, 100); program(FX, b + 4, 'BrassSect', 104, 84); program(BASS, b, 'PickBass', 112)
    boom(b); note(DRUM, (b + 4) * 16, 1, CRASH, 118)
    note(HIT, b * 16, 5, 50, 127); note(HIT, (b + 4) * 16, 5, 50, 122); note(HIT, (b + 7) * 16 + 8, 3, 57, 112)
    tune(LEAD, b, THEME, 114, shift=0, gate=.93); tune(ECHO, b, THEME, 100, shift=-12, gate=.95)
    vibrato(LEAD, b, [(8, 14), (40, 46), (56, 64)], 45)
    pads(PAD, b, CHANGES, 62, 92); pump(PAD, b, b + 7.75, 70)
    riff(ARP, b, CHANGES, '0.00 1.10 0.00 2.10', 50, 100, gate=.5)
    for i, k in enumerate((74, 70, 65, 72)):
        note(FX, (b + i) * 16, 14, k, 92)
    bass(b, CHANGES, '0.00 0.00 0.01 0.50', 110)
    hits(FX, b + 4, 'Dm Bb Gm A', 'x..x..x.....x.x.', 57, 108)
    rock(b, 4); rock(b + 4, 4)
    drums(b + 4, 4, True, tamb='5.7.5.7.5.7.5.7.')
    run(PAD, (b + 7) * 16 + 12, 4, 69, 81, D_MINOR, 90, 120)


def tunnel(b=16):
    """Machines: slap bass, marimba, bamboo and a lot of percussion"""
    names = 'Dm Dm Bb C Dm Dm Gm A'
    program(BASS, b, 'Slap', 124); program(ARP, b, 'Marimba', 118, 22); pumping(ARP2, b, names)
    program(PAD, b, 'Soundtrack', 74); program(HIT, b, 'Shakuhachi', 78, 48); program(LEAD, b, 'DoctorSolo', 92, 70)
    program(ECHO, b, 'SynMallet', 110, 96); program(FX, b, 'BrassSect', 100, 78)
    boom(b)
    bass(b, names, '0.0. .010 .0.7 .01.', 114, low=28, gate=.7)
    # Threes against the fours
    riff(ARP, b, names, '3.4 5.3 4.5 3.4 5.36', 50, 106)
    for i, (k, n) in enumerate(((69, 14), (74, 14), (69, 12), (76, 14))):
        at = (b + i * 2) * 16 + (8 if i & 1 else 0)
        note(HIT, at, n * .55, k, 104)
        bend(HIT, at, 1.6, -3, 0); bend(HIT, at + n * .4, 1.8, 0, -2); bend(HIT, at + n * .4 + 3.5, .1, 0, 0, 1)
    pads(PAD, b + 2, 'Bb C Dm Dm Gm A', 45, 76); pump(PAD, b + 2, b + 8, 80)
    line = '''d5:1 d5:1 r:1 d5:1 f5:2 d5:2 g5:2 f5:2 d5:2 c5:2 | d5:1 d5:1 r:1 d5:1 f5:2 d5:2 a5:6 r:2 |
              g5:1 g5:1 r:1 g5:1 a#5:2 g5:2 d6:4 a#5:2 g5:2 | a5:1 a5:1 r:1 a5:1 c#6:2 a5:2 e6:8 |'''
    tune(LEAD, b + 4, line, 110, gate=.85); scoop(LEAD, b + 4, (4, 24, 40, 56), -2, 1.3)
    tune(ECHO, b + 4, line, 108, shift=12, gate=.6)
    hits(FX, b + 4, 'Dm Dm Gm A', '......x..x......', 57, 104, length=1)
    hits(FX, b + 7, 'A', '..........x.x.x.', 57, 112, length=1)
    drums(b, 8, kick='x...x...x...x..7', snare='....x.......x...', asnare='....x.......x..3', hat='5355535553555355', conga1='..6..6....6..6..',
          conga2='7......7.7......', clave='..5...5.....5...')
    drums(b + 4, 4, clap='....x.......x...', timb1='............7.5.', timb2='.......6........', tamb='..7...7...7...7.')
    fill(b + 3, 12); fill(b + 7)


def mirror(b=24):
    """Piano, oboe and violin over a choir"""
    names = 'Bb C Dm F Bb C Dm A'
    program(ARP, b, 'Piano', 112, 44); program(LEAD, b, 'Oboe', 114, 58); program(ECHO, b, 'Glock', 108, 98)
    program(PAD, b, 'Strings', 78); program(HIT, b, 'Chorale', 90); program(BASS, b, 'Fretless', 116)
    program(ARP2, b, 'Harp', 116, 92); program(FX, b, 'Timpani', 116)
    note(DRUM, b * 16, 1, CRASH, 100); note(FX, b * 16, 6, 34, 116)
    melody = '''f5:6 g5:2 a#5:8 | g5:6 a5:2 c6:8 | a5:6 a#5:2 d6:4 c6:4 | a5:8 f5:4 g5:4 |
                a#5:6 c6:2 d6:8 | c6:6 d6:2 e6:8 | f6:4 e6:4 d6:4 a5:4 | e6:8 c#6:8 |'''
    tune(LEAD, b, melody, 104, gate=.97); vibrato(LEAD, b, [(8, 16), (24, 32), (72, 80), (88, 96), (112, 120)], 50)
    riff(ARP, b, names, '0.2.3.4.5.4.3.2.', 46, 84, gate=1.6); riff(ARP, b + 4, 'Bb C Dm A', '..5...6...7...6.', 46, 74, gate=1.6)
    tune(ECHO, b, 'r:8 a#6:2 f6:2 d6:4 | r:8 c7:2 g6:2 e6:4 | r:12 a6:4 | r:8 c7:2 a6:2 f6:4 |', 88)
    pads(PAD, b, names, 53, 78); pads(HIT, b + 2, 'Dm F Bb C Dm A', 60, 86)
    bass(b, 'Bb C Dm F', '0......5....1...', 104, gate=3.6); bass(b + 4, 'Bb C Dm A', '0..0..5...0.1.5.', 106, gate=1.8)
    # A quiet kit first, then the violin takes the tune and the band joins in
    drums(b, 4, kick='x.......7.x.....', side='....8.......8...', ride='6.4.6.4.6.4.6.4.')
    program(LEAD, b + 4, 'Violin', 110, 62); pumping(ECHO, b + 4, 'Bb C Dm A', 122)
    run(ARP2, (b + 3) * 16 + 8, 8, 53, 89, {5, 9, 0}, 60, 116); run(ARP2, (b + 7) * 16 + 8, 8, 93, 57, {9, 1, 4}, 110, 70)
    note(DRUM, (b + 4) * 16, 1, CRASH, 112); note(FX, (b + 4) * 16, 6, 34, 120); timpani(FX, b + 7.5, 8, 50, 118, 33)
    drums(b + 4, 4, True, kick='x...x...x.7.x...', snare='....8.......8...', asnare='....x.......x..2', ride='7.5.7.5.7.5.7.5.', tamb='....5.......5...')
    fill(b + 7, 12)


def galaxy(b=32):
    """Weightless: pipes, harp and glass, no drums at first"""
    names = 'Bb F C Dm Bb F Gm A'
    program(LEAD, b, 'PanPipes', 108, 56); program(ECHO, b, 'EchoPan', 60, 96); program(PAD, b, 'Soundtrack', 88)
    program(HIT, b, 'Strings', 88, 74); program(ARP, b, 'Harp', 124, 30); program(ARP2, b, 'IceRain', 70, 100)
    program(BASS, b, 'Fretless', 112); program(FX, b, 'WaterBell', 62, 24)
    boom(b)
    for i, name in enumerate(names.split()):
        note(PAD, (b + i) * 16, 15.5, voicing(name, 50)[0], 84); note(PAD, (b + i) * 16, 15.5, voicing(name, 50)[2], 78)
    melody = '''d5:12 f5:4 | c5:12 a4:4 | g4:8 c5:4 e5:4 | f5:4 e5:4 d5:8 | d5:8 f5:4 a#5:4 | a5:12 f5:4 | g5:8 a#5:4 d6:4 | c#6:8 e6:8 |'''
    tune(LEAD, b, melody, 106); scoop(LEAD, b, (0, 16, 32, 56, 64, 80, 96, 112), -2, 1.6)
    vibrato(LEAD, b, [(4, 12), (20, 28), (56, 64), (84, 92), (112, 120)], 45)
    riff(ARP, b, names, '0.2.3.5.7.5.3.2.', 46, lambda x: 84 + 4 * (x - b), gate=2.4)
    riff(ARP2, b, names, '....6.......7...', 58, 78, gate=3); note(FX, b * 16, 12, 74, 88); note(FX, (b + 4) * 16, 12, 77, 88)
    tune(ECHO, b + 4, melody.split('|', 4)[4], 78, late=3, shift=12)
    pads(HIT, b + 4, 'Bb F Gm A', 62, 88, gate=.98); swell(HIT, b + 4, b + 7.9, 60, 127)
    bass(b, 'Bb F C Dm', '0.........5.1...', 98, gate=5); pumping(BASS, b + 4, 'Bb F Gm A', 100, 104)
    scoop(BASS, b, (0, 16, 32, 48), -2, 1)
    drums(b + 2, 5, cabasa='5.3.5.3.5.3.5.3.'); drums(b + 4, 2, kick='8...8...8...8...', side='....7.......7...')
    drums(b + 6, 2, kick='8...8...8...8...')
    roll(b + 7, 1, 40, 127, stop=1)
    program(FX, b + 6, 'Timpani', 118); timpani(FX, b + 7, 15, 40, 126, 33)
    run(ARP, (b + 7) * 16 + 8, 7, 57, 97, {9, 1, 4}, 90, 127)


def terrain(b=40):
    """The hero's theme: horns, strings and guitar"""
    names = BRIGHT_CHANGES
    program(LEAD, b, 'FrHorn', 104, 54); program(ECHO, b, 'Trumpet', 100, 80); program(PAD, b, 'Strings', 98)
    program(ARP, b, 'Guitar', 120, 22); program(HIT, b, 'BrassSect', 98, 78); program(ARP2, b, 'Flute', 104, 100)
    program(BASS, b, 'PickBass', 116); program(FX, b, 'Timpani', 120)
    boom(b); note(FX, b * 16, 5, 38, 127); note(FX, b * 16 + 2, 3, 38, 100); note(FX, b * 16 + 3, 3, 45, 112)
    # Horns alone, joined by trumpets, then by everybody
    tune(LEAD, b, BRIGHT, 116, shift=-12, gate=.97); vibrato(LEAD, b, [(24, 32), (40, 48), (88, 96)], 35)
    tune(ECHO, b + 4, BRIGHT.split('|', 4)[4], 112, gate=.95)
    pump(PAD, b + 4, b + 12, 60); pads(PAD, b, names, 57, 92); tune(PAD, b + 8, 'g6:6 f#6:2 e6:4 g6:4 | a6:6 g6:2 f#6:4 a6:4 | b6:6 a6:2 d7:4 b6:4 | c#7:4 e7:4 a6:4 c#7:4 |', 100, shift=-12)
    strum(ARP, b, names, 'D..dU.dUD..dU.du', 50, 104)
    answer = '''r:8 a5:2 b5:2 d6:4 | r:8 e6:2 c#6:2 a5:4 | r:8 f#6:2 d6:2 b5:4 | r:8 d6:1 e6:1 g6:1 a6:1 b6:4 |'''
    tune(ARP2, b, answer, 100); pumping(ARP2, b + 4, ' '.join(names.split()[4:]))
    bass(b, names, '0..0 ..5. 0..0 .1.5', 108, gate=1.2)
    hits(HIT, b + 4, 'D A Bm G Em F#m G A', 'x.....x.....x.x.', 57, 100)
    for i, k in enumerate((38, 33, 35, 31, 38, 33, 35, 31, 40, 42, 31, 33)):
        if 3 < i < 11:
            note(FX, (b + i) * 16, 4, k if k > 32 else k + 12, 114)
    # A marching snare grows into the full kit
    drums(b, 4, kick='x...8...x...8...', asnare='7.2272.27.2272.2', tamb='....6.......6...'); fill(b + 3, 8)
    note(DRUM, (b + 4) * 16, 1, CRASH, 118); note(DRUM, (b + 8) * 16, 1, CRASH, 120)
    rock(b + 4, 4); rock(b + 8, 4); drums(b + 8, 3, ride='7...7...7...7...', tamb='5.7.5.7.5.7.5.7.')
    program(FX, b + 11, 'Decel Rise', 104); note(FX, (b + 11) * 16, 15.5, 60, 116)


def storm(b=52):
    """War drums. Every bar brings more, as on the screen."""
    names = 'Dm Dm F F G G Bb A'
    program(ARP, b, 'Strings3', 104, 30); program(ARP2, b, 'Xylophone', 122, 100); pumping(BASS, b, names, 127)
    program(FX, b, 'Taiko', 118, 50); program(HIT, b, 'Hit', 120); program(PAD, b, 'Chorale', 112)
    program(LEAD, b, 'Trumpet', 112, 80); program(ECHO, b, 'Trombone', 100, 40)
    boom(b)
    # Low strings: the engine
    riff(ARP, b, names, '0010 0100 1001 0021', 45, lambda x: 100 + 2.5 * (x - b), gate=.55)
    for i in range(8):
        for j, c in enumerate('9..5..9.5.9..5.7' if i < 4 else '9.59.59.9.595.97'):
            if c != '.':
                note(FX, (b + i) * 16 + j, 1.5, 48 if j % 3 else 43, 50 + int(c) * 8)
    for i, name in enumerate(names.split()):
        r, _ = chord(name)
        for j in ((0,), (0, 10), (0, 6), (0, 6, 12), (0, 6, 10), (0, 3, 6, 12), (0, 3, 6, 10, 14), (0, 2, 4, 6, 8, 10))[i]:
            note(HIT, (b + i) * 16 + j, 2, 48 + (r - 48) % 12, 126 if j == 0 else 108)
    pads(PAD, b + 2, 'F F G G Bb A', 60, 112, gate=.96); pump(PAD, b + 2, b + 8, 75)
    # Fanfares thrown between trumpets and trombones
    tune(LEAD, b + 2, '''f5:1 f5:1 a5:2 c6:4 r:8 | f5:1 a5:1 c6:2 f6:4 r:8 | g5:1 g5:1 b5:2 d6:4 r:8 | g5:1 b5:1 d6:2 g6:6 f6:2 d6:2 b5:2 |
                         a#5:2 d6:1 f6:1 a#6:4 f6:2 d6:2 a#5:2 d6:2 | c#6:2 e6:1 c#6:1 a5:2 c#6:2 e6:2 g6:2 a6:4 |''', 116, gate=.9)
    tune(ECHO, b + 2, '''r:8 c4:1 c4:1 f4:2 a4:4 | r:8 c4:1 f4:1 a4:2 c5:4 | r:8 d4:1 d4:1 g4:2 b4:4 | r:8 d4:1 g4:1 b4:2 d5:4 |
                         a#4:4 f4:4 d5:4 a#4:4 | a4:4 c#5:4 e5:4 a4:4 |''', 112, gate=.92)
    riff(ARP2, b + 4, 'G G Bb A', '3453 4564 5675 6787', 55, lambda x: 92 + 8 * (x - b - 4))
    beat = dict(kick='x.7.x..7x.7.x...', asnare='....x..5.5..x..5')
    drums(b, 2, kick='x...x...x...x...', tom3='8.....8.....8...', tom2='...6.....6....6.'); drums(b + 2, 2, hat='6.4.6.4.6.4.6.4.', **beat); fill(b + 3, 12)
    drums(b + 4, 4, True, hat='6464646464646464', open='..7.......7.....', snare='....x.......x...', **beat)
    for i in (2, 4, 6):
        note(DRUM, (b + i) * 16, 1, CRASH, 118)
    fill(b + 7)


def city(b=60):
    """Night: electric piano, vibraphone and a saxophone, then the big band"""
    program(ARP, b, 'EPiano', 112, 40); program(LEAD, b, 'Sax', 108, 60); program(ECHO, b, 'Vibes', 108, 96)
    program(PAD, b, 'Strings', 62); program(BASS, b, 'Fretless', 118); program(HIT, b, 'BrassSect', 100, 78)
    program(ARP2, b, 'Clavinet', 104, 20); names = 'Gm9 Ebmaj7 Bbmaj7 F9'
    note(DRUM, b * 16, 1, CRASH, 104)
    hits(ARP, b, names, 'x.....o...x.....', 57, 92, length=4)
    pads(PAD, b, 'Gm Eb Bb F', 65, 70)
    bass(b, 'Gm Eb Bb F', '0.....5.1...7.5.', 106, gate=2.2); scoop(BASS, b, (0, 16, 32, 48), -1.5, 1)
    tune(LEAD, b, 'r:4 d5:2 f5:2 g5:6 a#5:2 | a5:3 g5:1 f5:2 d5:8 r:2 | r:4 d5:2 f5:2 a#5:4 c6:2 d6:2 | c6:3 a#5:1 a5:2 f5:4 g5:6 |', 106)
    scoop(LEAD, b, (8, 22, 44, 58)); vibrato(LEAD, b, [(8, 14), (23, 30), (58, 64)], 55)
    tune(ECHO, b, 'r:16 | r:8 d6:2 a#5:2 g5:2 f5:2 | r:16 | r:10 c6:2 a5:2 f5:2 |', 92)
    drums(b, 4, kick='x.....x...x.....', side='....x.......x...', ride='7..57.7..57.7..5', hat='....6.......6...')
    fill(b + 3, 12)
    b += 4
    names = 'Gm Eb Cm D Gm Eb F A'
    program(BASS, b, 'Slap', 124); program(ECHO, b, 'Trumpet', 100, 84); program(PAD, b, 'Strings', 84)
    boom(b); pumping(FX, b, names, 118)
    melody = '''d5:3 g5:3 a5:2 a#5:6 a5:2 | g5:3 a#5:3 d#6:2 d6:4 c6:4 | c6:3 a#5:3 g5:2 d#5:4 g5:4 | a5:6 f#5:2 d5:4 f#5:4 |
                d6:3 a#5:3 g5:2 d6:4 f6:4 | g6:6 f6:2 d#6:4 a#5:4 | c6:3 a5:3 c6:2 f6:4 c6:4 | e6:8 c#6:4 a5:4 |'''
    under = '''a#4:3 d5:3 d5:2 g5:6 f5:2 | d#5:3 g5:3 a#5:2 a#5:4 g5:4 | d#5:3 d#5:3 d#5:2 c5:4 d#5:4 | f#5:6 d5:2 a4:4 d5:4 |
               a#5:3 g5:3 d5:2 a#5:4 d6:4 | d#6:6 d6:2 a#5:4 g5:4 | a5:3 f5:3 a5:2 c6:4 a5:4 | c#6:8 a5:4 e5:4 |'''
    program(LEAD, b + 4, 'Sax', 100, 60)
    tune(LEAD, b, melody, 116, gate=.95); scoop(LEAD, b, (8, 22, 48, 72, 80, 104, 112)); vibrato(LEAD, b, [(8, 14), (80, 86), (112, 120)], 55)
    tune(ECHO, b + 4, under.split('|', 4)[4], 104, gate=.92)
    pads(PAD, b, names, 60, 88); pump(PAD, b, b + 8, 70)
    bass(b, names, '0.01 ..0. 0.7. .015', 112, low=28, gate=.75)
    hits(ARP, b, names, 'x..o......x..o..', 55, 92, length=1.6)
    riff(ARP2, b, names, '3.43 .4.3 .34. 5.4.', 50, 96, gate=.5)
    hits(HIT, b, names, '......x..x......', 58, 108, length=1); hits(HIT, b + 3, 'D', 'x..x..x...x.x.x.', 57, 112, length=1)
    hits(HIT, b + 7, 'A', '........x.x.x.x.', 57, 112, length=1)
    drums(b, 8, kick='x...x...x.7.x...', snare='....x.......x...', asnare='....x..2.2..x..2', hat='7575757575757575', open='..............6.', conga1='..5..6....5..6..',
          conga2='5......5.5......', cowb='6...6...6...6...')
    note(DRUM, (b + 4) * 16, 1, CRASH, 118); fill(b + 3, 12); fill(b + 7)


def feedback(b=72):
    """Sitar and machines"""
    names = 'Dm Dm F G Dm Dm Bb A'
    program(LEAD, b, 'Sitar', 116, 50); program(ECHO, b, 'Decel Stab', 72, 92); pumping(BASS, b, names, 127)
    program(PAD, b, 'Sho', 58); program(HIT, b, 'Breath', 74, 30); program(ARP, b, 'Koto', 112, 22); program(ARP2, b, 'EchoPan', 62, 106)
    program(FX, b, 'Decel Rise', 104)
    boom(b)
    call = '''d5:2 f5:1 g5:2 f5:1 d5:2 r:8 | r:6 c5:1 d5:1 f5:2 d5:2 c5:2 a4:2 | c5:2 f5:1 a5:2 f5:1 c5:2 r:8 | r:6 b4:1 d5:1 g5:2 a5:2 b5:2 d6:2 |'''
    end = '''d6:2 a5:1 f5:2 a5:1 d6:2 r:8 | r:6 c6:1 a5:1 g5:2 f5:2 d5:2 c5:2 | d5:2 f5:1 a#5:2 f5:1 d6:6 c6:2 a#5:2 | a5:2 c#6:2 e6:2 g6:2 a6:8 |'''
    tune(LEAD, b, call + end, 118, gate=1.1); scoop(LEAD, b, (3, 24, 35, 56, 67, 88, 104, 120), -2, .9)
    tune(ECHO, b, call + end, 88, late=3, gate=.8)
    for k in (50, 57):
        note(PAD, b * 16, 63, k, 78); note(PAD, (b + 4) * 16, 31, k, 84)
    riff(ARP, b, names, '..3.4..5..4.3...', 57, 100); riff(ARP2, b + 4, 'Dm Dm Bb A', '0..3..5..3..5..3', 57, 84)
    for i in range(4):
        note(HIT, (b + i * 2 + 1) * 16, 7, 62 + 5 * (i & 1), 96); bend(HIT, (b + i * 2 + 1) * 16, 5, -7, 0)
    drums(b, 4, kick='x...x...x...x...', clap='....x.......x...', hat='4.2.4.2.4.2.4.2.', open='..8...8...8...8.',
          bongo1='6..6..5.6..6..5.', bongo2='..5..6.5..5..6.5')
    drums(b + 4, 3, kick='x...x...x...x..6', clap='....x.......x...', snare='....x..3....x.23', hat='53.353.353.353.3', open='..7...7...7...7.',
          bongo1='6..6..5.6..6..5.', timb1='......6.......6.')
    drums(b + 7, 1, kick='x...x...x.x.xxxx'); roll(b + 7, 1, 50, 127); riser(b + 6, 2)


def finale(b=80):
    """The title theme a tone higher with everybody, then the way out"""
    names = 'Em C G D Em C Am B'
    # The flute has the tune first, so that the trumpet is something to come back to.
    program(LEAD, b, 'Flute', 122, 72); program(LEAD, b + 4, 'Trumpet', 102, 72); program(LEAD, b + 8, 'Trumpet', 118, 72)
    program(ECHO, b, 'FrHorn', 98, 44); program(PAD, b, 'Strings', 98)
    program(HIT, b, 'Chorale', 96); program(FX, b, 'Hit', 118); program(BASS, b, 'PickBass', 118)
    program(ARP, b, 'Strings3', 94, 22); pumping(ARP2, b, names + ' C D Em G C')
    boom(b); note(FX, b * 16, 5, 52, 127); note(FX, (b + 4) * 16, 5, 52, 122); note(DRUM, (b + 4) * 16, 1, CRASH, 120)
    tune(LEAD, b, THEME, 116, shift=2, gate=.94); tune(ECHO, b, THEME_LOW, 110, shift=-10, gate=.95)
    vibrato(LEAD, b, [(8, 14), (40, 46), (56, 64)], 45)
    pump(PAD, b, b + 12, 65); pads(PAD, b, names, 64, 96); pads(HIT, b + 4, 'Em C Am B', 59, 100)
    riff(ARP, b, names, '0.00 1.10 0.00 2.10', 52, 102, gate=.5)
    bass(b, names, '0.00 0.00 0.01 0.50', 110)
    rock(b, 4); rock(b + 4, 4); drums(b + 4, 4, True, tamb='5.7.5.7.5.7.5.7.')
    # The climax: four bars around C and D that climb to a held E
    b += 8
    last = 'C D Em G'
    program(FX, b, 'BrassSect', 104, 84)
    boom(b); timpani(DRUM, b, 0, 0, 0)
    climb = 'g5:3 a5:3 b5:2 c6:4 e6:4 | f#6:6 e6:2 d6:4 a5:4 | b5:3 d6:3 e6:2 g6:4 e6:4 | d6:4 b5:4 g5:4 b5:4 |'
    low = 'e5:3 e5:3 g5:2 g5:4 c6:4 | d6:6 c6:2 a5:4 f#5:4 | g5:3 b5:3 b5:2 e6:4 b5:4 | b5:4 g5:4 d5:4 g5:4 |'
    tune(LEAD, b, climb, 118, gate=.95); tune(ECHO, b, low, 112, shift=-12, gate=.95);
    pads(PAD, b, last, 64, 100); pads(HIT, b, last, 60, 108); bass(b, last, '0..0 ..0. 0..0 .1.5', 112, gate=1.2)
    riff(ARP, b, last, '0.10 2.10 3.10 2.10', 52, 108, gate=.5); hits(FX, b, last, 'x.....x.....x.x.', 57, 110)
    rock(b, 4); drums(b, 4, True, ride='7...7...7...7...', tamb='5.7.5.7.5.7.5.7.')
    b += 4
    # 'Keep the FIFO full'
    program(FX, b, 'Timpani', 122)
    boom(b); note(FX, b * 16, 6, 36, 127); note(FX, (b + 1) * 16, 5, 38, 120)
    tune(LEAD, b, 'e6:8 d6:4 c6:4 | d6:8 f#6:8 |', 118); tune(ECHO, b, 'g4:8 g4:8 | a4:8 d5:8 |', 112)
    pads(PAD, b, 'C D', 64, 106); pads(HIT, b, 'C D', 60, 112); bass(b, 'C D', '0..0 ..0. 0..0 ..0.', 110, gate=1.4)
    riff(ARP, b, 'C D', '0.10 2.10 3.10 2.10', 52, lambda x: 104 + 10 * (x - b), gate=.5)
    drums(b, 1, kick='x...x...x...x.7.', asnare='....x.......x...', snare='....x.......x...', ride='7.5.7.5.7.5.7.5.')
    drums(b + 1, 1, kick='x.......x.......'); roll(b + 1, 1, 50, 127, stop=1); timpani(FX, b + 1.5, 8, 60, 127, 38)
    b += 2
    program(ARP, b, 'Harp', 124, 40)
    boom(b); note(DRUM, b * 16, 1, KICK, 127); note(FX, b * 16, 10, 40, 127)
    for k in (59, 64, 68, 76):          # E major after all
        note(PAD, b * 16, 28, k, 108)
    for k in (64, 68, 71):
        note(HIT, b * 16, 26, k, 112)
    note(LEAD, b * 16, 20, key('e6'), 118); note(ECHO, b * 16, 24, key('g#4'), 112); note(BASS, b * 16, 20, 28, 118)
    run(ARP, b * 16 + 1, 10, 52, 100, {4, 8, 11}, 118, 88); program(ARP2, b + .7, 'TubeBell', 104); note(ARP2, (b + 1) * 16, 14, 64, 96)
    for p in (PAD, HIT, LEAD, ECHO, BASS):
        swell(p, b + .4, b + 1.8, 127, 0, 24)


# Bars 0, 8, 16, ... as in scenes.c
for part in (intro, title, tunnel, mirror, galaxy, terrain, storm, city, feedback, finale):
    part()

# --- song.h ----------------------------------------------------------------------


def clean(events):
    """Drop a note's end that falls into the next note of the same key."""
    sounding, out = {}, []
    for tick, order, data in sorted(events, key=lambda e: (e[0], e[1])):
        kind, voice = data[0] & 0xf0, (data[0] & 15, data[1])
        if kind == 0x90:
            if sounding.get(voice, 0):
                out.append((tick, [0x80 | voice[0], voice[1], 64]))
            sounding[voice] = sounding.get(voice, 0) + 1
        elif kind == 0x80:
            sounding[voice] -= 1
            if sounding[voice]:
                continue
        out.append((tick, data))
    assert not any(sounding.values())
    return out


stream, now, group = [], 0, []
final = clean(events)
for i, (tick, data) in enumerate(final):
    group += data
    if i + 1 == len(final) or final[i + 1][0] != tick or len(group) > 250:
        step = tick - now
        while step >= 255:
            stream.append(255)
            step -= 255
        stream += [step, len(group)] + group
        now, group = tick, []
stream += [0, 0]


def table(name, data):
    rows = [','.join(map(str, data[i:i + 32])) for i in range(0, len(data), 32)]
    return f'static const unsigned char {name}[{len(data)}] = {{\n' + ',\n'.join(rows) + '};\n'


with open(sys.argv[1], 'w') as f:
    f.write('/* made by tools/song.py */\n' + table('song_setup', [b for m in SETUP for b in m]) + table('song_events', stream))
with open(sys.argv[2], 'w') as f:
    f.write('/* made by tools/song.py: how hard each sixteenth hits, 0 to 9 */\n' + table('beats', beats))
print(f'{len(final)} events, {len(stream)} bytes, set-up {sum(map(len, SETUP))} bytes')
