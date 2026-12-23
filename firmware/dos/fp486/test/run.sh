#!/bin/sh
# FP486.EXE's commands on Linux against a FAT32 card image and a model of
# the board's ports (host.c). Usage: run.sh fatfs-dir work-dir
set -eu
here=$(cd "$(dirname "$0")" && pwd)
src=$here/..
fatfs=$(cd "$1" && pwd)
work=$2
rm -rf "$work" && mkdir -p "$work"
work=$(cd "$work" && pwd)
cc -std=c99 -D_DEFAULT_SOURCE -DFP486_HOST -O1 -g -Wall -Wno-format-truncation -I"$src" -I"$fatfs" \
    -o "$work/fp486" "$src"/fp486.c "$src"/disks.c "$src"/sound.c "$src"/video.c "$src"/modes.c "$src"/pace.c "$src"/card.c "$src"/cfg.c "$src"/wlan.c "$src"/fetch.c "$src"/netlink.c "$src"/ntp.c "$src"/clock.c "$src"/usblink.c "$src"/ui.c "$src"/setup.c "$src"/dosdir.c \
    "$here"/host.c "$fatfs"/ff.c "$fatfs"/ffunicode.c

export FP486_CARD=$work/card.img FP486_STATE=$work/state FP486_CD_LOG=$work/cd.log MTOOLS_SKIP_CHECK=1
mkfs.fat -F 32 -s 8 -C "$FP486_CARD" 614400 > /dev/null
img="-i $FP486_CARD"
fails=0
step() { printf '\n$ FP486 %s\n' "$*"; }
fp() { step "$@"; "$work/fp486" "$@"; }
fails_with() { step "$@"; if "$work/fp486" "$@"; then echo "FAIL: should have failed"; fails=$((fails + 1)); fi; }
expect() { if ! grep -q -- "$1" "$2"; then echo "FAIL: $2 lacks $1"; fails=$((fails + 1)); fi; }
check() { if ! eval "$1"; then echo "FAIL: $1"; fails=$((fails + 1)); fi; }
read_cfg() { rm -f "$work/cfg.txt"; mcopy $img ::FP486.CFG "$work/cfg.txt"; }

