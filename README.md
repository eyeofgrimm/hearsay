# Hearsay

What was heard, written down.

Hearsay is a small Mac app that turns recordings into text. Drop in voice notes, interviews or lectures, pick a folder, and it writes a transcript for each one. It runs [whisper.cpp](https://github.com/ggml-org/whisper.cpp) on your own machine, so nothing you record leaves your Mac.

By Grimm.

## What it does

- Transcribes one file or a whole batch: MP3, WAV, FLAC, M4A, video, and anything else ffmpeg can read.
- Writes plain text, SRT or WebVTT subtitles, and never overwrites an existing transcript.
- Knows the 100 languages Whisper knows, or works out the language by itself.
- Shows the file's real waveform passing through the scanner while the words appear as they're heard.
- Downloads its own models (Base, Small, Large v3 Turbo) and keeps them in its own storage.
- Lets you read and copy a finished transcript without leaving the app, and tells you when a batch is done.

## Requirements

- A Mac with Apple silicon, macOS 14 or later.
- Optional, for formats macOS can't open itself (WebM, AMR and the like): `brew install ffmpeg`
- To build: Apple's command line tools (`xcode-select --install`) and CMake (`brew install cmake`).

## Install

Download Hearsay from [Releases](../../releases), unzip it and move it to Applications.

Hearsay isn't notarized by Apple. It was made for personal use first, and may be notarized later if there's a need for it. Until then, macOS won't open it the first time:

1. Open Hearsay. macOS says it can't check it for malicious software. Click Done.
2. Open System Settings > Privacy & Security, scroll down and click Open Anyway next to Hearsay.
3. Enter your password. From then on it opens like any other app.

You do this once for each version you download yourself. Updates that Hearsay installs don't need it.

Or build it yourself (see below): a copy you build opens without any of this.

## Updates

The second time you open Hearsay, it asks whether it may check for new versions. If you say yes, it asks GitHub once a day. If you say no, it only checks when you choose Check for Updates… in the Hearsay menu, where you can also change your answer. A check sends Hearsay's version number, and GitHub sees your IP address, as any website does.

When there's a new version, a line at the bottom of the window opens the update. You see what changed, then choose to install it, skip it or be reminded later. Nothing is installed until you click, and never in the middle of a transcription.

Besides updates, Hearsay only connects to the internet to download a model you ask for.

## Build

```bash
bash build.sh
```

The first time, this builds whisper.cpp's command-line tool from a pinned release, which takes a minute or so, and downloads [Sparkle](https://sparkle-project.org), which installs updates. Both go inside the app, so nothing else needs installing. Then it compiles the app, assembles `Hearsay.app`, installs it in `~/Applications` and opens it.

## Where things go

- Transcripts: `~/Documents/Transcripts` by default. Change it, or set your own default, from the window.
- Models: `~/Library/Application Support/Hearsay/Models`, managed from the Models window.

## License

The code is [GPL-3.0](LICENSE). The eye mark and Hearsay's icon are not: if you share a modified version, replace them with your own. Details and credits are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

whisper.cpp and the Whisper models are MIT-licensed, by Georgi Gerganov and contributors, and OpenAI. Sparkle is MIT-licensed, by its contributors.
