#!/usr/bin/env python3
"""Prepare DOSBox Staging's soundblaster.cpp as the reference for sb_tb.cpp.

The source is fetched at a pinned commit and checked by SHA-256 before this
runs. Each edit must apply exactly once. Two edits are testbench hooks that
change nothing on their own; one fixes what is believed to be a typo.
"""

import sys
from pathlib import Path

EDITS = [
    # Hook: sb_tb.cpp handles commands where the test follows Creative's
    # hardware instead of DOSBox (see the exceptions at the top of
    # sb_tb.cpp) and returns true to skip DOSBox's own handling.
    ("static void dsp_do_command()\n{\n",
     "static void dsp_do_command()\n{\n"
     "\tif (tb_dsp_command_hook()) {\n"
     "\t\tsb.dsp.cmd = DspNoCommand;\n\t\tsb.dsp.cmd_len = 0;\n\t\tsb.dsp.in.pos = 0;\n\t\treturn;\n\t}\n"),
    # Hook: report the rate before DOSBox limits it to 5,000-45,454 Hz.
    ("void SoundBlaster::SetChannelRateHz(const int requested_rate_hz)\n{\n",
     "void SoundBlaster::SetChannelRateHz(const int requested_rate_hz)\n{\n"
     "\ttb_requested_rate(requested_rate_hz);\n"),
    # The 2-bit ADPCM table's top row has +6 for a positive code 0, where
    # every other row is symmetric and the pattern gives 16 (-16 for the
    # negative code is in the same row).
    ("8, 24, -8, -24, 6, 48, -16, -48", "8, 24, -8, -24, 16, 48, -16, -48"),
]


def main():
    source, target = Path(sys.argv[1]), Path(sys.argv[2])
    text = source.read_text()
    for before, after in EDITS:
        if text.count(before) != 1:
            sys.exit(f"{source}: edit does not apply once: {before[:60]!r}")
        text = text.replace(before, after)
    target.write_text(text)


if __name__ == "__main__":
    main()
