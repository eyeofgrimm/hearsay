#!/bin/bash
# Builds the whisper-cli that ships inside Hearsay.app, from a pinned whisper.cpp release.
# build.sh calls this; it only does work when the pinned version isn't built yet.
# Output: deps/whisper/whisper-cli, its LICENSE, and VERSION (what was built).
#
# To update whisper.cpp: change VERSION and COMMIT (the commit the tag points to:
#   gh api repos/ggml-org/whisper.cpp/git/ref/tags/<tag>, then follow it to the commit),
# run bash build.sh, and check transcription still works.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="v1.9.6"
COMMIT="96ec4d9823e9d0211944172da35f9f29134af990"

SRC="deps/whisper.cpp"
OUT="deps/whisper"

if [ -x "$OUT/whisper-cli" ] && [ "$(cat "$OUT/VERSION" 2>/dev/null)" = "$VERSION" ]; then
  exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
  echo "Building whisper.cpp needs cmake. Install it with: brew install cmake"
  exit 1
fi

echo "Building whisper.cpp $VERSION (first time only, takes a few minutes)…"

# Fresh source at the pinned tag, checked against the pinned commit so a moved tag can't slip in other code.
rm -rf "$SRC"
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$VERSION" \
  https://github.com/ggml-org/whisper.cpp.git "$SRC"
ACTUAL=$(git -C "$SRC" rev-parse HEAD)
if [ "$ACTUAL" != "$COMMIT" ]; then
  echo "whisper.cpp $VERSION is commit $ACTUAL, expected $COMMIT. Stopping."
  exit 1
fi

# Static: whisper, ggml and the Metal shaders all end up inside the one whisper-cli file,
#   so there are no libraries to bundle or load paths to fix.
# GGML_NATIVE=OFF: target every Apple-silicon Mac (M1 baseline), not just the one building it.
# GGML_OPENMP=OFF: otherwise it links Homebrew's libomp, which users won't have.
# -ffile-prefix-map: whisper.cpp writes its source paths into the binary (for error messages);
#   this cuts them to deps/whisper.cpp/…, so the app doesn't carry the builder's folder names.
PREFIX_MAP="-ffile-prefix-map=\"$PWD/\"="
cmake -S "$SRC" -B "$SRC/build" -Wno-deprecated \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="$PREFIX_MAP" \
  -DCMAKE_CXX_FLAGS="$PREFIX_MAP" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_NATIVE=OFF \
  -DGGML_OPENMP=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_SERVER=OFF \
  -DWHISPER_SDL2=OFF \
  -DWHISPER_CURL=OFF \
  >/dev/null
cmake --build "$SRC/build" --target whisper-cli -j "$(sysctl -n hw.ncpu)" >/dev/null

# Refuse a binary that still reaches outside macOS for its libraries.
if otool -L "$SRC/build/bin/whisper-cli" | tail -n +2 | grep -vE "^\s*(/usr/lib/|/System/Library/)"; then
  echo "whisper-cli links libraries outside macOS (above). Stopping."
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$SRC/build/bin/whisper-cli" "$OUT/whisper-cli"
cp "$SRC/LICENSE" "$OUT/LICENSE"
echo "$VERSION" > "$OUT/VERSION"
echo "Built $OUT/whisper-cli"
