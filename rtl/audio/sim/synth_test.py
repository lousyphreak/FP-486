#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Tests of the SC-55 and MT-32 cores and their host (make synth-test).

All tests are independent jobs that share one pool of workers, the longest
first. The MT-32 family has an exact reference, Nuked-MT32, for its CPU, its
sound chips and the whole device. The SC-55's GP has one in Nuked-SC55. The
whole SC-55 is checked for onset, pitch, voices and release instead.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
import threading
import time

AUDIO = Path(__file__).resolve().parent.parent
SC55 = AUDIO / "sc55"
MT32 = AUDIO / "mt32"


def load(name, path):
    """Both synths have a scenarios.py, so import them under other names."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sys.path.insert(0, str(AUDIO.parent.parent / "tools"))
from synth_pack import pack, pack_la32  # noqa: E402
sc55 = load("sc55_scenarios", SC55 / "sim" / "scenarios.py")
mt32 = load("mt32_scenarios", MT32 / "sim" / "scenarios.py")


class Failed(Exception):
    pass


def run(command, **options):
    result = subprocess.run([str(part) for part in command], capture_output=True, text=True, **options)
    output = (result.stdout + result.stderr).strip()
    if result.returncode:
        raise Failed("\n".join(output.splitlines()[-40:]) or f"{command[0]} returned {result.returncode}")
    return output


def same(actual, expected, what):
    a, b = actual.read_bytes(), expected.read_bytes()
    if a != b:
        at = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
        raise Failed(f"{what} differs at sample {at // 4} of {len(b) // 4}")


class Suite:
    def __init__(self, args):
        self.build = args.build.resolve()
        self.build.mkdir(parents=True, exist_ok=True)
        self.host = args.host.resolve()
        self.references = {}
        self.lock = threading.Lock()
        self.jobs = []      # (weight, name, function)
        for directory in args.sc55:
            self.add_sc55(directory)
        self.mt32 = {model: roms for model, *roms in args.mt32}
        for model in self.mt32:
            self.add_mt32(model)
        self.add_switch(args.sc55)

    def add(self, weight, name, function, *arguments):
        """The weight is about the run time in seconds."""
        self.jobs.append((weight, name, lambda: function(self.build / name.replace(" ", "-"), *arguments)))

    # SC-55

    def sc55_image(self, directory):
        path = self.build / f"{directory.name}.pack"
        return path, self.once(path, lambda: pack(directory, path))

    def add_sc55(self, directory):
        image, model = self.sc55_image(directory)
        name = directory.name
        if model == 0:
            self.add(45, f"{name} tune", self.sc55_host, image, model)
            self.add(35, f"{name} gp replay", self.gp_replay, directory, image, model)
        elif model == 1:
            self.add(110, f"{name} long", self.sc55_core, "long", image, model)
            self.add(35, f"{name} gp replay", self.gp_replay, directory, image, model)
            self.add(10, "sc55 shared ram", self.simple, SC55 / ".build/sub-ram/Vsub_ram_tb")
            self.add(10, "sc55 gp4 filter", self.simple, SC55 / ".build/gp4-filter/Vsc55_gp_tb", 10000)
        else:
            # The same hardware as Mk II with other ROMs.
            self.add(150, f"{name} gm-reset", self.sc55_core, "gm-reset", image, model)

    def sc55_check(self, name, prefix, model):
        try:
            return sc55.check(name, prefix.with_name(prefix.name + ".pcm"), prefix.with_name(prefix.name + ".gp"), model)
        except RuntimeError as error:
            raise Failed(str(error)) from error

    def sc55_host(self, prefix, image, model):
        sc55.write_events(Path(f"{prefix}.midi"), "tune", model)
        run([self.host, image, f"{prefix}.midi", f"{prefix}.pcm", f"{prefix}.gp", model])
        return self.sc55_check("tune", prefix, model)

    def sc55_core(self, prefix, scenario, image, model):
        sc55.write_events(Path(f"{prefix}.midi"), scenario, model)
        run([SC55 / ".build/core/Vsc55", image, f"{prefix}.midi", f"{prefix}.pcm", f"{prefix}.gp", 5, model])
        return self.sc55_check(scenario, prefix, model)

    def gp_replay(self, prefix, directory, image, model):
        song, trace = Path(f"{prefix}.mid"), Path(f"{prefix}.trace")
        sc55.write_gp_song(song)
        with open(f"{prefix}.reference.pcm", "wb") as out:
            subprocess.run([SC55 / ".build/nuked-sc55/build/nuked-sc55-render", "--quiet", "--stdout", song,
                            "-d", directory, "--romset", directory.name, "--reset", "none"], stdout=out, check=True,
                           env=dict(os.environ, SC55_REFERENCE_TRACE=str(trace)))
        samples = list(struct.iter_unpack("<hh", Path(f"{prefix}.reference.pcm").read_bytes()))
        if max(abs(left) for left, _ in samples) < 2000:
            raise Failed("the reference played nothing")
        output = run([SC55 / ".build/gp/Vsc55_gp_tb", image, trace, f"{prefix}.pcm", 0, model, 20])
        trace.unlink()
        return output

    def simple(self, _, *command):
        return "; ".join(run(command).splitlines()[-2:])

    # MT-32 family

    def once(self, key, function):
        """The result of function, computed by the first job that needs it."""
        with self.lock:
            lock, result = self.references.setdefault(key, (threading.Lock(), []))
        with lock:
            if not result:
                result.append(function())
            return result[0]

    def mt32_events(self, scenario):
        path = self.build / f"mt32-{scenario}.midi"

        def write():
            mt32.write_events(path, *mt32.SCENARIOS[scenario])
            return path
        return self.once(path, write)

    def mt32_reference(self, model, scenario):
        path = self.build / f"{model}-{scenario}.reference.pcm"

        def render():
            run([MT32 / ".build/reference/reference", model, *self.mt32[model], self.mt32_events(scenario), path])
            samples = [left for left, _ in struct.iter_unpack("<hh", path.read_bytes())]
            for start in range(1000, len(samples) - 4000, 4000):
                part = samples[start:start + 4000]
                mean = sum(part) / len(part)
                if start < 160000 and (sum((s - mean) ** 2 for s in part) / len(part)) ** 0.5 < 20:
                    raise Failed(f"the reference is silent at sample {start}")
            return path
        return self.once(path, render)

    def add_mt32(self, model):
        image = self.build / f"{model}.pack"
        number = pack_la32(model, *self.mt32[model], image)
        if model != "mt32":     # the switch test plays the tune on mt32
            self.add(100, f"{model} tune", self.mt32_host, model, image, number)
        self.add(10, f"{model} cpu", self.cpu, model, "tune", model == "mt32old")
        if model == "mt32":
            self.add(60, "mt32 cpu long", self.cpu, model, "long", False)
            self.add(60, "mt32 sound long", self.sound, model, "long", None, [])
            self.add(20, "mt32 cpu fuzz", self.simple, sys.executable, MT32 / "sim/cpu_fuzz.py", "--jobs", 4,
                     "--seeds", 300, "--directed", 100, "--steps", 50000, "--build", self.build / "cpu-fuzz",
                     "--rtl", MT32 / ".build/cpu/fuzz/Vmt32_mcs96", "--ref", MT32 / ".build/cpu/cpu_fuzz_ref")
            self.add(5, "mt32 mix", self.simple, MT32 / ".build/la32/mix/Vmt32_mix")
            self.add(5, "mt32 reverb full scale", self.reverb, model, "LA32_FUZZ_REVERB", self.mt32[model][2])
            self.add(5, "mt32 reverb random program", self.reverb, model, None, None)
        else:
            # On cm32l as fast as the chips allow, on mt32old with the idle
            # clocks of the board, in which they compute the next partial.
            self.add(15, f"{model} sound fuzz", self.sound, model, "tune", 1,
                     ["--idle", 30] if model == "mt32old" else [])

    def mt32_host(self, prefix, model, image, number):
        expected = self.mt32_reference(model, "tune")
        run([self.host, image, self.mt32_events("tune"), f"{prefix}.pcm", f"{prefix}.gp", number])
        same(Path(f"{prefix}.pcm"), expected, "output")
        return "matches the reference byte for byte"

    def cpu(self, prefix, model, scenario, wait):
        expected = self.mt32_reference(model, scenario)
        output = run([MT32 / ".build/cpu/cosim/Vmt32_mcs96", model, *self.mt32[model], self.mt32_events(scenario),
                      f"{prefix}.pcm", "--compare", MT32 / ".build/cpu/cpu_ref", *(["--wait", 12345] if wait else [])])
        same(Path(f"{prefix}.pcm"), expected, "output")
        return next(line for line in output.splitlines() if line.startswith("match"))

    def record(self, prefix, model, scenario, variable=None, reverb=None):
        control, pcm, own_reverb = self.mt32[model]
        trace = Path(f"{prefix}.trace")
        environment = dict(os.environ, LA32_TRACE=str(trace), LA32_TRACE_DEBUG="1")
        if variable:
            environment[variable] = "1"
        run([MT32 / ".build/la32/recorder", model, control, pcm, reverb or own_reverb, self.mt32_events(scenario),
             f"{prefix}.pcm"], env=environment)
        return trace

    def sound(self, prefix, model, scenario, fuzz, options):
        trace = self.record(prefix, model, scenario, "LA32_FUZZ" if fuzz else None)
        if not fuzz:
            same(Path(f"{prefix}.pcm"), self.mt32_reference(model, scenario), "traced reference")
        _, pcm, reverb = self.mt32[model]
        output = run([MT32 / ".build/la32/sound/Vla32_tb", trace, pcm, reverb, "--latency", "random",
                      "--gen1", int(model == "mt32old"), *options])
        trace.unlink()
        return output

    def reverb(self, prefix, model, variable, rom):
        if not rom:
            rom = Path(f"{prefix}.rom")
            rom.write_bytes(self.random_reverb_program())
        trace = self.record(prefix, model, "tune", variable, rom)
        output = run([MT32 / ".build/la32/reverb/Vmt32_reverb", trace, rom])
        trace.unlink()
        return output

    @staticmethod
    def random_reverb_program():
        """Random program words. In half of the step pairs of a partial the
        second step uses the first one's delay-memory address."""
        rng = random.Random(4)
        data = bytearray(rng.randbytes(0x8000))
        for word in range(0, 0x2000, 2):
            if rng.random() < 0.5:
                a, b = 4 * word, 4 * word + 4
                data[b] = data[a]
                data[b + 2] = (data[b + 2] & 0xc0) | (data[a + 2] & 0x3f)
        return bytes(data)

    # Both

    def add_switch(self, directories):
        """Mk II, MT-32 and Mk II again on one host, uploaded through I/O."""
        images = [self.sc55_image(directory) for directory in directories]
        image, model = next(((image, model) for image, model in images if model == 1), (None, None))
        if image and "mt32" in self.mt32:
            self.add(190, "switch mk2 mt32 mk2", self.switch, image, model)

    def switch(self, prefix, image, model):
        expected = self.mt32_reference("mt32", "tune")
        sc55.write_events(Path(f"{prefix}.midi"), "tune", model)
        first, last = [[image, f"{prefix}.midi", f"{prefix}-{n}.pcm", f"{prefix}-{n}.gp", model] for n in (1, 3)]
        run([self.host, "--upload", *first, self.build / "mt32.pack", self.mt32_events("tune"), f"{prefix}-2.pcm",
             f"{prefix}-2.gp", 4, *last])
        same(Path(f"{prefix}-2.pcm"), expected, "MT-32 output")
        for kind in ("pcm", "gp"):
            same(Path(f"{prefix}-3.{kind}"), Path(f"{prefix}-1.{kind}"), f"second Mk II run's {kind}")
        return self.sc55_check("tune", Path(f"{prefix}-1"), model) + ", and again after the MT-32, which matches the reference"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("host", type=Path, help="synth host simulation")
    parser.add_argument("build", type=Path, help="directory for captures")
    parser.add_argument("--sc55", type=Path, action="append", default=[], metavar="ROM_DIRECTORY")
    parser.add_argument("--mt32", nargs=4, action="append", default=[], metavar=("MODEL", "CONTROL", "PCM", "REVERB"))
    parser.add_argument("--only", help="run the tests whose name contains this text")
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) // 2))
    args = parser.parse_args()
    suite = Suite(args)
    jobs = sorted((job for job in suite.jobs if not args.only or args.only in job[1]), key=lambda job: -job[0])
    if not jobs:
        parser.error("no tests selected, or no ROMs given")
    started = time.monotonic()

    def timed(function):
        begin = time.monotonic()
        try:
            return True, function(), time.monotonic() - begin
        except (Failed, OSError, subprocess.CalledProcessError) as error:
            return False, str(error), time.monotonic() - begin

    failed = []
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        running = {pool.submit(timed, function): name for _, name, function in jobs}
        for future in as_completed(running):
            good, text, seconds = future.result()
            name = running[future]
            print(f"{'ok    ' if good else 'FAILED'} {name} ({seconds:.0f} s): {text}", flush=True)
            if not good:
                failed.append(name)
    print(f"{'FAILED: ' + ', '.join(sorted(failed)) if failed else 'PASSED'}: "
          f"{len(jobs) - len(failed)} of {len(jobs)} tests in {time.monotonic() - started:.0f} s")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
