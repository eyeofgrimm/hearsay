#!/bin/bash
# Builds Hearsay.app from Hearsay.swift and installs it to ~/Applications.
# Run it again any time you change the source.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Apple's command line tools with: xcode-select --install"
  exit 1
fi

# The whisper-cli that ships inside the app (pinned whisper.cpp; only builds the first time).
bash tools/build_whisper.sh

BUILD="build/Hearsay.app"
DEST="$HOME/Applications/Hearsay.app"

echo "Compiling…"
rm -rf build
mkdir -p "$BUILD/Contents/MacOS" "$BUILD/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14 \
  -o "$BUILD/Contents/MacOS/Hearsay" \
  Hearsay.swift
cp Info.plist "$BUILD/Contents/Info.plist"
[ -f AppIcon.icns ] && cp AppIcon.icns "$BUILD/Contents/Resources/AppIcon.icns"
cp GrimmEye.pdf "$BUILD/Contents/Resources/GrimmEye.pdf"
cp deps/whisper/whisper-cli "$BUILD/Contents/MacOS/whisper-cli"
cp deps/whisper/LICENSE "$BUILD/Contents/Resources/whisper.cpp-LICENSE.txt"
# Nested code is signed first; the app's signature then covers it.
codesign --force --sign - --identifier com.eyeofgrimm.hearsay.whisper-cli \
  "$BUILD/Contents/MacOS/whisper-cli" >/dev/null
codesign --force --sign - "$BUILD" >/dev/null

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
