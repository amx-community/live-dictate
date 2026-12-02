#!/usr/bin/env bash
# Build + bundle + sign Live Dictate (SwiftPM, no Xcode).
#
#   scripts/build-audiocpp.sh      once (or after bumping the audio.cpp pin)
#   scripts/make-signing-cert.sh   once, optional but recommended (see below)
#   ./build.sh                     → build/Live Dictate.app, installed to /Applications
#                                  (LIVE_DICTATE_INSTALL=0 to skip the install)
#
# The .app is assembled by hand: release binary → Contents/MacOS, static
# Info.plist (LSUIElement + NSMicrophoneUsageDescription + the CONSTANT bundle
# id io.github.amx-community.live-dictate; build.sh adds LDGitCommit), the Silero VAD weights, the app
# icon (Resources/AppIcon.icns, made by scripts/make-icon.swift) and the
# localizations → Contents/Resources, then codesign. Localizations: for each of
# en and ru, Contents/Resources/<lang>.lproj/ gets Localizable.strings (UI, from
# Sources/LiveDictate/Resources) and InfoPlist.strings (the microphone prompt,
# from Resources/), so Bundle.main resolves both; the SwiftPM resource bundle
# is not copied.
#
# Signing: macOS keys the Microphone and Accessibility grants on the bundle id
# AND the code signature. With the stable self-signed identity `live-dictate-dev`
# (made by scripts/make-signing-cert.sh) the grants survive rebuilds. Without it
# the bundle is signed ad-hoc, every build gets a new identity, and macOS asks
# for the grants again after each rebuild.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

IDENTITY="${LIVE_DICTATE_SIGN_IDENTITY:-live-dictate-dev}"
APP="build/Live Dictate.app"
VAD=".build-deps/silero_vad/silero_vad_16k.safetensors"

[[ -d .build-deps/AudioCpp.xcframework ]] || { echo "run scripts/build-audiocpp.sh first" >&2; exit 1; }
[[ -f "$VAD" ]] || { echo "missing $VAD (scripts/build-audiocpp.sh copies it)" >&2; exit 1; }
[[ -f Resources/AppIcon.icns ]] || { echo "missing Resources/AppIcon.icns (swift scripts/make-icon.swift)" >&2; exit 1; }

echo "→ swift build -c release"
swift build -c release --product live-dictate
BIN="$(swift build -c release --show-bin-path)/live-dictate"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/live-dictate"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# The commit the app was built from, for kept recordings' record.json (LDGitCommit;
# "-dirty" when tracked files differ from it).
if COMMIT="$(git rev-parse --short HEAD 2>/dev/null)"; then
  git diff --quiet HEAD -- 2>/dev/null || COMMIT="$COMMIT-dirty"
  plutil -insert LDGitCommit -string "$COMMIT" "$APP/Contents/Info.plist"
fi
cp "$VAD" "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
for lang in en ru; do
  mkdir -p "$APP/Contents/Resources/$lang.lproj"
  cp "Sources/LiveDictate/Resources/$lang.lproj/Localizable.strings" "$APP/Contents/Resources/$lang.lproj/"
  cp "Resources/$lang.lproj/InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/"
  plutil -lint -s "$APP/Contents/Resources/$lang.lproj/"*.strings
done
printf 'APPL????' > "$APP/Contents/PkgInfo"

if security find-identity -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  codesign --force --deep --sign "$IDENTITY" "$APP"
  echo "✓ signed with stable identity '$IDENTITY' (grants persist across rebuilds)"
else
  codesign --force --deep --sign - "$APP"
  echo "⚠ signing identity '$IDENTITY' not found — signed ad-hoc." >&2
  echo "  macOS will ask for Microphone and Accessibility again after EVERY rebuild" >&2
  echo "  (and may keep a stale, non-working Accessibility entry: remove it, then add the app again)." >&2
  echo "  Run scripts/make-signing-cert.sh once to make the grants stick." >&2
fi
echo "→ bundle: $APP"
codesign -dvv "$APP" 2>&1 | grep -E "Authority|Identifier" || true

# Install into /Applications (default on; LIVE_DICTATE_INSTALL=0 to skip). The
# bundle is replaced whole (copy beside, then swap) so no stale files survive.
# A running instance keeps its old code until relaunched.
if [[ "${LIVE_DICTATE_INSTALL:-1}" != "0" ]]; then
  DEST="/Applications/Live Dictate.app"
  rm -rf "$DEST.new"
  ditto "$APP" "$DEST.new"
  rm -rf "$DEST"
  mv "$DEST.new" "$DEST"
  codesign --verify --deep --strict "$DEST"
  echo "✓ installed: $DEST (relaunch a running copy to pick it up)"
fi
