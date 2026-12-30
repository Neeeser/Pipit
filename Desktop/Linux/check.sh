#!/bin/bash
# Inspect the desktop and audio services without opening the microphone.
set -eu
issues=0
problem() { echo "$1" >&2; issues=1; }
if [[ -z "${DISPLAY:-}" ]]; then
    problem "No X11 display found. Run Pipit in your desktop session and enable XWayland if you use Wayland."
fi
for tool in ffmpeg ffplay; do
    if ! command -v "$tool" >/dev/null || ! "$tool" -version >/dev/null 2>&1; then
        problem "Couldn’t start $tool. Install FFmpeg with ffplay for conversion and playback."
    fi
done
if [[ ! -x /usr/bin/pactl || ! -x /usr/bin/parec ]]; then
    problem "Install the PulseAudio utilities pactl and parec to record."
elif ! /usr/bin/pactl --format=json list sinks >/dev/null 2>&1 ||
     ! /usr/bin/pactl --format=json list sink-inputs >/dev/null 2>&1 ||
     ! /usr/bin/pactl --format=json list source-outputs >/dev/null 2>&1; then
    problem "Pipit couldn’t read audio streams. Check pipewire-pulse and use a version of pactl that supports JSON."
fi
if [[ "$issues" -eq 0 ]]; then
    echo "Found a display, FFmpeg, ffplay and access to audio streams. No recording was made."
fi
exit "$issues"
