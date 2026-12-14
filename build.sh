#!/bin/bash
# Builds Hearsay.app from Hearsay.swift and installs it to ~/Applications.
# Run it again any time you change the source.
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install Apple's command line tools with: xcode-select --install"
  exit 1
fi

if ! command -v whisper-cli >/dev/null 2>&1; then
  echo "Note: whisper-cli isn't on your PATH. Install it with: brew install whisper-cpp"
fi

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
codesign --force --sign - "$BUILD" >/dev/null

echo "Installing to $DEST"
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto "$BUILD" "$DEST"
touch "$DEST"   # nudge Finder/Dock to pick up the new icon

echo "Done. Opening Hearsay…"
open "$DEST"
