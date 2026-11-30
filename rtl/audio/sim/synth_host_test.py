#!/usr/bin/env python3
"""Run the synth host testbench on both synth families.

SC-55 runs use the core's validation scenarios and playback checks. MT-32
family runs use the scenarios in rtl/audio/mt32/sim/scenarios.py and must
match the Nuked-MT32 reference renderer byte for byte.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

AUDIO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(AUDIO / "sc55" / "sim"))
sys.path.insert(0, str(AUDIO / "mt32" / "sim"))
sys.path.insert(0, str(AUDIO.parent.parent / "tools"))
from roms import pack  # noqa: E402
from validate import SCENARIOS, playback, scenario_fixture  # noqa: E402
import scenarios as la32_scenarios  # noqa: E402
from synth_pack import LA32_MODELS, pack_la32  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("--rom", type=Path, action="append", default=[], help="SC-55 ROM directory")
    parser.add_argument("--la32", nargs=4, action="append", default=[], metavar=("MODEL", "CONTROL", "PCM", "REVERB"))
    parser.add_argument("--reference", type=Path, help="Nuked-MT32 reference renderer")
    parser.add_argument("--case", action="append")
    parser.add_argument("--la32-case", action="append")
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
                jobs.append(("sc55", rom_dir.name, case, latency, image, events, model, None))
    for name, control, pcm, reverb in args.la32:
        image = args.build / f"{name}.pack"
        model = pack_la32(name, control, pcm, reverb, image)
        board = {LA32_MODELS["mt32"][0]: "mt32", LA32_MODELS["mt32old"][0]: "mt32old"}.get(model, "cm32l")
        for case in args.la32_case or ["note", "polyphony", "reverb"]:
            frames, models, messages = la32_scenarios.SCENARIOS[case]
            if board not in models:
                continue
            events = args.build / f"{name}-{case}.midi"
            la32_scenarios.write_events(events, frames, messages)
            expected = args.build / f"{name}-{case}.reference.pcm"
            subprocess.run([args.reference, board, control, pcm, reverb, events, expected], check=True)
            for latency in args.latency or ["typ"]:
                jobs.append(("la32", name, case, latency, image, events, model, expected))

    def run(job):
        family, name, case, latency, image, events, model, expected = job
        prefix = args.build / f"{name}-{case}-{latency}"
        # The release names contain dots, so append the suffix.
        pcm, gp = Path(f"{prefix}.pcm"), Path(f"{prefix}.gp")
        result = subprocess.run([args.binary, image, events, pcm, gp, str(model), latency],
                                capture_output=True, text=True)
        label = f"{name} {case}, {latency} DDR3 latency"
        if result.returncode:
            return False, f"{label}: FAILED\n{result.stdout}{result.stderr}"
        if family == "la32":
            if pcm.read_bytes() != expected.read_bytes():
                return False, f"{label}: FAILED, output differs from the reference\n{result.stdout}"
            return True, f"{label}:\n{result.stdout}  matches the reference byte for byte"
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
