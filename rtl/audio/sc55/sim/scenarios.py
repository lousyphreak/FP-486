"""MIDI scenarios for the SC-55 and the checks on what it plays.

Frames count stereo output samples. The capture starts after a warm-up that
follows the firmware's GP oversampling write. Nothing renders the whole
SC-55 exactly, so the checks measure onset, pitch, voices and release.
"""

import struct

WARMUP = 16384
RATE = {0: 64000, 1: 66207, 2: 66207}
GM_RESET = (0xf0, 0x7e, 0x7f, 0x09, 0x01, 0xf7)
# Mk II firmware starts with its master tune unset, almost a semitone flat,
# until it gets a reset or this. The reference plays it the same way.
MASTER_TUNE = (0xf0, 0x41, 0x10, 0x42, 0x12, 0x40, 0, 0, 0, 4, 0, 0, 0x3c, 0xf7)
CHORD = range(42, 72)


def nrpn(channel, parameter, value):
    return (0xb0 | channel, 99, 1, 98, parameter, 6, value)


def notes(status, keys, velocity):
    return (status, *(byte for key in keys for byte in (key, velocity)))


# Middle C on its own, for the pitch and release checks.
NOTE = [(500, (0x90, 60, 100)), (4300, (0x80, 60, 64))]

# name: (frames, warm-up, messages as (frame, bytes))
SCENARIOS = {
    # A note, then a variation tone with effects and drums, then more notes
    # and cymbals than there are voices, held by the pedal.
    "tune": (24000, WARMUP, [
        *NOTE,
        (5500, (0xb0, 0, 8)), (5600, (0xc0, 16)), (5700, (0xb0, 91, 127, 93, 127, 10, 35)), (6000, (0xc9, 8)),
        (6200, notes(0x99, (36, 38, 42), 110)), (6400, notes(0x90, (60, 64, 67), 100)),
        (8600, notes(0x80, (60, 64, 67), 64)),
        (9100, (0xb0, 64, 127)), (9500, notes(0x90, CHORD, 90)),
        (11500, notes(0x99, (49, 51, 57), 100)), (13500, notes(0x80, CHORD, 64)), (15500, (0xb0, 64, 0)),
    ]),
    # Mk II and ST firmware takes between 3 and 6 seconds for a GM Reset.
    "gm-reset": (6500, WARMUP + 6 * 66207, [(-6 * 66207, GM_RESET), *NOTE]),
    # Five seconds of slow envelopes. A synth string note, which swells and
    # fades slowly, then a pad note that only the pedal holds.
    "long": (331000, WARMUP, [
        (0, (0xc0, 51)), (0, (0xc1, 89)), (0, (0xb1, 64, 127)),
        (1000, (0x90, 60, 100)), (120000, (0x80, 60, 64)),
        (130000, (0x91, 67, 100)), (150000, (0x81, 67, 64)), (240000, (0xb1, 64, 0)),
    ]),
}


def write_events(path, name, model):
    frames, warmup, messages = SCENARIOS[name]
    if model == 0 and name == "tune":
        # Mk I finishes a GM Reset well within the warm-up.
        messages = [(-6000, GM_RESET), *messages]
    elif model == 1:
        messages = [(-6000, MASTER_TUNE), *messages]
    # One MIDI byte time or more between bytes.
    spacing = 21 if model == 0 else 22
    last = -warmup
    with path.open("w") as out:
        print(frames, warmup, file=out)
        for frame, message in messages:
            for byte in message:
                last = max(last + spacing, frame)
                print(f"{last} {byte:02x}", file=out)


def peak_voices(gp_file):
    """The most voices the firmware enabled at once after its GP probe."""
    mask = most = 0
    probing = True
    for word, in struct.iter_unpack("<I", gp_file.read_bytes()):
        address = word >> 8
        if address < 4:
            shift = 8 * (3 - address)
            mask = (mask & ~(0xff << shift)) | ((word & 0xff) << shift)
            if address == 3:
                # The probe at power-on writes all ones.
                if mask == 0xffffffff:
                    probing = False
                elif not probing:
                    most = max(most, (mask & 0xfffffff).bit_count())
    return most


def pitch(samples, rate):
    """Pitch by autocorrelation around middle C, or 0 without a clear one."""
    mean = sum(samples) / len(samples)
    centered = [sample - mean for sample in samples]

    def correlation(lag):
        return sum(a * b for a, b in zip(centered[lag:], centered)) / (len(centered) - lag)

    lag = max(range(200, 290), key=correlation)
    return rate / lag if correlation(0) >= 64 and correlation(lag) >= 0.5 * correlation(0) else 0.0


