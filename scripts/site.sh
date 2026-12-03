#!/usr/bin/env bash
# Assembles the GitHub Pages site into one folder: site/ (the page, its style and
# script, the icons) plus the screenshots (docs/images -> images/) and the demo
# video (docs/media -> media/), whose English subtitles are converted from SRT to
# WebVTT for the <track>. The images and the video live only in docs/: nothing
# is duplicated in git. Used by .github/workflows/pages.yml and for a local look:
#
#   scripts/site.sh /tmp/live-dictate-site && python3 -m http.server -d /tmp/live-dictate-site
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: $0 <out-dir>}"
mkdir -p "$OUT/images" "$OUT/media"
cp "$HERE"/site/* "$OUT/"
cp "$HERE"/docs/images/*.png "$OUT/images/"
cp "$HERE"/docs/media/* "$OUT/media/"
for srt in "$OUT"/media/*.srt; do
  [[ -e "$srt" ]] || continue
  # WebVTT: a header, and a dot instead of the comma before the milliseconds.
  { printf 'WEBVTT\n\n'; sed -E 's/^([0-9:]+),([0-9]{3}) --> ([0-9:]+),([0-9]{3})/\1.\2 --> \3.\4/' "$srt" | tr -d '\r'; } \
    > "${srt%.srt}.vtt"
done
echo "site assembled in $OUT ($(du -sh "$OUT" | cut -f1))"
