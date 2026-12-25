#!/bin/bash
# Makes a Hearsay release: the app, checked, in a zip, and the signed list of versions that tells
# installed copies about it (docs/decisions.md, "Updates").
#
#   bash tools/release.sh
#
# Output: build/release/Hearsay-<version>.zip and appcast.xml. Before running it, raise both version
# numbers in Info.plist and add the version to CHANGELOG.md. It stops if any check fails.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO="https://github.com/eyeofgrimm/hearsay"
CERT="Eye Of Grimm"   # docs/signing.md
APP="build/Hearsay.app"
OUT="build/release"
BIN="deps/sparkle/bin"

fail() { echo "✗ $*" >&2; exit 1; }
ok()   { echo "✓ $*"; }
info() { plutil -extract "$1" raw -o - "${2:-$APP/Contents/Info.plist}" 2>/dev/null || true; }

if [ -n "$(git status --porcelain)" ]; then
  echo "! Uncommitted changes: this zip won't match any commit."
fi

# A released version never changes, and Sparkle compares build numbers: if that doesn't go up,
# installed copies see nothing new.
VERSION="$(info CFBundleShortVersionString Info.plist)"
BUILD="$(info CFBundleVersion Info.plist)"
[[ "$BUILD" =~ ^[0-9]+$ ]] || fail "CFBundleVersion must be a whole number, not '$BUILD'"
if tag="$(git rev-parse -q --verify "v$VERSION^{commit}")" && [ "$tag" != "$(git rev-parse HEAD)" ]; then
  fail "$VERSION is already released. Raise both version numbers in Info.plist."
fi
previous="$(git tag --list 'v*' --sort=-v:refname | grep -vx "v$VERSION" | head -1 || true)"
if [ -n "$previous" ]; then
  previous_build="$(git show "$previous:Info.plist" | plutil -extract CFBundleVersion raw -o - -)"
  [ "$BUILD" -gt "$previous_build" ] || fail "The build number ($BUILD) must be higher than in $previous ($previous_build)"
fi
ok "Version $VERSION, build $BUILD${previous:+ (after $previous)}"

# The update window shows this version's part of CHANGELOG.md.
NOTES="$(awk -v v="[$VERSION]" '/^## /{on = ($2 == v); next} /^\[[^]]*\]: /{next} on' CHANGELOG.md \
  | sed -E "s#\]\(([A-Za-z_./-]+\.md)#](${REPO}/blob/v${VERSION}/\1#g")"
grep -q '[^[:space:]]' <<<"$NOTES" || fail "CHANGELOG.md has nothing under [$VERSION]"
if grep -qF ']]>' <<<"$NOTES"; then fail "CHANGELOG.md's text for $VERSION contains ]]>, which would break appcast.xml"; fi
ok "Release notes found in CHANGELOG.md"

echo "Building…"
mkdir -p build
bash build.sh --no-install >build.log 2>&1 || fail "The build failed. Log: build.log"
mkdir -p "$OUT"; mv build.log "$OUT/build.log"

# An ad hoc release would look like a different app to macOS after each update.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
for part in "$APP" "$APP/Contents/MacOS/whisper-cli" "$SPARKLE" "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app"; do
  details="$(codesign -dv --verbose=2 "$part" 2>&1)"
  grep -q "^Authority=$CERT$" <<<"$details" || fail "$part isn't signed with $CERT"
done
codesign --verify --deep --strict "$APP" || fail "The app's signature doesn't verify"
ok "Signed with $CERT; signature verifies"

# Nothing from this Mac in the app (tools/build_whisper.sh, -ffile-prefix-map).
if grep -rqaF "$HOME" "$APP"; then fail "The app contains paths from this Mac ($HOME)"; fi
ok "No paths from this Mac"

# A copy released with a wrong address or key can never be reached by an update again.
[ "$(info CFBundleShortVersionString) $(info CFBundleVersion)" = "$VERSION $BUILD" ] || fail "The built app has another version"
[ "$(info SUFeedURL)" = "$REPO/releases/latest/download/appcast.xml" ] || fail "Wrong update address: $(info SUFeedURL)"
my_key="$("$BIN/generate_keys" -p)" || fail "No update key in the keychain (docs/signing.md)"
[ "$(info SUPublicEDKey)" = "$my_key" ] || fail "SUPublicEDKey isn't the public half of the update key in the keychain"
ok "The app trusts the update key in the keychain"

# Without this Mac's file attributes. Then unpacked again: check what people get, not what went in.
ZIP="$OUT/Hearsay-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"
CHECK="$OUT/unzipped"
rm -rf "$CHECK"; mkdir "$CHECK"
ditto -x -k "$ZIP" "$CHECK"
codesign --verify --deep --strict "$CHECK/Hearsay.app" || fail "The app in the zip doesn't verify"
rm -rf "$CHECK"
ok "The app inside the zip verifies"

# The list installed copies read. It only holds the newest version. The zip is signed, and so is
# the list; an app refuses either if it was changed.
FEED="$OUT/appcast.xml"
zip_signature="$("$BIN/sign_update" "$ZIP")" || fail "Couldn't sign the zip with the update key"
cat > "$FEED" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Hearsay</title>
    <sparkle:bundleIdentifier>$(info CFBundleIdentifier)</sparkle:bundleIdentifier>
    <item>
      <title>$VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(info LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <description sparkle:format="markdown"><![CDATA[
$NOTES
]]></description>
      <enclosure url="$REPO/releases/download/v$VERSION/$(basename "$ZIP")" type="application/octet-stream" $zip_signature/>
    </item>
  </channel>
</rss>
XML
"$BIN/sign_update" "$FEED" >/dev/null || fail "Couldn't sign appcast.xml with the update key"
xmllint --noout "$FEED" || fail "appcast.xml isn't valid XML"
"$BIN/sign_update" --verify "$FEED" >/dev/null || fail "appcast.xml's signature doesn't verify"
ok "appcast.xml signed"

echo
echo "Hearsay $VERSION, commit $(git rev-parse --short HEAD)"
echo "$ZIP"
echo "SHA-256 $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
echo "$FEED"
echo
echo "Attach both files to the GitHub release v$VERSION, and publish it as the latest release:"
echo "installed copies only look at the latest one."
