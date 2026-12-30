#!/bin/bash
# Adds the music to a silent video, faded out over the last 5 seconds:
#   node render.mjs intro video retarget-intro-silent.mp4 && bash music.sh intro
set -e
cd "$(dirname "$0")"
in=retarget-$1-silent.mp4
end=$(ffprobe -v error -select_streams v -show_entries stream=duration -of csv=p=0 "$in" | tr -d ,)
dir=$(mktemp -d); trap 'command rm -rf "$dir"' EXIT
kauai music.kau --wav "$dir/m.wav"
long=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$dir/m.wav")
[ "$(echo "$long >= $end" | bc)" = 1 ] || { echo "the music ($long s) is shorter than $in ($end s): add sections to music.kau" >&2; exit 1; }
ffmpeg -y -loglevel error -i "$in" -i "$dir/m.wav" -map 0:v -map 1:a -map_metadata -1 -c:v copy \
  -af "volume=1.3dB,atrim=0:$end,afade=t=out:st=$(echo "$end-5" | bc):d=5,aresample=48000" \
  -c:a aac -b:a 192k -movflags +faststart "${2:-retarget-$1.mp4}"
