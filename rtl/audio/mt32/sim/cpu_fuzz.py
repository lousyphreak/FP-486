#!/usr/bin/env python3
"""Random-program comparison of the 8098 RTL with MAME's core (cpu_fuzz.cpp).

Each seed fills the board RAM with random valid instructions. Directed seeds
run a generated program that keeps committing HSO entries a few timer ticks
ahead, with commands that reset timer 2, start conversions (which re-enter
internal_update() in the reference) or overflow into the holding register,
while interrupts are enabled. Every fourth seed adds bus wait states. Reports
mismatches and the opcodes covered by the random programs.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import random
import subprocess
import sys

UNSUPPORTED = {0x04, 0x0b, 0x10, 0x14, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0xc1, 0xc5, 0xcd, 0xe1, 0xe2,
               0xe4, 0xe5, 0xe6, 0xe8, 0xe9, 0xea, 0xeb, 0xec, 0xed, 0xee, 0xf1, 0xf4, 0xf5, 0xf6, 0xfe}


def hso_program(seed):
    """An 8098 program at 0000h that drives the HSO CAM, timer 2 and the A/D."""
    rnd = random.Random(seed)
    image = bytearray([0xfd] * 0x10000)
    # Interrupt vectors at 2000h point to a RET at 2040h. The program starts
    # at 2080h: stack at FF00h, all interrupts unmasked, then EI.
    for v in range(9):
        image[0x2000 + 2 * v:0x2002 + 2 * v] = (0x2040).to_bytes(2, "little")
    image[0x2040] = 0xf0
    code = bytearray()
    code += bytes([0xa1, 0x00, 0xff, 0x18])        # ld sp, #FF00h
    code += bytes([0xb1, rnd.choice([0x3f, 0xff, 0x2b]), 0x08])  # ldb int_mask, #mask
    code += bytes([0xb1, rnd.choice([0x0c, 0x0e, 0x06]), 0x16])  # ldb ioc1, #enables
    code += bytes([0xfb])                           # ei
    loop = 0x2080 + len(code)
    commands = [0x0f, 0x1f, 0x4f, 0x5f, 0x0e, 0x1e, 0x4e, 0x18, 0x19, 0x1a, 0x1b, 0x08, 0x10, 0x25, 0x30,
                0x26, 0x37, 0x58, 0x5f, 0x0c, 0x1d]
    for _ in range(rnd.randrange(40, 120)):
        kind = rnd.randrange(10)
        if kind < 6:
            # Commit an entry 0-6 ticks ahead of timer 1 or timer 2.
            timer = 0x0c if rnd.random() < 0.3 else 0x0a
            cmd = rnd.choice(commands)
            if timer == 0x0c:
                cmd |= 0x40
            code += bytes([0xa0, timer, 0x30])                       # ld 30h, timer
            code += bytes([0x65, rnd.randrange(7), 0x00, 0x30])      # add 30h, #ticks
            code += bytes([0xb1, cmd, 0x06])                         # ldb hso_command, #cmd
            code += bytes([0xc0, 0x04, 0x30])                        # st 30h, hso_time
        elif kind == 6:
            code += bytes([0xb1, 0x0f, 0x02])                        # ldb ad_command, #0Fh
        elif kind == 7:
            code += bytes([0xb1, 0x02, 0x15])                        # ldb ioc0, #02h
        elif kind == 8:
            code += bytes([0xb0, rnd.choice([0x02, 0x03, 0x09, 0x15, 0x16, 0x0c]), 0x32])  # ldb 32h, sfr
        else:
            code += bytes([0xe0, 0x34, 0xfd])                        # djnz 34h, $ (a short wait)
    rel = loop - (0x2080 + len(code) + 3)
    code += bytes([0xe7]) + (rel & 0xffff).to_bytes(2, "little")      # ljmp loop
    image[0x2080:0x2080 + len(code)] = code
    return bytes(image)


def run(args, seed, directed):
    command = [args.rtl, str(seed), str(args.steps), "--compare", args.ref]
    if directed:
        program = args.build / f"hso-{seed}.bin"
        program.write_bytes(hso_program(seed))
        command += ["--program", str(program)]
    if seed % 4 == 0:
        command += ["--wait", str(seed)]
    # Steps that arrive before, during and after the CPU's preparation.
    command += ["--gap", str((0, 3, 16)[seed % 3])]
    result = subprocess.run(command, capture_output=True, text=True)
    return seed, directed, result.returncode, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rtl", required=True)
    parser.add_argument("--ref", required=True)
    parser.add_argument("--seeds", type=int, default=1000)
    parser.add_argument("--first", type=int, default=1)
    parser.add_argument("--steps", type=int, default=200000)
    parser.add_argument("--directed", type=int, default=200)
    parser.add_argument("--build", type=Path, default=Path("."))
    parser.add_argument("--jobs", type=int, default=8)
    args = parser.parse_args()
    args.build.mkdir(parents=True, exist_ok=True)

    covered = [False] * 0x200
    instructions = 0
    failures = []
    runs = [(s, False) for s in range(args.first, args.first + args.seeds)]
    runs += [(s, True) for s in range(args.first, args.first + args.directed)]
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for seed, directed, code, out in pool.map(lambda r: run(args, *r), runs):
            if code != 0:
                failures.append((f"{'directed ' if directed else ''}{seed}", out))
                continue
            if directed:
                instructions += int(next(l for l in out.splitlines() if l.startswith("match")).split()[3])
                continue
            for line in out.splitlines():
                if line.startswith("match"):
                    instructions += int(line.split()[3])
                elif line.startswith("coverage "):
                    for i, c in enumerate(line.split()[1]):
                        covered[i] |= c == "1"
    # FE matters only for the multiply and divide groups; elsewhere it selects
    # the same instruction.
    signed = {0x4c, 0x4d, 0x4e, 0x4f, 0x5c, 0x5d, 0x5e, 0x5f, 0x6c, 0x6d, 0x6e, 0x6f, 0x7c, 0x7d, 0x7e, 0x7f,
              0x8c, 0x8d, 0x8e, 0x8f, 0x9c, 0x9d, 0x9e, 0x9f}
    expected = [op for op in range(0x100) if op not in UNSUPPORTED] + [0x100 | op for op in signed]
    missing = [f"{op:03x}" for op in expected if not covered[op]]
    print(f"{len(runs) - len(failures)} of {len(runs)} runs match ({args.seeds} random, {args.directed} directed), "
          f"{instructions} instructions compared")
    print(f"opcodes covered: {len(expected) - len(missing)} of {len(expected)}"
          + (f", missing {' '.join(missing)}" if missing else ""))
    for seed, out in failures[:5]:
        print(f"seed {seed}:\n{out}")
    return 1 if failures or missing else 0


if __name__ == "__main__":
    sys.exit(main())
