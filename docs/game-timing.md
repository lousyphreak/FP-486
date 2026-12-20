# Pacing speed-sensitive DOS games

The FPGA can slow large VGA redraws in games that advance the simulation
once per redraw. It leaves CPU speed, PIT, audio clocks and HDMI timing
alone. The detector has no table of games, instruction pointers, screen
addresses, display sizes or bank numbers.

## Quick start

In DOS, try the following sequence for Test Drive III on the games disk.

```bat
D:
CD \TD3
FP486 PACE 14
LOADFIX TDIII
FP486 PACE /OFF
```

With no arguments, `FP486 PACE` shows the current settings. The FPGA starts
with pacing disabled and clears the configuration and recording on reset.
There is no resident DOS code. Each new rate command uses the following
defaults for omitted arguments.

| `FP486 PACE fps [bytes [gap_us [flip]]]` | Meaning | Default |
| --- | --- | --- |
| `fps` | Target redraws per second, rounded to the closest hardware period | Required, minimum 6 |
| `bytes` | Threshold from 256 to 65536 bytes in steps of 256 | 8192 |
| `gap_us` | Idle time to rearm, 41 to 10445 µs, or 0 to ignore idle time | 4096 |
| `flip` | Rearm on a change to the high byte of the VGA display start | 1 (on) |

With both rearm sources disabled, only the first crossing is detected.
The target is approximate. A game already drawing slowly gets no extra
delay. A game that advances on timer interrupts can keep its original
simulation speed even when it draws fewer frames.

## Tuning a game

1. Run `FP486 PACE /OFF` and then `FP486 PACE /CAPTURE`.
2. Start the game and play a representative scene. Press **Ctrl+Alt+F12**
   to freeze the recording. The FPGA observes the scan-set-2 sequence
   before the i8042. All keys still reach the game.
3. Exit to DOS and run `FP486 PACE /ANALYZE`. This also freezes a running
   capture if you skipped the hotkey, so it may include the exit and DOS.
4. Look for an area of the table where nearby gap and size settings give
   similar redraw rates. Repeat in a different scene. Choose the target
   rate by comparing movement or an in-game clock with a reference machine.
   A stable count alone cannot identify the intended speed.
5. Apply the rate and settings before starting the game again. Use
   `FP486 PACE /OFF` afterwards. A second capture with pacing on can
   confirm that the pacer inserted waits.

## Detecting an update

With the default detector settings, the following steps apply.

1. Count enabled byte lanes on accepted writes to the VGA aperture, before
   write combining. After about 4.1 ms without writes, start counting from
   zero. A change to the programmed VGA display start high byte (CRTC
   register `0Ch`) also starts a fresh count. A change to a CPU memory bank
   leaves the count alone.
2. On crossing 8 KiB, count one update. Capture how much of the target
   period is left, then reload the period timer. If the timer expired, the
   copy runs at full speed.
3. Spread the shortfall over the next 4 KiB, then stop counting until the
   next boundary. A short copy receives only part of the wait. No unfinished
   wait budget carries over into the next burst.

The 8 KiB threshold ignores small HUD writes but fits inside the roughly
18 KiB Wing Commander simulator copy. A fixed starting address depended on
the cockpit layout. Counting an entire screen missed partial copies. An
initial 2 ms silence threshold split some Magic Carpet updates during
pauses up to 3.4 ms. The longer threshold kept all five banks together.
In Doom, the gap between frames can be shorter than 4 ms. Its display
start changes separate consecutive pages without guessing their locations.

## FreeDOS on the physical 486

These trials used the ViRGE build with 60 Hz retrace. The first runs
used `SC55=0 MT32=0 VIRGE_3D=0`. The keyboard inputs came through the
Pico, and the HDMI frames were sampled every 100 ms. The game executables
were unchanged. The full build reproduced the 8.5-second Wing Commander
sequence, about 21 redraws/s in Magic Carpet and 80 Doom page changes
in 4.014 seconds.

- **Test Drive III.** From the start line, hold Up for four seconds in
  the default Acura NSX on Cape Cod–Niagara. The unpaced capture estimated
  29.2 redraws/s for thresholds of 8, 12 and 16 KiB at a 4,096 µs idle
  gap. With `FP486 PACE 14`, the same table cells showed 14.1 redraws/s.
  The car was beside the turn sign with the game clock at `:11`, matching
  the slower DOSBox reference. Unpaced it was off the road at `:22` or `:23`.
- **Wing Commander (1990).** From Start Vega Campaign, let the opening
  simulator play without steering. With pacing off, 983, 1,475 and
  1,966 µs gaps gave 176.7 redraws/s at 8 KiB. At 4,096 µs the
  estimate dropped to 43.3 because the detector grouped multiple updates
  together. With `FP486 PACE 20 8192 1475 0`, the interval from the first
  visible Get Ready message to the name prompt went from about 0.9 to
  8.5 seconds. This is a trial setting for the simulator.
