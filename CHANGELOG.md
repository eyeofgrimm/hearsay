# Changelog

All notable changes to Hearsay are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [1.0] - 2026-12-25

The first release.

### Added

- Transcribes one file or a whole batch on your own Mac, with whisper.cpp built in.
- Writes plain text, SRT or WebVTT, and never overwrites an existing transcript.
- Knows the 100 languages Whisper knows, or works out the language by itself.
- Downloads its own models (Base, Small, Large v3 Turbo), or takes a model file you already have.
- Can update itself. It asks once whether it may check for new versions, once a day. Nothing is installed until you click.

### Known limits

- Apple silicon only.
- Not notarized, so macOS asks you to confirm the first launch. The [README](README.md#install) has the steps.

[1.0]: https://github.com/eyeofgrimm/hearsay/releases/tag/v1.0
