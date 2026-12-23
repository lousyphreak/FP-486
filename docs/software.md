# Guest Software, Configuration, and Host Tools

## BIOS Setup

The first POST screen pauses for two seconds. Press **Del** or **F2** for Setup or **Esc** for the one-time boot menu. The following PCI summary adds no delay.

Setup uses the [SeaAwardBIOS](https://github.com/EastCation/SeaAwardBIOS/tree/b8f756ad) text interface. Use the arrows to move, **Enter** to open a field, **+** and **−** to cycle choices, and **Esc** to return. **F10** saves changes and restarts immediately. **Exit Without Saving** continues the current boot. Date and time go to the RTC. Other settings share `FP486.CFG` with the guest tools.

- **Standard CMOS Features** sets the clock, its **Time Zone** and startup media. Press **Enter** on **IDE Primary Master**, **IDE Primary Slave**, **IDE Secondary Master** (CD-ROM) or **Drive A** to browse compatible files. **Backspace** goes up a directory. **Del** on a drive clears its startup image. Use **Floppy Write Protect** for read-only access. To swap media while an OS is running, use the guest tool.
- On a **Floppy Image List** or **CD-ROM Image List** row, **Enter** browses for an image to append, **F2** edits the comma-separated paths and **Del** clears the list. **+** and **−** on the corresponding drive cycle through the list. Save the selected image with **F10**.
- **Advanced BIOS Features** sets boot order and NumLock. Selecting a device already in another position swaps the two. A one-time request from the board tool still takes priority.
- **Integrated Peripherals** previews VGA retrace timing and shows the DOS `SET BLASTER` command for the selected resources. Exiting without saving restores the previous timing. **Enter** on Roland ROM Pack browses for a startup pack. **Load and Start Now** uploads the pack and verifies all 4 MiB by readback. Line volume and **Stop Now** act immediately. The page shows the model, host version, frame or partial counters and faults.
- **Wireless LAN** scans for networks and displays signal, channel and security. Changing the startup SSID clears the previous key. The key is masked on screen and stored in plain text on the card. **Connect Now** and **Disconnect Now** operate the Pico immediately. **Forget Startup Network** clears the saved network and key on **F10**. Station status and traffic counters refresh while the page is open. **Set Clock from Internet** asks the time server over the joined network and sets the RTC to its time in the selected zone.
- **SD Card Utility** manages the card directly. File operations take effect immediately, even if you exit Setup without saving. **Enter** opens directories or shows file allocation details. Drive labels mark mounted files and **Frag** identifies fragmented files. **F2** renames, **F5** creates a folder and **Del** deletes. Renames and deletions update matching configuration paths.
- In the utility, **F6** creates a contiguous, zero-filled image in the current folder. Choose a 720 KiB, 1.44 MiB or 2.88 MiB floppy, or a hard disk in MiB rounded up to whole 16-head, 63-sector cylinders. Partition and format the image in the guest as needed.
- **F7** in the utility receives a file from a PC running `tools/sdput.py --serve DIR`. Auto tries Wi-Fi then USB. Network accepts an optional IPv4 address and port. The BIOS verifies the copy by reading it back and comparing CRC-32 with the PC. **Esc** cancels the transfer.
- **System Information** lists PCI devices, mounted images, SD capacity, free space and clock, the firmware version, and Pico, HDMI, EDID and RTC status.

## `FP486.CFG`

`FP486.CFG` in the root of the microSD card's FAT32 volume configures what SeaBIOS mounts at power-on (contiguous file, up to 4,096 bytes). Lines use `KEY=value`; `;` starts a comment, and the last occurrence of a key wins:

| Key | Description |
| --- | --- |
| `HDD=` | Path on the SD card (`\` or `/`, 8.3 or LFN) for the primary master (default `HDD.IMG`, empty leaves drive absent) |
| `HDD2=` | Primary slave image path. Omit or leave empty to disable the second disk. |
| `FDD=` | Floppy image for drive A (default `FDD.IMG`; empty leaves drive A present as an empty 2.88 MB drive) |
| `CD=` | CD-ROM image: `.CUE` cue sheet or `.ISO` (default `CD.CUE` or `CD.ISO`) |
| `BOOT=` | First boot device: `HDD` (default), `FDD`, or `CD` |
| `BOOT2=` | Second boot device. Remaining devices follow HDD, FDD, CD order with duplicates skipped. |
| `NUMLOCK=` | `Off` (default) or `On` |
| `VIDEO=` | `60` (default) or `70` for native VGA retrace in faster modes. HDMI keeps its own rate. |
| `SB_TYPE=` | `3` (SB 2.0), `4` (SB Pro 2) or `6` (SB16). Guest tools update the configured SB fields when changing resources. Omitted fields retain their current hardware settings. |
| `SB_IRQ=` / `SB_DMA=` / `SB_HDMA=` | IRQ 2, 5, 7 or 10. DMA 0, 1 or 3. High DMA 5, 6, 7 or `Shared` for the low channel. |
| `FDD_RO=On` | Write protect the floppy mounted at startup. Defaults to off. |
| `SYNTH_VOL=` | Line volume when loading the synth, 0 to 7 (default 6). |
| `SYNTH=` | SD path to a 4 MiB `.PAK` from `tools/synth_pack.py` to load at startup |
| `WLAN_SSID=` / `WLAN_KEY=` | 2.4 GHz Wi-Fi network joined by the Pico at power-on (open or WPA2-Personal) |
| `WLAN_MODE=N` | Allow 802.11n on that network. Omit for 802.11b/g (default). |
| `TZ=` | Time zone of the RTC as a POSIX rule, e.g. `CET-1CEST,M3.5.0,M10.5.0/3` (default `UTC0`). Pick one in Setup, `FP486 TIME /ZONE` or the DOS setup screen. Windows keeps the RTC in its own zone. |
| `NTP_SERVER=` | Time server for setting the clock: a name or an IPv4 address (default `pool.ntp.org`) |
| `FDDLIST=` / `CDLIST=` | Comma-separated image lists cycled by `FP486 FDD /NEXT` and `FP486 CD /NEXT` |

All mounted disk images must be contiguous on the FAT32 volume. To add a data disk to a card using the default master, set `HDD2=DATA.IMG`. Use a separate image for each disk. If both paths point to the same image, SeaBIOS leaves the slave empty. Both hard disk selections take effect at restart. The boot order groups them under **Hard Disk**. Press **Esc** at POST to select a specific disk for one boot.

## FreeDOS upper memory

Let UMBM read the free range from [SeaBIOS](architecture.md#memory-map-and-flash-loader).
Use these lines in `FDCONFIG.SYS` before the other high drivers.

```ini
DOS=HIGH,UMB
DEVICE=C:\FREEDOS\BIN\UMBM.EXE
DEVICEHIGH=C:\FREEDOS\BIN\HIMEMX.EXE /METHOD:ALWAYSON
```

Remove any `/I` range from UMBM. It overrides discovery and can give DOS
writable memory that belongs to the BIOS. After reboot, `MEM /D` shows
the upper memory blocks and the drivers loaded there.

## `FP486.EXE` (DOS Control Utility)

`FP486.EXE` ([`firmware/dos/fp486/`](../firmware/dos/fp486/), built by `make dos` with Open Watcom) is a 32-bit DOS/32A utility that talks directly to the board's ports and manages the SD card's FAT32 volume via ChaN's FatFs (DOS itself sees only the mounted drives).

Running `FP486` with no arguments opens an 80×25 text setup UI ([`setup.c`](../firmware/dos/fp486/setup.c), [`ui.c`](../firmware/dos/fp486/ui.c)) with pages for Drives, Boot, Display, Sound Blaster, Synth, Network, and an SD Card file manager (Enter opens/acts on files, Del deletes, F2 renames, F3/F5 copy from/to DOS, F4 creates a contiguous image, F6 copies directly between DOS and the PC, F7 creates a directory). Both keyboard and mouse (including wheel with CuteMouse) are supported. When stdout is redirected, `FP486` prints the board state like `FP486 INFO`.

![FP486.EXE DOS setup utility](images/fp486-setup.png)

CLI commands (`FP486 /?`):

- `INFO` — print card, drives, boot setting, Sound Blaster, synth, and Pico link status.
- `DIR [dir]` — list files on the SD card, marking image types, mounted slots, and fragmented files.
- `FDD path [/RO] [/S]` / `CD path [/S]` — swap floppy or CD live (`/E` ejects, `/S` saves to `FP486.CFG`, `/NEXT` steps through `FDDLIST=`/`CDLIST=`). `CD` waits 8 s by default for UDVD2/SHSUCDX media-change polling (`/NW` skips the wait).
- `HDD path` and `HDD2 path` select the primary master and slave for the next boot. Use `/NONE` instead of a path to disable either drive. Omit the argument to display its startup setting.
- `BOOT HDD|FDD|CD [/ONCE] [/R]` sets the boot device and optionally restarts.
- `NEW path size` — create a contiguous, unformatted floppy (`720K`, `1.44M`, `2.88M`, etc.) or hard disk image (rounded to whole cylinders); format it in DOS after mounting.
- `PUT` / `GET` / `DEL` / `REN` / `MD` — copy files to/from the SD card (contiguous) and manage files (`DEL` refuses mounted images; `REN` updates `FP486.CFG`).
- `FETCH name [path] [/G]` — copy from the PC to the SD card or, with `/G`, directly to a guest drive. Use `/Y` to replace a file and `/V` to read it back and verify it. Only SD card transfers support `/M` to mount the image and save the setting.
- `SEND path [name]` — copy a guest file to a PC running `tools/sdput.py --receive DIR`. The optional name is a filename in that directory. Both `FETCH` and `SEND` accept `/NET` or `/USB` to force a transport.
- `CFG [KEY=value ...]` — inspect or update `FP486.CFG`.
- `VIDEO [WIDTHxHEIGHT[@HZ]] [/Y]` — switch the HDMI output to one of the monitor's modes until the next reset, e.g. `VIDEO 1920x1080`. The old mode comes back unless you confirm within 15 seconds. `/Y` skips the question.
- `VIDEO /LIST|/ALL` — list the modes that the monitor's EDID offers, or all known ones. Add `/ALL` to a size to use a mode that the monitor does not list.
- `VIDEO [/NEAREST|/SHARP|/HQ4X] [/CRT|/NOCRT]` — how the PC's picture is scaled to the HDMI mode.
- `VIDEO [/60|/70]` — switch vertical retrace pacing between HDMI and native mode rate (e.g. 70 Hz VGA).
- `PACE [fps [bytes [gap_us [flip]]]]` — show or set the DOS game redraw rate. Use `/OFF` to disable pacing, `/CAPTURE` to record VGA writes and `/ANALYZE` to inspect them.
- `SB [/T:3|4|6] [/I:2|5|7|10] [/D:0|1|3] [/H:5|6|7|dma8]` — configure Sound Blaster type (2.0 / Pro 2 / 16) and IRQ/DMA resources, or print the matching `BLASTER` variable.
- `SYNTH image.pak [/L:0-7] [/NV]` — load and start a packed Roland synth image (prefix `SD:` to load straight from the SD card); `/STATUS` and `/STOP` query or halt the synth.
- `WLAN [/SCAN | [ssid [key]] [/G|/N] [/NS] | /OFF]` — inspect Wi-Fi link, scan networks, join (saving to `FP486.CFG` unless `/NS`), or disconnect. `FP486 WLAN /G` selects 802.11b/g and `FP486 WLAN /N` allows 802.11b/g/n using the saved network and key.
- `TIME [/SYNC [server] | /ZONE [n | rule]]` — show the clock, its zone and time server. `/SYNC` asks the server (default `NTP_SERVER=`, else `pool.ntp.org`) over the WLAN with SNTP and sets the RTC and DOS clock in the `TZ=` zone. FP486 drives the network card itself, so it needs no packet driver and gets its address and name server by DHCP. `/ZONE` lists common zones or sets one by number or POSIX rule.

### Pacing DOS games

Run `FP486 PACE 20` before launching a speed-sensitive game. This targets 20 large redraws per second, with an 8 KiB write threshold, a 4,096 µs idle gap and rearming on VGA page changes. The setting lasts until you change it, run `FP486 PACE /OFF` or reset the 486. HDMI and the emulated retrace setting stay unchanged.

To tune a game, run `FP486 PACE /OFF`, then `FP486 PACE /CAPTURE`. Play a representative scene for a few seconds and press **Ctrl+Alt+F12** to freeze the recording. The game still receives the keys. Exit to DOS and run `FP486 PACE /ANALYZE`. The table estimates redraw rates for different write thresholds and idle gaps. Supply the intended frame rate yourself. See [game timing](game-timing.md) for the controls, hardware and measured examples.

## `FP486W.EXE` (Windows 95 / 98 Control App)

`FP486W.EXE` ([`firmware/win/fp486w/`](../firmware/win/fp486w/)) exposes the same controls in a native Win32 window (Drives, SD Card, Network, Sound, Display, System) and system-tray icon.

![FP-486 Control running on Windows 95 at 1280×720](images/win95-fp486w.png)

- `make win` builds `build/win/FP486W.EXE` and a 1.44 MB floppy image `build/win/FP486W.IMG`.
- Mount `FP486W.IMG` as drive A and run `A:\FP486W.EXE` to install it to the hard disk and optionally start with Windows.
- Because it drives board I/O ports directly (sharing core code with `FP486.EXE`), it runs on Windows 95/98 and not Windows NT. Both programs coordinate via a lock file in the Windows directory.
- On **Drives**, use **Change** or **None** on the master or slave row. A pending change appears under the current image.
- Prompts before swapping a floppy with open files; hard disk and Sound Blaster changes take effect on the next restart. **PC files...** on the SD card page offers **PC to SD card**, **PC to Windows** and **Windows to PC**. Enter the PC filename and the corresponding path on the board.
- **Display** lists the HDMI modes that the monitor takes, and sets the scaling filter, the CRT look and the 70 Hz video modes. The old mode comes back unless you confirm a new one within 15 seconds.
- **Set clock** on **Network** sets Windows' clock from the time server (`NTP_SERVER=`, else `pool.ntp.org`) through Windows' TCP/IP. Windows applies its own time zone.
- `make win-sim` builds against the host port model for testing under Wine.

## `FP486PM.EXE` (OS/2 Warp Board Manager)

`make os2` builds the [Presentation Manager application](../firmware/os2/) with Open Watcom and packages it in `build/os2/FP486PM.IMG`. Run `INSTALL.CMD` from the distribution directory or floppy to copy the program to `\\FP486PM` on the OS/2 boot drive and create a Workplace Shell desktop object. For a manual install, keep `FP486PM.EXE` and `FP486IO.DLL` together in a directory on `LIBPATH` (the current directory works with the usual `.` entry). The DLL needs I/O privilege under OS/2's `IOPL` setting.

- **Drives** displays the live images. Set read-only and startup preferences here before opening removable media on **SD card**. Close files on the affected drive before swapping disks. Open a hard disk image on **SD card** and select **Master** or **Slave**. Review or clear either startup path on **System**. Shut down from the OS/2 desktop before restarting.
- **SD card** opens folders, disk images and synthesizer packs. **Add file** copies from an OS/2 drive, **Save as** copies to one, and **From PC** requests a file from `tools/sdput.py --serve DIR` and verifies the copy. **PC to OS/2** saves a file directly to an OS/2 drive using the same filename as on the PC. **OS/2 to PC** sends the selected file to `tools/sdput.py --receive DIR`. TCP/IP is optional. USB uses the OS/2 COM1 driver.
- **Network** manages the Pico's radio and saved credentials. OS/2's TCP/IP stack owns IP configuration. **Set time** sets the OS/2 clock from the time server (`NTP_SERVER=`, else `pool.ntp.org`) in the `TZ=` zone; names need the resolver in `TCP32DLL`. **Sound** sets the Sound Blaster resources and shows the synthesizer state. **Display** lists the HDMI modes that the monitor takes, and sets the scaling filter, the CRT look and the video refresh. The old mode comes back unless you confirm a new one within 15 seconds. **System** selects the boot device.

### Wi-Fi and DHCP

On the **Network** page, select **Allow 802.11n** to permit b/g/n or clear it for b/g. Connect to apply the choice. A blank password reuses the saved key for the same SSID. Select **Join at startup** to save the choice for all guests. Update the Pico firmware for mode selection and SeaBIOS to restore a saved N choice at boot. An older BIOS always requests the default mode.

For Warp Connect with the original TCP/IP 3.0, we installed [IBM MPTS WR08423](https://public.dhe.ibm.com/ps/products/mpts/fixes/english-us/wr08423_conv/) over the existing MPTS installation, retaining the RTL8029 adapter and TCP/IP binding. Copy `MPTN\SAMPLES\ETC\DHCPCD.CFG` to `%ETC%\DHCPCD.CFG` and configure `interface lan0`. In `MPTN\BIN\SETUP.CMD`, replace the static LAN0 configuration with `dhcpstrt -i lan0`. Keep the loopback configuration. After reboot, check `ifconfig lan0`, `netstat -r` and `%ETC%\RESOLV2`.

### OS/2 programming references

IBM's [Warp 3 PM guide](https://bitsavers.org/pdf/ibm/pc/os2/OS2_3.x/G25H-7103-00_OS2_WARP_V3_Presentation_Manager_Programming_Guide_The_Basics_Oct94.pdf) covers windows, resources and message queues. [Advanced Topics, chapter 9](https://mirror.math.princeton.edu/pub/hobbes/os2/dev/info/books/G25H-7104-00_OS2Warp3PMAdv_1st.pdf) covers notebooks. The [Toolkit reference](https://komh.github.io/os2books/os2tk45/) also includes the [LX loader contract](https://komh.github.io/os2books/os2tk45/lxref.htm). The DLL follows the [16-bit IOPL model](https://www.edm2.com/index.php/How_to_do_port_I/O_%28IN/OUT%29_from_OS/2). At the interface, [Watcom's far16 convention](https://open-watcom.github.io/open-watcom-v2-wikidocs/clr.html) narrows `int` arguments, so 32-bit port data and offsets use `unsigned long`.

## Transferring files between a PC and the board (`tools/sdput.py`)

At a DOS prompt with `FP486` in `PATH`, run [`tools/sdput.py`](../tools/sdput.py) on the PC. It types `FP486 FETCH` or `FP486 SEND` on the BIOS console. Quote DOS paths in the host shell to preserve backslashes.

```sh
tools/sdput.py --guest -v GAME.ZIP 'D:\GAME.ZIP'     # PC to guest, with readback
tools/sdput.py --guest -d 'D:\DOOM' LEVEL.WAD PLAY.BAT
tools/sdput.py --get 'D:\DOOM\DOOMSAV0.DSG' save.dsg # guest to PC
tools/sdput.py WIN95.ISO ISO/WIN95.ISO --mount        # PC to SD card
tools/sdput.py -d IMAGES WIN95.IMG WIN98.IMG
```

- `--guest` and `--get` use the guest's filesystem directly. The destination directory must exist. Without an explicit destination, the file keeps its name in the current directory. Use `-f` to replace an existing file.
- To start a transfer from DOS, Windows or OS/2, run `tools/sdput.py --serve DIR` on the PC for downloads or `tools/sdput.py --receive DIR` for uploads. The receiver accepts new filenames directly in that directory and leaves existing files alone. Stop it with Ctrl-C.
- Transfers use Wi-Fi (UDP port 4860) or COM1 over USB at 3 Mbaud. Use `--usb` for a USB-only connection or `--net` for network only. DOS operates the [RTL8029](../firmware/dos/fp486/netlink.c) and [COM1](../firmware/dos/fp486/usblink.c) directly and restores both afterward. A download can resume over USB if Wi-Fi drops. An upload retries individual blocks on the selected link.
- Each block carries a CRC. Downloads write a temporary file in the destination directory until the transfer completes. Esc cancels the copy. Eject mounted images before replacing them on the SD card.

## Packing Roland Synth ROMs

The board runs one Roland synth at a time from user-owned ROM dumps:

1. Pack your ROMs on a PC with [`tools/synth_pack.py`](../tools/synth_pack.py):
   ```sh
   python3 tools/synth_pack.py sc55 ROM_DIRECTORY SC55.PAK
   python3 tools/synth_pack.py lapc CONTROL.ROM PCM.ROM REVERB.ROM LAPC.PAK
   ```
   Supported LA32 targets: `mt32` (firmware 2.0x), `mt32old` (1.0x), `cm32l`, `lapc`, `cm64`, `cm32ln`, `lapcn`, `cm500`. The packed 4 MiB image ends with a 16-byte `FP486ROM` model header.
2. Copy the `.PAK` file to the SD card or DOS disk and load it on the board:
   ```bat
   FP486 SYNTH SD:SC55.PAK
   ```
   (Optionally add it to `AUTOEXEC.BAT`.)

## 1280×720 S3 drivers

- [`tools/s3virge_720p.py`](../tools/s3virge_720p.py) patches S3's Windows 3.1 `S3VIRGE.DRV` (1.05.09) to offer native 1280×720 in place of 1280×1024.
- [`tools/s3w95_720p.py`](../tools/s3w95_720p.py) patches S3's Windows 95 `S3_3.DRV` (3.42.02) to add 1280×720 and packages it with an HDMI monitor INF (`FP486MON.INF`) into a 1.44 MB driver floppy image.

### OS/2 Warp

[`S3720.CMD`](../firmware/os2/S3720.CMD) replaces the 1280×1024 desktop entries in S3 ViRGE/DX+GX 2.00.01 with native 1280×720 at 8, 16 and 24 bits per pixel. It patches the installed driver and adds an **FP-486 HDMI** monitor profile. The Board Manager installer leaves the display driver alone.

1. Install S3's driver and start Warp in a lower resolution such as 800×600. Copy `S3720.CMD` from the `make os2` floppy to the boot drive.
2. Restart and press **Alt+F1** when the white OS/2 block appears. Press **C** for the command prompt, run `S3720.CMD` from the directory where you copied it, then restart with **Ctrl+Alt+Del**.
3. Open **System Setup → System → Screen**. Select **FP-486 HDMI** on page 2. On page 1 select 1280×720 with 256, 65,536 or 16,777,216 colors. Close the notebook and restart.

To revert, select 800×600 and the **DEFAULT** monitor, then return to the **Alt+F1** command prompt. From `\OS2` on the boot drive run

```bat
copy DLL\IBMS332.720 DLL\IBMS332.DLL
copy SVGADATA.720 SVGADATA.PMI
copy PRIVATE.720 PRIVATE.DIF
```
