# Signing

Hearsay is signed with one fixed, self-signed certificate, **Eye Of Grimm**, so macOS sees every version as the same app (docs/decisions.md, "Updates"). It isn't notarized. Without the certificate, `build.sh` signs ad hoc, and the app works the same.

## The certificate

Made on 2026-12-25 with `openssl`, for Grimm's apps from then on. SHA-1 fingerprint starts `70994541`, valid until 25 December 2036. Its private half is only in Grimm's login keychain.

**It holds the name only** (`CN=Eye Of Grimm`): anyone can read a certificate out of a signed app. That's why it wasn't made in Keychain Access, which fills in an email address.

- **Back it up:** Keychain Access > login > My Certificates, right-click Eye Of Grimm > Export, as a `.p12` with a password. Keep both in the password manager. If it's lost, macOS sees the next version as a different app.
- **On another Mac:** import that `.p12`. Never make a new certificate for a new Mac.

## The update key

Hearsay only installs an update signed with this key. **Whoever has it can put any program on every Mac that runs Hearsay or Sleight.** If it's lost, no installed copy can be updated again. It's the key Sleight already uses. The private half is in Grimm's login keychain and backed up; the public half is `SUPublicEDKey` in `Info.plist`, which is safe to publish.

Sparkle's tools are in `deps/sparkle/bin` after a build. `generate_keys -p` shows the public half; `generate_keys -f <file>` brings the key to another Mac.

## A release

1. Raise `CFBundleShortVersionString` (what people read) and `CFBundleVersion` (what Sparkle compares) in `Info.plist`, and give the version its own section in `CHANGELOG.md`. That section is what people see in the update window.
2. Commit, then `bash tools/release.sh`. It checks everything and writes the zip and `appcast.xml`.
3. Make a GitHub release tagged `v<version>` with **both files** attached, not as a draft or pre-release. Installed copies read `appcast.xml` from the latest release, so a release without it breaks checking until it's added.
