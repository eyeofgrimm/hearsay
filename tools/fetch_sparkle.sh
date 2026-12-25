#!/bin/bash
# Gets Sparkle, the library that updates Hearsay, from its pinned release.
# build.sh calls this; it only does work when the pinned version isn't there yet.
# Output: deps/sparkle/Sparkle.framework, deps/sparkle/bin (Sparkle's signing tools), LICENSE, VERSION.
#
# To update Sparkle: change VERSION and SHA256 (from the release page on GitHub), run bash build.sh,
# and check that an update still installs.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="2.11.0"
SHA256="34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"
OUT="deps/sparkle"

if [ -d "$OUT/Sparkle.framework" ] && [ "$(cat "$OUT/VERSION" 2>/dev/null)" = "$VERSION" ]; then
  exit 0
fi

echo "Getting Sparkle $VERSION…"
rm -rf "$OUT"
mkdir -p "$OUT/unpacked"
curl -fsSL -o "$OUT/sparkle.tar.xz" \
  "https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz"
# Checked before anything is unpacked, so a changed download never gets into the app.
echo "$SHA256  $OUT/sparkle.tar.xz" | shasum -a 256 -c - >/dev/null \
  || { echo "The Sparkle download isn't the file this script expects. Stopping."; rm -rf "$OUT"; exit 1; }
tar -xf "$OUT/sparkle.tar.xz" -C "$OUT/unpacked"

ditto "$OUT/unpacked/Sparkle.framework" "$OUT/Sparkle.framework"
ditto "$OUT/unpacked/bin" "$OUT/bin"
cp "$OUT/unpacked/LICENSE" "$OUT/LICENSE"
rm -rf "$OUT/unpacked" "$OUT/sparkle.tar.xz"
echo "$VERSION" > "$OUT/VERSION"
