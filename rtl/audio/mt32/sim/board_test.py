#!/usr/bin/env python3
"""Compare the MT-32 board module with the reference renderer, byte for byte."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

from scenarios import SCENARIOS, write_events


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("board", type=Path)
    parser.add_argument("reference", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("--rom", nargs=4, action="append", metavar=("MODEL", "CONTROL", "PCM", "REVERB"),
                        required=True)
    parser.add_argument("--latency", action="append")
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)
    jobs = []
    for model, control, pcm, reverb in args.rom:
        for name, (frames, models, messages) in SCENARIOS.items():
            if model not in models:
                continue
            events = args.build / f"{name}.midi"
            write_events(events, frames, messages)
            for latency in args.latency or ["fast", "slow"]:
                jobs.append((model, control, pcm, reverb, name, events, latency))

    def run(job):
        model, control, pcm, reverb, name, events, latency = job
        expected = args.build / f"{model}-{name}.reference.pcm"
        actual = args.build / f"{model}-{name}-{latency}.pcm"
        subprocess.run([args.reference, model, control, pcm, reverb, events, expected], check=True)
        result = subprocess.run([args.board, model, control, pcm, reverb, events, actual, latency],
                                capture_output=True, text=True)
        label = f"{model} {name}, {latency} ROM latency"
        if result.returncode:
            return False, f"{label}: FAILED\n{result.stdout}{result.stderr}"
        if expected.read_bytes() != actual.read_bytes():
            ref, dut = expected.read_bytes(), actual.read_bytes()
            first = next((i for i, (a, b) in enumerate(zip(ref, dut)) if a != b), min(len(ref), len(dut)))
            return False, f"{label}: FAILED, first difference at sample {first // 4} ({len(dut) // 4} of {len(ref) // 4})"
        return True, f"{label}: match, {result.stdout.strip()}"

    with ThreadPoolExecutor(max_workers=len(jobs)) as workers:
        results = list(workers.map(run, jobs))
    for _, text in results:
        print(text)
    failed = sum(not ok for ok, _ in results)
    print(f"{'FAILED' if failed else 'PASSED'}: {failed} of {len(results)} runs differ")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
