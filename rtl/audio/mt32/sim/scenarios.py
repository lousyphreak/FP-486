"""MIDI scenarios for the MT-32 family.

Frames count 32 kHz output samples after a warm-up in which the firmware
starts. Bytes within a message are spaced by one MIDI byte time or more.
"""

SAMPLE_RATE = 32000
WARMUP = 24000      # the slowest firmware, CM-32L, takes MIDI after 0.7 s
BYTE_SPACING = 11   # 320 us per byte at 31,250 baud is 10.24 frames


def sysex(address, data):
    """A Roland DT1 message to the MT-32 (device 10h, model 16h)."""
    body = list(address) + list(data)
    checksum = (128 - sum(body) % 128) % 128
    return (0xf0, 0x41, 0x10, 0x16, 0x12, *body, checksum, 0xf7)


def chords(status, velocity):
    """Four notes on each of parts 1 to 8, which takes all 32 partials."""
    return [(status + part, *(byte for note in (48, 52, 55, 60) for byte in (note + 3 * part, velocity)))
            for part in range(8)]


# name: (frames, messages as (frame, bytes))
SCENARIOS = {
    # Reverb, single notes, drums, the CM-32L's sound effects from the upper
    # half of its PCM ROM, all 32 partials, and the reverb tail.
    "tune": (20000, [
        (0, sysex((0x10, 0x00, 0x01), (2, 7, 7))), (0, (0xc2, 24)),
        (600, (0x91, 60, 100)), (1800, (0x92, 72, 120)), (3600, (0x82, 72, 64)),
        (4000, (0x99, 36, 110, 38, 100, 42, 90, 49, 110)), (4400, (0x99, 90, 127, 96, 127)),
        (6000, (0x81, 60, 64)),
        *[(7000, message) for message in chords(0x91, 100)],
        *[(14000, message) for message in chords(0x81, 0)],
    ]),
    # Eight seconds of slow envelopes: pads held for two seconds or longer,
    # one of them on the sustain pedal, and their release.
    "long": (8 * SAMPLE_RATE, [
        (0, (0xc1, 36)), (0, (0xc2, 41)), (0, (0xc3, 50)), (0, (0xb2, 64, 127)),
        (500, (0x91, 48, 90, 55, 90)), (1000, (0x92, 64, 100)), (1500, (0x93, 43, 110, 59, 70)),
        (20000, (0x82, 64, 64)), (70000, (0x81, 48, 64)), (110000, (0x83, 43, 64, 59, 64)),
        (150000, (0xb2, 64, 0)), (170000, (0x81, 55, 64)),
    ]),
}


def write_events(path, frames, messages):
    last = -WARMUP
    with path.open("w") as out:
        print(frames, WARMUP, file=out)
        for frame, message in messages:
            for byte in message:
                last = max(last + BYTE_SPACING, frame)
                print(f"{last} {byte:02x}", file=out)
