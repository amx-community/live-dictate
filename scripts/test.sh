#!/usr/bin/env bash
# Unit tests, plus the end-to-end streaming test when its inputs are present:
# the model (download it with the app or `live-dictate-probe download`), the
# Silero VAD copy and audio.cpp's assets/resources/sample_16k.wav, both left in
# .build-deps/ by scripts/build-audiocpp.sh. Without them that test is skipped.
#
# The end-to-end test streams sample_16k.wav at 160/320/640 ms and expects the
# words of the CPU reference (README, "Expected output"); Metal may differ in
# punctuation and case only.
#
# swift test with CommandLineTools only: Testing.framework lives outside the
# default search path, and its Foundation cross-import overlay ships without a
# module, so overlays are disabled.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
F=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
# Tests run the debug probe as a subprocess (replay, Metal exit): build it from this source first.
swift build --product live-dictate-probe
exec swift test -Xswiftc -F -Xswiftc "$F" -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
  -Xlinker -F -Xlinker "$F" -Xlinker -rpath -Xlinker "$F" "$@"
