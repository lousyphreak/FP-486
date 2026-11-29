#!/usr/bin/env python3
"""Run the SC-55 host testbench on validation scenarios and check playback."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "sc55" / "sim"))
from roms import pack  # noqa: E402
from validate import SCENARIOS, playback, scenario_fixture  # noqa: E402


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("--rom", type=Path, action="append", required=True)
    parser.add_argument("--case", action="append")
    parser.add_argument("--latency", action="append")
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)
    jobs = []
    for rom_dir in args.rom:
        image = args.build / f"{rom_dir.name}.pack"
        model = pack(rom_dir, image)
        for case in args.case or ["gm-note", "polyphony"]:
            events = args.build / f"{rom_dir.name}-{case}.midi"
            scenario_fixture(case, model, events)
            for latency in args.latency or ["typ"]:
                jobs.append((rom_dir.name, case, latency, image, events, model))

    def run(job):
        name, case, latency, image, events, model = job
        prefix = args.build / f"{name}-{case}-{latency}"
        # The release names contain dots, so append the suffix.
        pcm, gp = Path(f"{prefix}.pcm"), Path(f"{prefix}.gp")
        result = subprocess.run([args.binary, image, events, pcm, gp, str(model), latency],
                                capture_output=True, text=True)
        label = f"{name} {case}, {latency} DDR3 latency"
        if result.returncode:
            return False, f"{label}: FAILED\n{result.stdout}{result.stderr}"
        frames, note_on = SCENARIOS[case][0], SCENARIOS[case][1]
        try:
            summary = playback(case, pcm, gp, frames, note_on, model)
        except RuntimeError as error:
            return False, f"{label}: FAILED\n{result.stdout}  {error}"
        return True, f"{label}:\n{result.stdout}  {summary}"

    with ThreadPoolExecutor(max_workers=len(jobs)) as workers:
        results = list(workers.map(run, jobs))
    for _, text in results:
        print(text)
    failed = sum(not ok for ok, _ in results)
    print(f"{'FAILED' if failed else 'PASSED'}: {failed} of {len(results)} runs failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
