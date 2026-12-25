# Decisions

What was decided for Hearsay, by Grimm, and why. Newest at the bottom.

## 2026-12-14 · Signing and notarizing

- **Hearsay isn't notarized,** for 1.0 and the foreseeable future. It was made for personal use first, and may be notarized later if there's a need. Cost: people open the first download through System Settings > Privacy & Security > Open Anyway, and Homebrew won't carry it.
- Ad hoc signing, decided the same day, was replaced on 2026-12-25 (below).

## 2026-12-14 · whisper.cpp is built in

- **The app carries its own `whisper-cli`,** from a pinned release checked against its commit, in one file that links only macOS. Nothing has to be installed first.
- **AVFoundation converts audio; ffmpeg is a fallback** for what macOS can't open, and optional.
- **Models live in `~/Library/Application Support/Hearsay/Models`,** never in the app: that would break its signature, and updates would wipe them.

## 2026-12-25 · TOOL 02

- **Hearsay is Grimm's TOOL 02.** It was 01 until Sleight took that number.

## 2026-12-25 · Before going public

- **No paths from the builder's Mac in the app.** whisper.cpp writes its source paths into its binary; `-ffile-prefix-map` cuts them. `tools/release.sh` refuses an app that has any.
- **Every file in the app is readable by every account on the Mac.** Some were readable only by the account that installed it.
- **The working notes for sessions stay out of git,** as in Sleight. Decisions live here instead.
- **The eye mark and the app icon are reserved,** not GPL, on Sleight's terms (THIRD_PARTY_NOTICES.md). Rejected: reserving the eye only; leaving both under GPL.

## 2026-12-25 · Updates

Built before the first release, because a copy without an updater has to be updated by hand once. Modelled on Sleight's.

- **Sparkle 2.11.0,** pinned and checked against its SHA-256 (`tools/fetch_sparkle.sh`).
- **A check at most once a day, and the user clicks to install.** It asks once, on the second launch, whether it may check. Closing the question counts as no.
- **A new version shows as a red line at the bottom of the window,** under the status text. It stays until that version is installed or skipped. Rejected: a row at the top (it moves everything down); Sparkle's window opening by itself (it interrupts).
- **The controls are in the Hearsay menu:** Check for Updates… and Check Daily. Rejected: a Settings window (it would hold nothing else); the About window.
- **The update window and its messages are Sparkle's own.**
- **Never in the middle of a transcription.** The line is hidden and the menu item is off while one runs. If the update window was already open, the install waits for the transcription to finish.
- **A check sends the version number and nothing about the user.** macOS would add their languages; Hearsay always sends "en".
- **One update key for Grimm's apps.** Hearsay refuses a list of versions that doesn't name it (`SURequireFeedBundleIdentifier`), so another app's list can't be passed off as its own.
- **The list is `appcast.xml`, attached to each GitHub release,** so a version and its entry are published together. It can't be reached while the repo is private. Never delete and remake the repo: installed copies look for updates there.

**Signed with a fixed certificate, "Eye Of Grimm"** (docs/signing.md), made for this and used for Grimm's apps from now on. Sleight keeps its own for the time being. Why not ad hoc: macOS would see every update as a different app and could ask for folder access again. Rejected: reusing Sleight's certificate.

**Tested** with two throwaway copies, a test key and a local server, on macOS 27:
- 1.0 found 1.1 without opening a window, installed it and reopened. The signature and the app's identity held.
- Refused: a list changed after signing, an unsigned list, a validly signed list for another app, and a download with one bit changed. After the failed download the line stayed.
- An install clicked during a (pretend) transcription waited, then went ahead when it ended.
- Not tested: folder permissions surviving a real update.
