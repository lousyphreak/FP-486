#!/usr/bin/env python3
"""Pack Roland synth ROMs into the 4 MiB image that SYNTH.EXE uploads.

  synth_pack.py sc55 ROM_DIRECTORY OUT
  synth_pack.py mt32|cm32l|lapc|cm32ln CONTROL.rom PCM.rom REVERB.rom OUT

The SC-55 image uses the layout in rtl/audio/sc55/README.md. The MT-32
family image holds the PCM ROM at 0, the control ROM at 300000h and the
reverb ROM at 320000h. Both end with "FP486ROM" and the model number in the
last 16 bytes, which the synth host checks before it starts.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "rtl" / "audio" / "sc55" / "sim"))
from roms import HEADER_MAGIC, HEADER_OFFSET, pack  # noqa: E402

WINDOW = 0x400000
# model: (number, control ROM size, PCM ROM size)
LA32_MODELS = {
    "mt32": (4, 0x20000, 0x80000),
    "cm32l": (5, 0x10000, 0x100000),
    "lapc": (5, 0x10000, 0x100000),
    "cm32ln": (6, 0x10000, 0x100000),
}


def pack_la32(model, control, pcm, reverb, output):
    number, control_size, pcm_size = LA32_MODELS[model]
    image = bytearray(WINDOW)
    for path, offset, size in ((pcm, 0, pcm_size), (control, 0x300000, control_size), (reverb, 0x320000, 0x8000)):
        data = Path(path).read_bytes()
        if len(data) != size:
            raise ValueError(f"{path} must be {size} bytes for {model}")
        image[offset:offset + size] = data
    image[HEADER_OFFSET:HEADER_OFFSET + 16] = HEADER_MAGIC + bytes([number]) + bytes(7)
    Path(output).write_bytes(image)
    return number


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "sc55":
        number = pack(Path(sys.argv[2]), Path(sys.argv[3]))
    elif len(sys.argv) == 6 and sys.argv[1] in LA32_MODELS:
        number = pack_la32(*sys.argv[1:])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    print(f"model {number}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