def check(name, pcm_file, gp_file, model):
    """Raises RuntimeError if the capture does not sound as it should."""
    def expect(condition, message):
        if not condition:
            raise RuntimeError(f"{name}: {message}")

    pcm = list(struct.iter_unpack("<hh", pcm_file.read_bytes()))
    expect(len(pcm) == SCENARIOS[name][0], f"{len(pcm)} PCM frames")
    idle = pcm[400]
    level = [max(abs(left - idle[0]), abs(right - idle[1])) for left, right in pcm]
    voices = peak_voices(gp_file)
    if name == "long":
        blocks = [max(level[at:at + 2000]) for at in range(0, len(level) - 1999, 2000)]

        def block(frame):
            return blocks[frame // 2000]

        hz = pitch([left for left, _ in pcm[100000:101800]], RATE[model])
        expect(251 < hz < 273, f"held note at {hz:.1f} Hz instead of middle C")
        expect(8 < block(4000) < 0.7 * block(40000), f"no slow attack: {block(4000)}, later {block(40000)}")
        expect(0.02 * block(118000) < block(126000) < 0.9 * block(118000),
               f"no slow release: {block(118000)} to {block(126000)}")
        expect(block(236000) > 100, "the pedal did not hold its note")
        # From the pedal's release on, the level only falls.
        fade = blocks[250000 // 2000:]
        expect(all(later <= 1.25 * earlier + 8 for earlier, later in zip(fade, fade[1:])), f"uneven fade: {fade}")
        expect(fade[-1] < 0.05 * block(236000) + 8, f"still at {fade[-1]} at the end")
        return (f"middle C at {hz:.1f} Hz, attack {block(4000)} to {block(40000)}, "
                f"pedal {block(236000)}, end {fade[-1]}")

    onset = next((at for at, value in enumerate(level) if at > 400 and value > 8), None)
    expect(onset is not None and 500 <= onset < 2000, f"first sound at frame {onset}")
    hz = pitch([left for left, _ in pcm[1800:3600]], RATE[model])
    expect(251 < hz < 273, f"held note at {hz:.1f} Hz instead of middle C")
    expect(max(level[5000:5400]) < max(level[1800:3600]), "the note did not decay after note-off")
    if name == "tune":
        least = 28 if model else 24
        expect(voices >= least, f"only {voices} voices, expected {least}")
        apart = max(abs(left - right) for left, right in pcm[6400:9000])
        expect(apart >= 64, f"pan and effects gave {apart} between left and right")
        # The firmware is busy with the chord until about frame 18500.
        loudest, end = max(level[13000:20000]), max(level[23000:])
        expect(end < 0.6 * loudest, f"the chord did not decay after the pedal: {loudest} to {end}")
    return f"onset {onset}, middle C at {hz:.1f} Hz, peak {max(level)}, {voices} voices"


def write_gp_song(path):
    """A standard MIDI file for the GP replay, dense enough for the voice
    modes, the filter with resonance, slow envelopes and both effects."""
    events = [(0, message) for message in (
        (0xc0, 48), (0xb0, 91, 127, 93, 127, 10, 30), nrpn(0, 0x63, 0x72), nrpn(0, 0x66, 0x72),
        nrpn(1, 0x20, 0x40), nrpn(1, 0x21, 0x72), (0xc1, 81), (0xb1, 91, 60, 1, 100))]
    events += [(20, notes(0x90, (48, 55, 60, 64), 100)), (100, notes(0x91, (36, 43, 72), 110))]
    events += [(150 + 40 * index, (0x99, key, 120)) for index, key in enumerate((36, 38, 42, 46, 49, 51, 39, 56))]
    events += [(500 + 3 * index, (0x90 if index & 1 else 0x92, 40 + 2 * index, 90)) for index in range(20)]
    events += [(900, (0xb1, 74, 20)), (900, (0xe1, 0, 90))]
    events += [(1000, (0xb0 | channel, 123, 0)) for channel in range(3)]
    events += [(1800, (0xb0, 7, 100))]

    def variable(value):
        out = [value & 0x7f]
        while value := value >> 7:
            out.append(0x80 | value & 0x7f)
        return bytes(reversed(out))

    # One tick is 1 ms.
    track = bytearray(b"\0\xff\x51\x03\x0f\x42\x40")
    now = 0
    for time, message in events:
        track += variable(time - now)
        now = time
        # Running status is legal in a file only with a delta time per event.
        for at in range(1, len(message), 2 if message[0] >> 4 != 0xc else 1):
            pair = message[at:at + (2 if message[0] >> 4 != 0xc else 1)]
            track += (b"\0" if at > 1 else b"") + bytes((message[0], *pair))
    track += b"\0\xff\x2f\0"
    path.write_bytes(b"MThd" + struct.pack(">IHHH", 6, 0, 1, 1000) + b"MTrk" + struct.pack(">I", len(track)) + track)
