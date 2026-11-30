#!/usr/bin/env python3
"""Record reference traces of the MIDI scenarios and replay them on the RTL.

record: runs every scenario of sim/scenarios.py on each ROM set through the
    trace recorder (the reference with sim/la32_trace.patch) and checks that
    its output equals the unmodified reference's.
The fuzz cases replay a scenario with random register writes added
(LA32_FUZZ in sim/la32_trace.h), reaching LA32 modes and PCM addresses that
the firmware never uses, or with a full-scale reverb input
(LA32_FUZZ_REVERB, reverb replay only), reaching the reverb saturation. The
random-reverb case runs the reverb scenario with a random reverb program ROM.
Their output is not compared with the plain reference.
replay: replays each trace on la32_sound (PCM latency and the time between
    steps randomized; the polyphony scenarios also at fixed PCM latencies of
    0 and 200 clocks and with 30 idle clocks between steps, as on the
    board, where the chips compute each partial ahead) and on
    the reverb chip alone, with the ROM from the load port and from
    $readmemh.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
import random
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from scenarios import SCENARIOS, write_events  # noqa: E402


# name: (scenario, fuzz variable, seed)
FUZZ = {"fuzz-polyphony": ("polyphony", "LA32_FUZZ", 1), "fuzz-drums": ("drums", "LA32_FUZZ", 2),
        "fuzz-reverb": ("reverb", "LA32_FUZZ_REVERB", 3), "random-reverb": ("reverb", None, None)}


def random_reverb_rom(build):
    """Random program words; in half of the step pairs of a partial the second
    step uses the first one's delay-memory address."""
    path = build / "traces" / "random-reverb.rom"
    if not path.exists():
        rng = random.Random(4)
        data = bytearray(rng.randbytes(0x8000))
        for word in range(0, 0x2000, 2):
            if rng.random() < 0.5:
                a, b = 4 * word, 4 * word + 4
                data[b] = data[a]
                data[b + 2] = (data[b + 2] & 0xc0) | (data[a + 2] & 0x3f)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(bytes(data))
    return str(path)


def cases(args):
    """(model, control, pcm, reverb, name, scenario, fuzz seed)"""
    for model, control, pcm, reverb in args.rom:
        for name in args.case or [*SCENARIOS, *FUZZ]:
            scenario, variable, seed = FUZZ.get(name, (name, None, None))
            frames, models, messages = SCENARIOS[scenario]
            if model in models:
                rom = random_reverb_rom(args.build) if name == "random-reverb" else reverb
                yield model, control, pcm, rom, name, scenario, (variable, seed)


def record(args):
    traces = args.build / "traces"
    traces.mkdir(parents=True, exist_ok=True)

    def run(case):
        model, control, pcm, reverb, name, scenario, (variable, seed) = case
        frames, models, messages = SCENARIOS[scenario]
        events = traces / f"{model}-{name}.midi"
        write_events(events, frames, messages)
        trace = traces / f"{model}-{name}.trace"
        traced, plain = traces / f"{model}-{name}.pcm", traces / f"{model}-{name}-reference.pcm"
        env = dict(os.environ, LA32_TRACE=str(trace), LA32_TRACE_DEBUG="1")
        if variable:
            env[variable] = str(seed)
        subprocess.run([args.recorder, model, control, pcm, reverb, events, traced], check=True, env=env)
        if variable:
            return f"{model} {name}: trace recorded with {variable}={seed}", True
        subprocess.run([args.reference, model, control, pcm, reverb, events, plain], check=True)
        same = traced.read_bytes() == plain.read_bytes()
        plain.unlink()
        return f"{model} {name}: {'trace recorded' if same else 'FAILED: traced output differs'}", same

    with ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
        results = list(pool.map(run, cases(args)))
    for line, _ in results:
        print(line)
    return 0 if all(ok for _, ok in results) else 1


def replay(args):
    traces = args.build / "traces"
    sound = args.build / "sound" / "Vla32_tb"
    reverb_port = args.build / "reverb" / "Vmt32_reverb"
    reverb_hex = args.build / "reverb-hex" / "Vmt32_reverb"
    jobs = []
    for model, control, pcm, reverb, name, _, (variable, _) in cases(args):
        trace = traces / f"{model}-{name}.trace"
        hexdir = args.build / "reverb-hex" / f"{model}-{name}"
        hexdir.mkdir(parents=True, exist_ok=True)
        data = Path(reverb).read_bytes()
        (hexdir / "reverb.hex").write_text("".join(
            f"{int.from_bytes(data[k:k + 4], 'little'):08x}\n" for k in range(0, len(data), 4)))
        runs = [] if variable == "LA32_FUZZ_REVERB" else [("random", None)]
        if name in ("polyphony", "fuzz-polyphony"):
            runs += [("0", None), ("200", None), ("0", "30"), ("random", "30")]
        for latency, idle in runs:
            label = f"PCM latency {latency}" + (f", {idle} idle clocks" if idle else "")
            jobs.append((f"{model} {name} la32_sound, {label}",
                         [sound, trace, pcm, reverb, "--seed", str(args.seed), "--latency", latency,
                          *(["--idle", idle] if idle else []), *(["--gen1", "1"] if model == "mt32old" else [])],
                         None))
        jobs.append((f"{model} {name} reverb, ROM load port", [reverb_port, trace, reverb], None))
        jobs.append((f"{model} {name} reverb, ROM_INIT", [reverb_hex, trace.resolve()], hexdir))

    def run(job):
        label, command, cwd = job
        result = subprocess.run([str(c) for c in command], capture_output=True, text=True, cwd=cwd)
        output = (result.stdout + result.stderr).strip()
        return f"{label}: {output}", result.returncode == 0 and output.startswith("PASS")

    with ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
        results = list(pool.map(run, jobs))
    failed = 0
    for line, ok in results:
        print(line)
        failed += not ok
    print(f"{'FAILED' if failed else 'PASSED'}: {failed} of {len(results)} replays failed")
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["record", "replay"])
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--recorder", type=Path)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    parser.add_argument("--case", action="append")
    args = parser.parse_args()
    args.build = args.build.resolve()
    return record(args) if args.action == "record" else replay(args)


if __name__ == "__main__":
    sys.exit(main())
