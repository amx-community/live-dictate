#!/usr/bin/env bash
# The README screenshots: every window of the app in English and Russian, drawn
# offscreen at 2x from the real SwiftUI views with invented content (nothing of
# this Mac's settings, recordings or models is shown), into docs/images/
# <feature>-<en|ru>.png. Nothing appears on screen.
#
# Usage: scripts/screenshots.sh [--no-build] [out-dir]
#   --no-build  use the app already in build/ (otherwise build.sh builds it first,
#               without installing: the app bundle gives the real icon and strings)
# pngquant, when installed, makes the files smaller.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD=1
OUT="$HERE/docs/images"
for arg in "$@"; do
  case "$arg" in
    --no-build) BUILD=0 ;;
    -*) echo "usage: $0 [--no-build] [out-dir]" >&2; exit 2 ;;
    *) OUT="$arg" ;;
  esac
done

if [[ "$BUILD" == 1 ]]; then
  (cd "$HERE" && LIVE_DICTATE_INSTALL=0 ./build.sh)
fi
BIN="$HERE/build/Live Dictate.app/Contents/MacOS/live-dictate"
[[ -x "$BIN" ]] || { echo "no app at $BIN: run without --no-build" >&2; exit 1; }

mkdir -p "$OUT"
"$BIN" --screenshots "$OUT"

if command -v pngquant >/dev/null; then
  for f in "$OUT"/*-en.png "$OUT"/*-ru.png; do
    pngquant --force --skip-if-larger --quality 80-95 --output "$f" -- "$f" || true
  done
fi
du -ch "$OUT"/*.png | tail -1