- **Magic Carpet Plus.** In the first world, leave the starting view still.
  In low resolution, the 12–48 KiB columns at 4,096 µs gave 30.5 redraws/s
  unpaced and 21.0 with `FP486 PACE 21`. In the paced sample, 8 KiB gave
  21.2 because the recorder can split a delayed copy. Switch to high
  resolution with R. The same setting gave 12.2 redraws/s and no waits
  in 4.025 seconds. Flight and spell timing still need calibration.
- **Doom.** `DOOM -nosound -playdemo demo1` produced 140 page changes
  in four seconds unpaced. With `FP486 PACE 20 8192 0 1` the recorder
  saw 80 page changes in 4.034 seconds. This isolates page-based rearming
  by disabling the idle trigger. Leave pacing off for normal play.

### Test Drive III startup on FreeDOS

The packed executable needs `LOADFIX` on this installation. A hang on
the next launch also reproduced with two consecutive `LOADFIX MEM`
commands, even with pacing disabled. FreeCOM 0.86 swapped its transient
code back into an upper memory block that overlapped the BIOS. The move
cleared the SeaBIOS interrupt stack pointer at physical address `EF7D8h`
in the affected build. The next DOS keyboard check entered INT 16h with
that invalid pointer.

The old `UMBM /I=C900-EFFF` forced DOS to use that memory. With
[automatic discovery](software.md#freedos-upper-memory), the ViRGE board
reported 154 KiB from `C8000h` through `EE7FFh`. The BIOS reservation
started at `EE800h`. These addresses depend on the firmware and video ROM.
Three consecutive `LOADFIX MEM` calls and four `LOADFIX TDIII` launches
in the same shell succeeded. The BIOS stack pointer stayed intact, and
the largest executable still had 643,136 bytes of conventional memory.

## Emulator observations

| Scene | Fixed DOSBox cycles | Requested period | Observed result |
| --- | ---: | ---: | --- |
| Test Drive III, first four seconds | 25,053 | 71 ms | 56 updates, 14.12 Hz |
| Wing Commander, opening simulator | 12,000 | 50 ms | 175 updates, 20.05 Hz |
| Magic Carpet Plus, first world | 62,766 | 48 ms | 20.83 Hz at both resolutions |
| Magic Carpet Plus, high resolution | 21,019 | 48 ms | 7.38 Hz, no waits in 199 updates |
| Knights of the Sky, training runway | 10,000 | 40 ms | 20.29 Hz, no waits in 203 updates |
| Doom, first demo | 36,000 | 20 ms | One detection in each of 546 page intervals, no waits |

These are emulated redraw rates. The lower eXoDOS cycle settings give
working references for Test Drive III and Magic Carpet. Historical target
speeds still need calibration. Wing Commander's 50 ms is an experimental
choice. The detector cannot infer the intended speed of a game.

- **Test Drive III.** Accept the Acura NSX and Cape Cod–Niagara defaults.
  Hold Up without steering. Four seconds in, the paced run and the 6,000
  cycle reference both showed `:11` near the right-turn sign. The unpaced
  fast run showed `:23` off the road. The threshold was crossed at 23
  different addresses during those four seconds.
  Start with `LOADFIX TDIII` in `D:\TD3` on FreeDOS.
- **Wing Commander (1990).** Use the archive's original `WC_Orig.EXE` as
  `WC.EXE`, choose Start Vega Campaign and leave the simulator controls
  alone. The 175 cockpit updates spanned 8.68 seconds versus 2.16 s
  unpaced. A separate count of cockpit copies confirmed one trigger per
  copy. Intervals varied from 25 to 78 ms, with a median of 50.2 ms.
  Regular missions and Wing Commander II remain unmeasured.
- **Magic Carpet Plus.** Mount the game directory as C and the disc as D,
  select Magic Carpet and click the globe. Leave the first view still.
  Press R to switch resolution. Before pacing the fast run produced 69.35
  Hz in low resolution and 22.74 Hz in high resolution. The paced run
  matched the low-resolution reference of 21 Hz at 20,000 cycles. In 42
  seconds of high-resolution output, all 874 complete bank-zero to
  bank-zero intervals contained exactly one trigger. The bank register
  was only an independent measurement. Flight and spell speed need a
  movement comparison.
- **Knights of the Sky.** Run `KNIGHTS /M /GM /AA` and select Flight
  Training, no enemies, level 1, Fokker Eindecker, Dunkirk. The runway
  view stayed below the requested ceiling. Earlier runs with the Airco
  DH2 also plateaued near 20.3 Hz at 10,000 and 25,934 cycles.
- **Doom.** Run `DOOM -nosound -playdemo demo1`. From 4 to 20 seconds,
  silence alone separated 236 of 546 page intervals. Re-arming on the
  display start high byte caught all 546. The game was already below
  the requested ceiling, so this measures detection only.

## Hardware interface

The [pacer](../rtl/video/vga_pacer.sv) sits on the shared VGA memory path in
[qmtech_486.sv](../rtl/board/qmtech_486.sv). It stalls new writes to
`A0000h–BFFFFh` by returning stall upstream and withholding the downstream
strobe. The device can still acknowledge earlier writes. Both display
cores expose the programmed CRTC value, independent of when scanout
latches it.

The [DOS utility](../firmware/dos/fp486/pace.c) uses 32-bit port accesses.

| Port | Write | Read |
| --- | --- | --- |
| `570h` | Set pacing and restart the detector | Active configuration |
| `574h` | 1 arms a new capture, 0 freezes | Bits 31–16 = `5043h`, bit 10 recording, bit 9 wrapped, bits 8–0 next write index |
| `578h` | Select a history index from 0 to 511 | Selected record |

In `570h`, bits 11–0 hold the period in ticks (0 disables pacing),
bits 19–12 hold the negative threshold in units of 256 bytes modulo 256,
bits 27–20 hold the idle gap in ticks and bit 28 enables page changes.
One tick is 4,096 clocks at 100 MHz (40.96 µs). A carry detects the
threshold crossing. Every four bytes during the next 4 KiB impose a
delay of four **bus clocks** per remaining tick. The 1,024 small waits
add up to the shortfall. The period and idle timers pause during the
waits so the next measurement excludes the injected delay.

Large menu copies can qualify. Sparse sprite updates, continuous drawing
without page changes and linear framebuffers can escape detection. Scrolling
that changes the display start can split a burst. Distributed waits can
make partially drawn frames visible. Retrace alone worked in Test Drive
III, but neither Wing Commander nor Magic Carpet read port `3DAh` in the
measured flight views.

### Cost on the board

Vivado's routed utilization for the `pacer` instance in the full ViRGE
build was 184 LUTs, 223 flip-flops, one RAMB18 and no DSP blocks. This
includes the history ring and its readback logic. It excludes the external
port decode, keyboard tap and bus gating. The complete board met timing
with 0.114 ns setup slack and 0.012 ns hold slack on the 100 MHz clock.
These values depend on placement and routing.

## Local reproduction

The ignored `build/pace` directory contains
`synth2.log`, `dosbox-burst.patch` and captures. Apply the patch with
`patch -p1` to DOSBox 0.74-2.1. Use the normal core, S3 VGA, fixed cycles,
no frameskip and a silent mixer. Set `TRACE` to a writable log path and
`GAP` to the period in milliseconds. Leave `PACE` unset. The emulator
models delays by deducting CPU cycles, with short REP slices to allow
interrupts. Its timestamps have finer resolution than the RTL timer.
Log records marked `F` are detections. The recorded address and instruction
pointer are for analysis only.

The main captures are `flowtd4.png`, `flowwcstart.png`, `flowmclow.png`,
`flowmchigh.png`, `flipkotsplay.png` and `flipdoomplay.png`. The first
three games were measured before adding the CRTC pulse. Their measured
gameplay windows had no start-high writes. Doom and Knights of the Sky
used the version with that pulse.

## Capturing a game for tuning

The [VGA recorder](../rtl/debug/vga_capture.sv) taps accepted
writes, byte lanes, CRTC start-high changes and the pacer's hold output.
It has no output back to the bus or pacer. Its clock runs even during waits.
Capture with pacing disabled first. This avoids counting injected delays
as gaps in rendering.

The recorder starts a new run at the next write after four quiet ticks
(about 0.33 ms) or a display-start change. That write commits the previous
run to a 512-entry ring. Freeze leaves the in-progress run out. Read
`wrapped ? 512 : head` words in chronological order starting at
`wrapped ? head : 0`, wrapping at 512.

| Bits | Meaning |
| --- | --- |
| 11–0 | Bytes written, rounded down to 128-byte units |
| 22–12 | Elapsed ticks from this run's first write to the next run's first write |
| 29–23 | Quiet ticks after the last write |
| 30 | Display start high byte changed before the next run |
| 31 | Pacer asserted hold during the run |

Ticks are 81.92 µs at 100 MHz. Numeric fields saturate. A zero size can
represent a small write. A set hold bit says the pacer requested a delay,
without measuring how long the CPU actually stalled.

The utility reads backwards from the last completed run for up to about
four seconds. It stops before an interval saturated at about 168 ms.
It replays the runs in chronological order, adding their sizes until the
gap reaches the row's idle threshold or a page change occurs. Each cell
shows the number of groups reaching that column's write threshold divided
by elapsed time. The table always separates page changes.

For unpaced captures the utility suggests a setting near 8 KiB and 4 ms
where the counts in a three-by-three neighborhood differ by at most 5%.
It enables rearming on page changes if it saw one in the sample. Leave
room for the 4 KiB pacing window after the threshold. Short gaps below
the capture resolution cannot be reconstructed. Continuous writes
without a boundary produce no completed runs. The recorder includes
wall time spent waiting, so replaying a paced capture can overcount
updates when a delay splits a copy.

For example, grouping the existing unpaced Test Drive III DOSBox trace
at this resolution gave 115 detections at each of 8, 12 and 16 KiB with
4.096 ms rearm. At 2 KiB there were 147. In Wing Commander the 8 KiB
count fell from 174 to 141 when the gap went from 4.096 to 8.028 ms.
These are estimates from grouped emulator logs. The intended game speed
still needs a gameplay reference.
