#!/usr/bin/env python3
"""Lockstep co-simulation of the 8098 RTL against Nuked-MT32's MAME CPU.

For every model and scenario of scenarios.py, the co-simulation runs the board
code with the Verilated CPU and compares its trace, record by record, with the
hooked reference: every bus transfer (time, address, data, direction), every
instruction (time, address, PSW), every interrupt entry, every clock() call
with the CPU time the board sees between calls, every EXTINT change and every
MIDI byte delivered. The PCM it renders must equal an unmodified reference
render. Selected runs repeat with pseudo-random bus wait states.

Nuked-MT32 reads the LA32's ram2 before initializing it. The unmodified render
runs with a malloc probe that records what the heap held there, and both the
tracer and the co-simulation start their LA32 from that record.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import scenarios  # noqa: E402

WAIT_CASES = {"boot", "note"}
WAIT_SEED = 12345


def golden(args, model, roms, name, events):
    """Unmodified reference render, and the same render with the ram2 probe."""
    plain = args.build / f"{model}-{name}.golden.pcm"
    probed = args.build / f"{model}-{name}.probed.pcm"
    ram2 = args.build / f"{model}-{name}.ram2"
    subprocess.run([args.reference, model, *roms, events, plain], check=True)
    env = dict(os.environ, LD_PRELOAD=str(args.probe.resolve()), CPU_RAM2_DUMP=str(ram2))
    subprocess.run([args.reference, model, *roms, events, probed], check=True, env=env)
    if plain.read_bytes() != probed.read_bytes():
        raise RuntimeError(f"{model} {name}: the ram2 probe changed the reference render")
    return ram2


def run_case(args, model, roms, name, wait):
    frames, models, messages = scenarios.SCENARIOS[name]
    tag = f"{model}-{name}" + ("-wait" if wait else "")
    events = args.build / f"{tag}.midi"
    scenarios.write_events(events, frames, messages)
    ram2 = args.build / f"{model}-{name}.ram2"
    if not wait:
        ram2 = golden(args, model, roms, name, events)
    output = args.build / f"{tag}.pcm"
    command = [args.cosim, model, *roms, events, output, "--compare", args.tracer, "--la32-ram2", ram2]
    if wait:
        command += ["--wait", str(WAIT_SEED)]
    result = subprocess.run(command, capture_output=True, text=True)
    log = (result.stdout + result.stderr).strip()
    (args.build / f"{tag}.log").write_text(log + "\n")
    if result.returncode != 0:
        return tag, False, log
    return tag, True, log


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cosim", type=Path, required=True)
    parser.add_argument("--tracer", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--probe", type=Path, required=True)
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    parser.add_argument("--case", action="append")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)

    jobs = []
    for model, *roms in args.rom:
        for name in args.case or scenarios.SCENARIOS:
            if model in scenarios.SCENARIOS[name][1]:
                jobs.append((model, roms, name, False))
                if name in WAIT_CASES:
                    jobs.append((model, roms, name, True))
    # Golden renders of the unmodified reference come from the no-wait runs.
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = list(pool.map(lambda job: run_case(args, *job), [j for j in jobs if not j[3]]))
        results += list(pool.map(lambda job: run_case(args, *job), [j for j in jobs if j[3]]))

    failed = 0
    for tag, ok, log in results:
        model, name = tag.split("-")[:2]
        pcm_ok = ok and (args.build / f"{tag}.pcm").read_bytes() == \
            (args.build / f"{model}-{name}.golden.pcm").read_bytes()
        lines = log.splitlines()
        if ok and pcm_ok:
            match = next((l for l in lines if l.startswith("match:")), "")
            step = next((l for l in lines if l.startswith("steps")), "")
            print(f"{tag:22s} {match[7:]}; {step}")
        else:
            failed += 1
            reason = "PCM differs from the reference" if ok else "\n    ".join(lines[-40:])
            print(f"{tag:22s} FAILED: {reason}")
    print(f"{'FAILED' if failed else 'PASSED'}: {len(results) - failed} of {len(results)} runs match")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
