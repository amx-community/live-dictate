#!/usr/bin/env bash
# Build audio.cpp (pinned commit) as a static AudioCpp.xcframework for SwiftPM —
# WITHOUT Xcode.
#
# Why not audio.cpp's own scripts/build_xcframework.sh as is:
#   1. It requires `xcodebuild` (only for the final `-create-xcframework` step),
#      which CommandLineTools does not have.
#   2. It merges engine_runtime + ggml but NOT src/capi/audiocpp.cpp, so the
#      shipped include/audiocpp.h has no symbols behind it. We need the C API.
# So this script replays its cmake configure/libtool steps, adds the C API
# static target (AUDIOCPP_BUILD_C_API_STATIC), and assembles the xcframework by
# hand (Info.plist + macos-arm64/{lib,Headers/module.modulemap}).
#
# Choices (all differ from audio.cpp defaults on purpose, see README):
#   - Metal ON with GGML_METAL_EMBED_LIBRARY=ON: shader source is embedded and
#     compiled at runtime, so no `metal` compiler (absent from CLT) is needed.
#   - AUDIOCPP_MODEL_SET=custom, AUDIOCPP_MODELS=gigaam_asr,nemotron_3_diar,gigaedge_tts
#     (recognition + "Speakers" diarization + "Read aloud" TTS; Silero VAD is always part of
#     engine_runtime) — a much smaller and faster build than every family.
#   - AUDIOCPP_DEPLOYMENT_BUILD=ON: model specs compiled in, so loading the GGUF
#     and the Silero safetensors does not depend on a model_specs/ directory.
#   - ENGINE_ENABLE_OPENMP=OFF: AppleClang has no OpenMP; avoids a libomp.dylib
#     runtime dependency in the app bundle.
#   - ENGINE_ENABLE_ANE=OFF: only the talking-head families use the ANE path.
#
# The pin is a commit of the `amx` branch of amx-community/audio.cpp (it builds
# on macOS as is, so no patches are applied), named by a tag AND its full SHA.
# The fork rebases `amx`, so an older commit drops off the branch; it tags every
# rebase (amx-YYYY-MM-DD-<old short sha>), and the tag keeps the commit
# reachable. So the script fetches the tag, never the branch, and checks that
# the tag still names the SHA: a moved tag stops the build instead of silently
# changing it. The clone in .build-deps/audio.cpp must stay exactly at the
# pinned commit; local edits there make the script stop.
#
# Usage: scripts/build-audiocpp.sh [--clean] [--fetch-only]
#   --fetch-only                        stop after the checkout and its checks
#   AUDIOCPP_MIRROR=/path/to/checkout  fetch from a local checkout instead of
#                                       GitHub (it is only read, never modified;
#                                       it may have the tag or only the commit)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPS="$HERE/.build-deps"
REPO_URL="https://github.com/amx-community/audio.cpp"
TAG="amx-2026-12-02-97bf100"  # the fork's tag for this commit (`amx` itself is rebased)
COMMIT="dd52d2f1431c9434ffe9b7d3edbba4e47034f9c8"  # full SHA: a short prefix could become ambiguous
SRC="$DEPS/audio.cpp"
BUILD="$DEPS/build-macos-arm64"
OUT="$DEPS/AudioCpp.xcframework"
JOBS="$(sysctl -n hw.logicalcpu 2>/dev/null || echo 8)"

FETCH_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --clean) rm -rf "$BUILD" "$OUT" ;;
    --fetch-only) FETCH_ONLY=1 ;;
    *) echo "usage: $0 [--clean] [--fetch-only]" >&2; exit 2 ;;
  esac
done

for tool in cmake git libtool lipo; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done
[[ "$(uname -m)" == "arm64" ]] || { echo "this script builds macos-arm64 only" >&2; exit 1; }

# Fetches the pin from $1 (GitHub or the mirror): the tag; else, from a mirror
# that has only the commit, every branch and tag of it into a separate
# namespace (a local upload-pack refuses a bare SHA), then looks for the commit.
fetch_pin() {
  local from="$1"
  echo "==> fetching tag $TAG from $from"
  if git -C "$SRC" fetch --no-tags "$from" "+refs/tags/$TAG:refs/tags/$TAG"; then
    return 0
  fi
  [[ -n "${AUDIOCPP_MIRROR:-}" ]] || { echo "tag $TAG not found at $from" >&2; return 1; }
  echo "==> no tag $TAG in the mirror: looking for $COMMIT in its branches and tags"
  git -C "$SRC" fetch --no-tags "$from" "+refs/heads/*:refs/mirror/heads/*" "+refs/tags/*:refs/mirror/tags/*"
  git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null || { echo "$COMMIT not found at $from" >&2; return 1; }
}

# The tag, when the clone has it, must name the pinned SHA: a tag that moved
# upstream must not silently change what is built.
check_tag() {
  local tagged
  tagged="$(git -C "$SRC" rev-parse -q --verify "refs/tags/$TAG^{commit}" || true)"
  if [[ -n "$tagged" && "$tagged" != "$COMMIT" ]]; then
    echo "audio.cpp tag $TAG now names $tagged, not the pinned $COMMIT: refusing to build" >&2
    exit 1
  fi
}

mkdir -p "$DEPS"
if [[ ! -d "$SRC/.git" ]]; then
  echo "==> new clone of audio.cpp in $SRC"
  git init -q "$SRC"
  git -C "$SRC" remote add origin "$REPO_URL"
  fetch_pin "${AUDIOCPP_MIRROR:-origin}"
  check_tag
  git -C "$SRC" checkout -q --detach "$COMMIT"