fp
fp NEW HDD.IMG 20M
check '[ $(mdir $img -b ::HDD.IMG >/dev/null && stat -c %s "$FP486_CARD") -gt 0 ]'
check '[ "$(mdir $img ::HDD.IMG | awk "/HDD/ {print \$3}")" = 21159936 ]'   # 41 cylinders
fp NEW FDD.IMG 1.44M
fp NEW GAMES/DISK1.IMG 720K || true
fp MD GAMES
fp NEW GAMES/DISK1.IMG 720K
fp NEW "GAMES/Long Name Disk.img" 1.44M
fails_with NEW FDD.IMG 1.44M
# A fragmented image: two files interleaved, then one deleted.
head -c 600000 /dev/urandom > "$work/a.bin"
for i in 1 2 3 4 5 6; do head -c 8192 /dev/urandom > "$work/p$i"; mcopy $img "$work/p$i" ::P$i; done
mdel $img ::P2 ::P4
# Allocation starts again at cluster 2 (FSInfo's next-free hint), into the gaps.
printf '\002\000\000\000' | dd of="$FP486_CARD" bs=1 seek=$((512 + 492)) conv=notrunc status=none
head -c 1474560 /dev/urandom > "$work/frag.img"
mcopy $img "$work/frag.img" ::FRAG.IMG
fp DIR
fp DIR GAMES
fails_with FDD FRAG.IMG
fails_with FDD A.BIN
fp FDD FDD.IMG /S
fp CFG
read_cfg
expect 'FDD=FDD.IMG' "$work/cfg.txt"
fails_with DEL FDD.IMG
fp FDD "GAMES/Long Name Disk.img" /RO
fp FDD
fp DEL FDD.IMG
fp FDD /E
fp CFG FDDLIST=GAMES/DISK1.IMG,GAMES/LONGNA~1.IMG
fp FDD /NEXT
fp FDD /NEXT
fp FDD /NEXT
# PUT and GET round trip, contiguous.
fp PUT "$work/a.bin" GAMES/
fp GET GAMES/A.BIN "$work/a.back"
check 'cmp "$work/a.bin" "$work/a.back"'
fp PUT "$work/frag.img" BIG.IMG
fp FDD BIG.IMG
fails_with PUT "$work/frag.img" BIG.IMG
# CDs: an ISO and a two-track cue sheet.
head -c 4194304 /dev/urandom > "$work/game.iso"
fp PUT "$work/game.iso" GAME.ISO
fp CD GAME.ISO /S
expect 'cmd 3' "$FP486_CD_LOG"
head -c $((2352 * 3000)) /dev/urandom > "$work/data.bin"
head -c $((2352 * 1500)) /dev/urandom > "$work/audio.bin"
printf 'FILE "DATA.BIN" BINARY\r\n  TRACK 01 MODE1/2352\r\n    INDEX 01 00:00:00\r\nFILE "AUDIO.BIN" BINARY\r\n  TRACK 02 AUDIO\r\n    INDEX 00 00:00:00\r\n    INDEX 01 00:02:00\r\n' > "$work/game.cue"
fp MD CDS
fp PUT "$work/data.bin" CDS/
fp PUT "$work/audio.bin" CDS/
fp PUT "$work/game.cue" CDS/
fp CD CDS/GAME.CUE
fp CD
fails_with DEL CDS/DATA.BIN
fp DEL GAME.ISO
fp CD /E
fp DEL CDS/DATA.BIN
fails_with CD CDS/GAME.CUE
# Primary master, slave and boot.
fails_with HDD P1
fails_with HDD2 MISSING.IMG
fp HDD HDD.IMG
fp NEW HDD2.IMG 8M
fp HDD2 HDD2.IMG
fp BOOT FDD
fp BOOT CD /ONCE
check '[ "$(od -An -tu4 -j 64 -N 4 "$FP486_STATE" | tr -d " ")" = 3 ]'
fp BOOT
fp REN HDD.IMG DOS.IMG
fp REN HDD2.IMG DATA.IMG
read_cfg
expect 'HDD=DOS.IMG' "$work/cfg.txt"
expect 'HDD2=DATA.IMG' "$work/cfg.txt"
expect 'BOOT=FDD' "$work/cfg.txt"
fp BOOT HDD
fp CFG
fp SB /T:4 /I:7
fp SB
fp VIDEO > "$work/out.txt"
expect 'in step with HDMI in every mode' "$work/out.txt"
fp VIDEO /70 > "$work/out.txt"
expect 'emulated at 70 Hz' "$work/out.txt"
fp VIDEO /60 > "$work/out.txt"
expect 'in step with HDMI in every mode' "$work/out.txt"
fails_with VIDEO /75
# The HDMI mode: from the monitor's EDID, or all known ones without it.
expect '1280x720 60 Hz, filter NEAREST$' "$work/out.txt"
fp VIDEO /LIST > "$work/out.txt"
expect 'EDID cannot be read' "$work/out.txt"
expect '1920x1200 60 Hz *154.00 MHz$' "$work/out.txt"
python3 "$here/make_edid.py" "$work/edid.bin"
export FP486_EDID=$work/edid.bin
fp VIDEO /LIST > "$work/out.txt"
cat "$work/out.txt"
expect '^TEST, HDMI. Modes' "$work/out.txt"
expect '1920x1200 60 Hz *154.00 MHz  preferred$' "$work/out.txt"
expect '1280x720 60 Hz *74.25 MHz  now$' "$work/out.txt"
check '[ $(grep -c MHz "$work/out.txt") = 9 ]'
fails_with VIDEO 1680x1050
fails_with VIDEO 1920x1080@75
# No answer: the old mode is back.
fails_with VIDEO 1920x1080
fp VIDEO > "$work/out.txt"
expect '1280x720 60 Hz' "$work/out.txt"
FP486_ANSWER=y fp VIDEO 1920x1080
fp VIDEO 1920x1080@50 /Y > "$work/out.txt"
fp VIDEO > "$work/out.txt"
expect '1920x1080 50 Hz' "$work/out.txt"
fp VIDEO 1680x1050 /ALL /Y /HQ4X /CRT
fp VIDEO > "$work/out.txt"
expect '1680x1050 59.9 Hz, filter HQ4X, CRT look' "$work/out.txt"
(export FP486_NO_LOCK=1; fails_with VIDEO 1920x1200 /Y)
fp VIDEO 1920x1200 /Y /SHARP /NOCRT
fp VIDEO > "$work/out.txt"
expect '1920x1200 60 Hz, filter SHARP$' "$work/out.txt"
# WLAN: scan, a wrong key, a short key, a join saved for the BIOS, leaving.
fp WLAN /SCAN
fp WLAN Home wrongkey1
fails_with WLAN Home short
fp WLAN Home secret123
read_cfg
expect 'WLAN_SSID=Home' "$work/cfg.txt"
expect 'WLAN_KEY=secret123' "$work/cfg.txt"
fp WLAN "Cafe Guest" /NS
read_cfg
expect 'WLAN_SSID=Home' "$work/cfg.txt"
fp WLAN
fp WLAN /OFF
read_cfg
check '! grep -q WLAN "$work/cfg.txt"'
fails_with WLAN a b c
# The setup screen, driven by keys (see ui_key in ui.c); each run checks
# what it changed through the commands' own effects.
ui() { step "(setup) $1"; FP486_KEYS="$1" "$work/fp486" > "$work/ui.txt" 2>&1 || { echo "FAIL: setup exit"; fails=$((fails + 1)); }; cat "$work/ui.txt"; }
# Drives: floppy from a subdirectory, by first letters in the picker; kept in FP486.CFG.
ui "down down enter t:G enter t:D enter snap esc"
read_cfg
expect 'FDD=GAMES.DISK1.IMG' "$work/cfg.txt"
expect 'Drive A: GAMES.DISK1.IMG' "$work/ui.txt"
# A fragmented image: the error comes up in a dialog.
ui "down down enter t:. enter t:F enter snap enter esc"
expect 'not contiguous' "$work/ui.txt"
# Boot first from the CD-ROM, chosen from a list.
ui "tab enter down down enter esc"
read_cfg
expect 'BOOT=CD' "$work/cfg.txt"
# Sound: the tab clicked with the mouse, the card type from a list.
ui "c:34,0 snap enter up enter esc"
expect 'Sound Blaster at 220h' "$work/ui.txt"
fp SB
check '[ "$(od -An -tu4 -j 68 -N 4 "$FP486_STATE" | tr -d " ")" = $((0x5176)) ]'
# Display: a resolution from the monitor's list, kept, and one that is not.
ui "tab tab tab enter up enter left enter snap esc"
expect '1920x1080 60 Hz' "$work/ui.txt"
ui "tab tab tab enter up enter enter snap esc"
expect '1920x1080 60 Hz' "$work/ui.txt"
# 70 Hz, from a list.
ui "tab tab tab down down down enter down enter snap esc"
expect '70 Hz, emulated' "$work/ui.txt"
fp VIDEO > "$work/out.txt"
expect 'emulated at 70 Hz' "$work/out.txt"
# Network: scan, the strongest network, its key, joined and saved.
ui "tab tab tab tab enter enter t:secret123 enter snap esc"
expect 'connected to "Home"' "$work/ui.txt"
read_cfg
expect 'WLAN_SSID=Home' "$work/cfg.txt"
expect 'WLAN_KEY=secret123' "$work/cfg.txt"
# SD card: a new directory, selected once made, then deleted with Del and Yes.
ui "stab f7 t:UITEST enter snap esc"
check 'mdir $img -b ::UITEST >/dev/null 2>&1 || mdir $img ::/ | grep -q UITEST'
check 'grep -q "^>|  *UITEST " "$work/ui.txt"'
ui "stab t:U del t:y esc"
check '! mdir $img ::/ | grep -q UITEST'
# A floppy's menu offers drive A only, then the file actions.
ui "stab t:B enter snap esc esc"
expect 'Insert in floppy drive A' "$work/ui.txt"
check '! grep -q "CD-ROM drive\|hard disk (next" "$work/ui.txt"'
fp
fp BOOT /R
fails_with BOGUS
fails_with FDD /X
fp /?
# FETCH from tools/sdput.py's server, over a modelled network and COM1.
fp WLAN Home secret123
step "FETCH (fetch_test.py)"
python3 "$here/fetch_test.py" "$work" || { echo "FAIL: fetch_test.py"; fails=$((fails + 1)); }
step "TIME (ntp_test.py)"
python3 "$here/ntp_test.py" "$work" || { echo "FAIL: ntp_test.py"; fails=$((fails + 1)); }

printf '\n'
check 'fsck.fat -n "$FP486_CARD" | tee "$work/fsck.txt"; ! grep -qi "wrong\|corrupt\|bad\|differ" "$work/fsck.txt"' 
if [ $fails -ne 0 ]; then echo "$fails check(s) failed"; exit 1; fi
echo "FP486 host test passed"
