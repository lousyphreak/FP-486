#!/usr/bin/env bash
# Save the board's current HDMI frame.
#
#   tools/hdmi_grab.sh [OUTPUT]     OUTPUT ending in .png is converted,
#                                   anything else gets the JPEG as is
#
# With tools/hdmi_view.sh running this copies its latest.jpg (instant, the
# grabber is never touched). Without it, the grabber is opened directly,
# which takes about 7 s while it locks onto the signal.
# Prints the path of the saved frame.
set -euo pipefail

out=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/fp486
frame=$out/latest.jpg
dest=${1:-$out/grab-$(date +%Y%m%d-%H%M%S).jpg}
mkdir -p "$(dirname -- "$dest")"

viewer_running() {
    [[ -f $out/view.pid ]] && kill -0 "$(cat "$out/view.pid")" 2>/dev/null
}

save() {  # save SRC: copy or convert to $dest
    if [[ $dest == *.png ]]; then
        ffmpeg -hide_banner -loglevel error -nostdin -i "$1" -frames:v 1 -update 1 -y "$dest"
    else
        cp -- "$1" "$dest"
    fi
}

if viewer_running; then
    [[ -f $frame ]] || { echo "hdmi_grab: viewer has no frame yet" >&2; exit 1; }
    age=$(( $(date +%s) - $(stat -c %Y "$frame") ))
    (( age <= 2 )) || echo "hdmi_grab: warning, newest frame is ${age}s old" >&2
    # Copy first: the viewer replaces latest.jpg by rename, so the copy is one whole frame.
    tmp=$(mktemp "$out/grab.XXXXXX.jpg")
    cp -- "$frame" "$tmp"
    save "$tmp"
    rm -f "$tmp"
else
    device=${HDMI_DEVICE:-$(ls /dev/v4l/by-id/usb-MACROSILICON_*-video-index0 2>/dev/null | head -n1 || true)}
    [[ -n $device && -e $device ]] || { echo "hdmi_grab: grabber not found (set HDMI_DEVICE)" >&2; exit 1; }
    # The grabber shows black and then its own logo for about 5 s after
    # opening; frame 420 at 60 fps is safely past that.
    tmp=$(mktemp "$out/grab.XXXXXX.jpg")
    ffmpeg -hide_banner -loglevel error -nostdin \
           -f v4l2 -input_format mjpeg -video_size 1920x1080 -framerate 60 -i "$device" \
           -map 0:v -c copy -bsf:v "noise=drop=lt(n\,420)" -frames:v 1 -update 1 -y "$tmp"
    save "$tmp"
    rm -f "$tmp"
fi
echo "$dest"