fi
HEAD_SHA="$(git -C "$SRC" rev-parse -q --verify HEAD || true)"
if [[ "$HEAD_SHA" != "$COMMIT" ]]; then
  # Moving to a new pin: drop changes to tracked files left by an older pin.
  git -C "$SRC" checkout -- . 2>/dev/null || true
  git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2>/dev/null || fetch_pin "${AUDIOCPP_MIRROR:-origin}"
  check_tag
  git -C "$SRC" checkout -q --detach "$COMMIT"
fi
check_tag
# The tree must be the pinned commit and nothing else: an edit left in
# .build-deps/audio.cpp would otherwise be built in silently.
[[ "$(git -C "$SRC" rev-parse HEAD)" == "$COMMIT" ]] || { echo "audio.cpp is not at $COMMIT" >&2; exit 1; }
dirty="$(git -C "$SRC" status --porcelain --untracked-files=no)"
if [[ -n "$dirty" ]]; then
  printf 'audio.cpp working tree has local changes (reset them or rerun with a fresh clone):\n%s\n' "$dirty" >&2
  exit 1
fi
echo "==> audio.cpp at $(git -C "$SRC" rev-parse --short HEAD) ($TAG)"
[[ "$FETCH_ONLY" == 1 ]] && exit 0

echo "==> configuring (Metal, embedded library, gigaam_asr + nemotron_3_diar + gigaedge_tts, C API static)"
cmake -S "$SRC" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=13.3 \
  -DENGINE_ENABLE_CUDA=OFF \
  -DENGINE_ENABLE_VULKAN=OFF \
  -DENGINE_ENABLE_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DENGINE_ENABLE_LLAMAFILE=ON \
  -DENGINE_ENABLE_NATIVE_CPU=ON \
  -DENGINE_ENABLE_OPENMP=OFF \
  -DENGINE_ENABLE_ANE=OFF \
  -DENGINE_BUILD_TESTS=OFF \
  -DENGINE_BUILD_EXAMPLES=OFF \
  -DAUDIOCPP_DEPLOYMENT_BUILD=ON \
  -DAUDIOCPP_BUILD_NATIVE_MODEL_MANAGER=OFF \
  -DAUDIOCPP_BUILD_C_API=ON \
  -DAUDIOCPP_BUILD_C_API_STATIC=ON \
  -DAUDIOCPP_MODEL_SET=custom \
  -DAUDIOCPP_MODELS=gigaam_asr,nemotron_3_diar,gigaedge_tts

echo "==> building audiocpp_static (+ engine_runtime, ggml)"
cmake --build "$BUILD" --target audiocpp_static -j "$JOBS"

# ggml's binary dir is ggml/ in this tree (audio.cpp's build_xcframework.sh looks
# under external/ggml/, which does not exist here); accept either.
GGML_BIN="$BUILD/ggml/src"
[[ -d "$GGML_BIN" ]] || GGML_BIN="$BUILD/external/ggml/src"
libs=(
  "$BUILD/bin/libaudiocpp.a"
  "$BUILD/libengine_runtime.a"
  "$BUILD/libcjson_vendor.a"
  "$BUILD/libyaml_vendor.a"
  "$BUILD/external/sentencepiece/src/libsentencepiece.a"
  "$GGML_BIN/libggml.a"
  "$GGML_BIN/libggml-base.a"
  "$GGML_BIN/libggml-cpu.a"
  "$GGML_BIN/ggml-metal/libggml-metal.a"
)
if [[ -f "$GGML_BIN/ggml-blas/libggml-blas.a" ]]; then
  libs+=("$GGML_BIN/ggml-blas/libggml-blas.a")
fi
for lib in "${libs[@]}"; do
  [[ -f "$lib" ]] || { echo "expected static library missing: $lib" >&2; exit 1; }
done

echo "==> assembling $OUT"
rm -rf "$OUT"
SLICE="$OUT/macos-arm64"
mkdir -p "$SLICE/Headers"
libtool -static -o "$SLICE/libAudioCpp.a" "${libs[@]}" 2>&1 | grep -v "has no symbols" || true
lipo -info "$SLICE/libAudioCpp.a"
cp "$SRC/include/audiocpp.h" "$SLICE/Headers/"
cat > "$SLICE/Headers/module.modulemap" <<'EOF'
module AudioCpp {
    header "audiocpp.h"
    link "c++"
    link framework "Accelerate"
    link framework "Foundation"
    link framework "Metal"
    link framework "MetalKit"
    export *
}
EOF
cat > "$OUT/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
		<dict>
			<key>BinaryPath</key>
			<string>libAudioCpp.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>macos-arm64</string>
			<key>LibraryPath</key>
			<string>libAudioCpp.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>macos</string>
		</dict>
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
EOF
# The Silero VAD weights ship in-repo; the app bundles them as a resource.
mkdir -p "$DEPS/silero_vad"
cp "$SRC/assets/framework/models/silero_vad/silero_vad_16k.safetensors" "$DEPS/silero_vad/"
printf '%s\n' "$(git -C "$SRC" rev-parse HEAD)" > "$OUT/COMMIT"
echo "==> done: $OUT ($(du -sh "$SLICE/libAudioCpp.a" | cut -f1))"
