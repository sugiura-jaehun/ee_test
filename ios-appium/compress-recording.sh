#!/usr/bin/env bash
set -euo pipefail

input="${1:?Recording file required}"
output="${2:?Output MP4 file required}"
ffmpeg_bin="${FFMPEG_BIN:-ffmpeg}"

started=$SECONDS
"$ffmpeg_bin" -nostdin -hide_banner -loglevel error -y -i "$input" \
  -map 0:v:0 -vf 'fps=8,scale=w=min(480\,iw):h=-2' \
  -an -c:v libx264 -preset ultrafast -crf 30 -pix_fmt yuv420p \
  -movflags +faststart "$output"
elapsed=$((SECONDS - started))

printf 'Video bytes before and after: %s -> %s (compressed in %ss)\n' \
  "$(wc -c < "$input" | tr -d ' ')" "$(wc -c < "$output" | tr -d ' ')" "$elapsed"
