#!/usr/bin/env bash
# Show the board's HDMI output from the USB grabber in a window, with its
# sound, and keep the newest frame in RAM for tools/hdmi_grab.sh:
#
#   $XDG_RUNTIME_DIR/fp486/latest.jpg   (tmpfs, replaced atomically per frame)
#
# The grabber stays open the whole time, so a grab never waits for it to
# lock onto the signal. Read frames with tools/hdmi_grab.sh, never open the
# video device while this runs.
#
#   tools/hdmi_view.sh              window + sound + latest.jpg
#   tools/hdmi_view.sh --headless   latest.jpg only (no window, no sound)
#
# Closing the window or Ctrl-C stops everything.
set -euo pipefail

headless=0
case "${1:-}" in
    --headless) headless=1 ;;
    "") ;;
    *) echo "usage: $0 [--headless]" >&2; exit 2 ;;
esac

device=${HDMI_DEVICE:-$(ls /dev/v4l/by-id/usb-MACROSILICON_*-video-index0 2>/dev/null | head -n1 || true)}
[[ -n $device && -e $device ]] || { echo "hdmi_view: grabber not found (set HDMI_DEVICE)" >&2; exit 1; }

out=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/fp486
mkdir -p "$out"
frame=$out/latest.jpg

# Only one viewer may own the grabber.
exec 9>"$out/view.lock"
flock -n 9 || { echo "hdmi_view: already running" >&2; exit 1; }
echo $$ > "$out/view.pid"
rm -f "$frame"

pids=()
cleanup() {
    trap - EXIT INT TERM
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    rm -f "$out/view.pid" "$frame"
}
trap cleanup EXIT INT TERM

# Closing the window breaks the player pipe, which ends the capture; that is
# not an error. The grabber also sends an empty frame now and then when it
# starts.
quiet() {
    grep -v -e 'Broken pipe' -e 'Last message repeated' -e 'out#1/nut' \
            -e 'No JPEG data found' -e 'overread' >&2 || true
}

capture=(ffmpeg -hide_banner -loglevel error -nostats -nostdin
         -f v4l2 -input_format mjpeg -video_size 1920x1080 -framerate 60 -i "$device"
         -map 0:v -c copy -f image2 -update 1 -atomic_writing 1 "$frame")

if (( headless )); then
    echo "hdmi_view: frames in $frame"
    "${capture[@]}" 2> >(quiet) &
    pids+=($!)
    wait "${pids[0]}"
    exit
fi

# Sound: loop the grabber's PipeWire source straight to the default output.
source=$(pactl list short sources 2>/dev/null | awk '$2 ~ /^alsa_input\.usb-MACROSILICON_/ { print $2; exit }')
if [[ -n $source ]]; then
    pw-loopback -n fp486-hdmi-audio -l 20 -C "$source" &
    pids+=($!)
else
    echo "hdmi_view: grabber audio source not found, video only" >&2
fi

echo "hdmi_view: frames in $frame"
# The grabber's MJPEG frames are copied, not re-encoded: to latest.jpg, and
# in NUT (which keeps the capture timestamps) to the player.
set +o pipefail
"${capture[@]}" -map 0:v -c copy -f nut pipe:1 2> >(quiet) |
    ffplay -hide_banner -loglevel error -nostats -window_title "FP-486 HDMI" \
           -fflags nobuffer -flags low_delay -framedrop -an -f nut -i pipe:0 2> >(quiet)
