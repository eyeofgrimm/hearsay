#!/bin/bash
# Builds Hearsay.app from Hearsay.swift and Updates.swift, and installs it to ~/Applications.
# Run it again any time you change the source.
#   bash build.sh               build, install and open
#   bash build.sh --no-install  only build build/Hearsay.app
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Apple's command line tools with: xcode-select --install"
  exit 1
fi

# The whisper-cli that ships inside the app (pinned whisper.cpp; only builds the first time).
bash tools/build_whisper.sh
# Sparkle, which installs updates (pinned; only downloads the first time).
bash tools/fetch_sparkle.sh

# Hearsay is signed with one fixed certificate, so macOS sees every version as the same app and
# keeps the permissions people gave it (docs/signing.md). Without the certificate: ad hoc.
CERT="Eye Of Grimm"
if security find-certificate -c "$CERT" >/dev/null 2>&1; then IDENTITY="$CERT"; else IDENTITY="-"; fi

BUILD="build/Hearsay.app"
DEST="$HOME/Applications/Hearsay.app"

echo "Compiling…"
rm -rf build
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources" "$BUILD/Contents/Frameworks"
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14 \
  -F deps/sparkle -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$BUILD/Contents/MacOS/Hearsay" \
  Hearsay.swift Updates.swift
cp Info.plist "$BUILD/Contents/Info.plist"
[ -f AppIcon.icns ] && cp AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"
cp GrimmEye.pdf "$BUILD/Contents/Resources/GrimmEye.pdf"
cp deps/whisper/whisper-cli "$BUILD/Contents/MacOS/whisper-cli"
cp LICENSE "$BUILD/Contents/Resources/LICENSE.txt"
cp THIRD_PARTY_NOTICES.md "$BUILD/Contents/Resources/THIRD_PARTY_NOTICES.md"
# Sparkle, without what only sandboxed apps (XPC services) or compilers (headers) need.
SPARKLE="$BUILD/Contents/Frameworks/Sparkle.framework"
ditto deps/sparkle/Sparkle.framework "$SPARKLE"
for part in XPCServices Headers PrivateHeaders Modules; do
  rm -rf "$SPARKLE/$part" "$SPARKLE/Versions/B/$part"
done
# Readable by every account on the Mac, whatever the permissions of the source files.
chmod -R u=rwX,go=rX "$BUILD"
# Nested code is signed first; the app's signature then covers it.
echo "Signing ($([ "$IDENTITY" = "-" ] && echo "ad hoc" || echo "$IDENTITY"))…"
sign() { codesign --force --timestamp=none --sign "$IDENTITY" "$@"; }
sign --identifier com.eyeofgrimm.hearsay.whisper-cli "$BUILD/Contents/MacOS/whisper-cli"
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"
sign "$BUILD"

if [ "${1:-}" = "--no-install" ]; then
  echo "Built $BUILD"
  exit 0
fi

# If the installed copy is running, `open` would just bring the old build to the front.
# Quit it first so the new build is the one that starts.
APP_BIN="$DEST/Contents/MacOS/Hearsay"
if pgrep -f "$APP_BIN" >/dev/null; then
  echo "Quitting the running Hearsay…"
  pkill -f "$APP_BIN" || true
  for _ in $(seq 20); do
    pgrep -f "$APP_BIN" >/dev/null || break
    sleep 0.25
  done
fi

echo "Installing to $DEST"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto "$BUILD" "$DEST"
touch "$DEST"   # nudge Finder/Dock to pick up the new icon

echo "Done. Opening Hearsay…"
open "$DEST"
