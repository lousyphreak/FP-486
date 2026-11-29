#!/usr/bin/env python3
"""Run the SC-55 RTL with identical MIDI at two ROM latencies."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import struct
from pathlib import Path
import subprocess

from roms import pack

# Events use output frame numbers on the native PCM stream, with MIDI wire
# spacing within a message. The MCU itself still receives bytes via its UART.
MIDI_SPACING = 21
GP4_RESET_SETTLE = 6 * 66207
GS_RESET = (0xf0, 0x41, 0x10, 0x42, 0x12, 0x40, 0, 0x7f, 0, 0x41, 0xf7)
GM_RESET = (0xf0, 0x7e, 0x7f, 0x09, 0x01, 0xf7)


# name: (frames, note-on frame, messages, ROM wait clocks)
SCENARIOS = {
    "boot": (1024, 0, [], 3),
    "gm-note": (17000, 7500, [
        (2000, GM_RESET), (7000, (0xc0, 0)), (7500, (0x90, 60, 100)),
        (11300, (0x80, 60, 64)),
    ], 5),
    "gs-banks-effects": (20000, 8300, [
        (2000, GS_RESET), (7100, (0xb0, 0, 63)), (7600, (0xc0, 16)),
        (7900, (0xb0, 91, 127, 93, 127, 10, 35)),
        (8300, (0x90, 60, 100, 64, 90, 67, 110)),
        (9000, (0xc9, 8)), (9400, (0x99, 36, 110, 38, 90, 42, 85)),
        (11400, (0x89, 36, 64, 38, 64, 42, 64)),
        (12000, (0x80, 60, 64, 64, 64, 67, 64)),
    ], 3),
    "polyphony": (20000, 8000, [
        (2000, GS_RESET), (7000, (0xc0, 48)), (7600, (0xb0, 64, 127)),
        (8000, (0x90, *[byte for note in range(42, 72) for byte in (note, 90)])),
        (12000, (0x80, *[byte for note in range(42, 72) for byte in (note, 64)])),
        (14900, (0xb0, 64, 0)),
    ], 7),
}


def fixture(path, frames, warmup, messages, spacing):
    last = -warmup
    with path.open("w") as out:
        print(frames, warmup, file=out)
        for frame, message in messages:
            for byte in message:
                tick = max(last + spacing, frame)
                print(f"{tick} {byte:02x}", file=out)
                last = tick


def scenario_fixture(name, model_id, path):
    """Write the MIDI input for a scenario on the given hardware model."""
    frames, _, messages, _ = SCENARIOS[name]
    warmup = 16384 if messages else 0
    if model_id and messages:
        reset_frame, reset = messages[0]
        # Give the original firmware time to complete the MIDI reset.
        warmup += GP4_RESET_SETTLE
        messages = [(reset_frame - GP4_RESET_SETTLE, reset), *messages[1:]]
    fixture(path, frames, warmup, messages, MIDI_SPACING + (model_id != 0))


def compare(expected, actual, label):
    ref = expected.read_bytes()
    dut = actual.read_bytes()
    if ref == dut:
        return len(ref) // 4
    for pos, (left, right) in enumerate(zip(ref, dut)):
        if left != right:
            index = pos // 4
            start = index * 4
            raise RuntimeError(f"{label} word {index}: expected {ref[start:start + 4].hex()}, "
                               f"got {dut[start:start + 4].hex()}")
    raise RuntimeError(f"{label}: expected {len(ref) // 4} words, got {len(dut) // 4}")


def playback(name, pcm_file, gp_file, frames, note_on, model):
    pcm = list(struct.iter_unpack("<hh", pcm_file.read_bytes()))
    writes = [word for word, in struct.iter_unpack("<I", gp_file.read_bytes())]
    if len(pcm) != frames:
        raise RuntimeError(f"{name}: expected {frames} PCM frames, got {len(pcm)}")
    idle = pcm[note_on - 1] if note_on else pcm[-1]
    signal = [max(abs(left - idle[0]), abs(right - idle[1])) for left, right in pcm]
    if not note_on:
        expected_idle = (0, 0) if model == 1 else (512, 512)
        if idle != expected_idle or any(signal[1:]):
            raise RuntimeError(f"{name}: expected steady idle PCM after the first frame")
        return f"{len(writes)} GP writes, first PCM {pcm[0]}, steady PCM {idle}"

    result = f"{len(writes)} GP writes, peak {max(signal[note_on:])} above idle"
    active = next((index for index, level in enumerate(signal) if level > 8), None)
    voice_mask = 0
    voices = 0
    initializing = True
    for word in writes:
        address = word >> 8
        if address < 4:
            shift = 8 * (3 - address)
            voice_mask = (voice_mask & ~(0xff << shift)) | ((word & 0xff) << shift)
            if address == 3:
                # The firmware writes all ones during its power-on GP probe.
                if voice_mask == 0xffffffff:
                    initializing = False
                elif not initializing:
                    voices = max(voices, (voice_mask & 0xfffffff).bit_count())
    # Bank 63 / program 16 falls back to a melodic tone on Mk I only.
    minimum = {"gm-note": 1, "gs-banks-effects": 3 if model else 6,
               "polyphony": 28 if model else 24}[name]
    if active is None or active < note_on or voices < minimum:
        raise RuntimeError(f"{name}: first active frame {active}, peak GP voice mask {voices}")
    result += f", onset frame {active}, peak GP voice enables {voices}"
    if name == "gs-banks-effects" and max(abs(left - right) for left, right in pcm) < 64:
        raise RuntimeError("gs-banks-effects: expected stereo output after pan and effect sends")

    if name == "gm-note":
        held_note = [left for left, _ in pcm[8800:10600]]
        mean = sum(held_note) / len(held_note)
        centered = [sample - mean for sample in held_note]

        def correlation(lag):
            return sum(a * b for a, b in zip(centered[lag:], centered)) / (len(centered) - lag)

        lag = max(range(200, 290), key=correlation)
        pitch = (64000 if model == 0 else 66207) / lag
        if correlation(0) < 64 or not 251 < pitch < 273 or correlation(lag) < 0.5 * correlation(0):
            raise RuntimeError(f"gm-note: expected middle C before note-off, measured {pitch:.1f} Hz")
        if max(signal[-512:]) >= max(signal[8800:10600]):
            raise RuntimeError("gm-note: expected the note to decay after note-off")
        result += f", middle C {pitch:.1f} Hz"
    return result


def validate(rom_dir, build, selected, reference):
    build = build.resolve()
    rom = build / "sc55.rom.pack"
    model_id = pack(rom_dir, rom)
    def run(name):
        frames, note_on, messages, waits = SCENARIOS[name]
        prefix = build / name
        events = prefix.with_suffix(".midi")
        ref_pcm = prefix.with_suffix(".zero.pcm")
        ref_gp = prefix.with_suffix(".zero.gp")
        dut_pcm = prefix.with_suffix(".rtl.pcm")
        dut_gp = prefix.with_suffix(".rtl.gp")
        scenario_fixture(name, model_id, events)
        model = build / "sim/Vsc55"
        with ThreadPoolExecutor(max_workers=2) as workers:
            baseline = workers.submit(subprocess.check_output, [model, rom, events, ref_pcm, ref_gp, "0", str(model_id)],
                                      cwd=build, text=True)
            stalled = workers.submit(subprocess.check_output, [model, rom, events, dut_pcm, dut_gp, str(waits), str(model_id)],
                                     cwd=build, text=True)
            zero_details, wait_details = baseline.result().strip(), stalled.result().strip()
        zero_audio = playback(name, ref_pcm, ref_gp, frames, note_on, model_id)
        wait_audio = playback(name, dut_pcm, dut_gp, frames, note_on, model_id)
        details = (f"  no wait: {zero_details}\n    {zero_audio}\n"
                   f"  {waits} ROM wait clocks: {wait_details}\n    {wait_audio}")
        if not messages:
            compare(ref_pcm, dut_pcm, "PCM")
            compare(ref_gp, dut_gp, "GP writes")
            details += "\n  exact boot match across ROM latencies"
        else:
            pair = zip(struct.iter_unpack("<I", ref_pcm.read_bytes()),
                       struct.iter_unpack("<I", dut_pcm.read_bytes()))
            difference = next((i for i, (a, b) in enumerate(pair) if a != b), None)
            details += ("\n  exact PCM match across ROM latencies" if difference is None else
                        f"\n  first PCM difference across ROM latencies at frame {difference}")
        if reference:
            compare(reference / f"{name}.pcm", ref_pcm, "reference PCM")
            compare(reference / f"{name}.gp", ref_gp, "reference GP writes")
            details += "\n  exact match against external capture at zero wait"
        return f"{name}\n{details}"

    with ThreadPoolExecutor(max_workers=4) as workers:
        for result in workers.map(run, selected or SCENARIOS):
            print(result, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rom_dir", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("case", nargs="*")
    parser.add_argument("--reference", type=Path, help="directory of externally captured PCM and GP traces")
    args = parser.parse_args()
    validate(args.rom_dir, args.build, args.case, args.reference)
