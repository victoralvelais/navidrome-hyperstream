# Navidrome Hyperstream

An iPhone-first music app with iPad and Windows support. Navidrome serves the
permanent library. The app embeds Mornye's extension runtime for external music,
keeps lossy downloads at their original quality, converts lossless audio to
MP3 at 320 kbps, and sends them to a saved remote folder.
Temporary source files are removed after each import attempt.

See [ROADMAP.md](ROADMAP.md) for the product plan. The first client prototype uses
Flutter to share application code across iPhone, iPad, and Windows. Reliability
and code that is easy to edit manually take priority over language familiarity.
The user has confirmed working playback on Windows and a sideloaded iPhone build.

## Development handoff

**0.72.0** adds shared device verification through Mornye 5.6.0 for
Qobuz, Tidal, Amazon Music and Deezer. All seven remote providers install
compatible stable minor and patch updates automatically. Only major upgrades
await review. Existing installations keep their provider identities.
New secure installations can share verification when the gateway allows it.

**0.72.1** checks the audio prepared by Tidal and Qobuz before playback.
Grouped search results distinguish catalog entries from audio sources.
Verify that a matching FLAC wins at 320 kbps or better and that SoundCloud
still plays when no upgrade is confirmed. The release tag and local record
identify the verified build.

On iPhone, check upgrade settings, shared verification, search groups and
fallback. Amazon Music and Deezer now supply catalog matches for playback
through an enabled audio source. Qobuz and Tidal prepare audio locally.

For packaged builds, use the annotated version tag to find the exact commit,
GitHub Actions run and attempt. The local release helper writes
`releases/latest.json` only after checking both platform packages.

- **Music sources** includes opt-in Amazon Music and Deezer, automatic plugin
  checks, installed versions and a preferred streaming quality.
  In All sources, tap a song to play or its source count to see catalog
  entries. Playback can try a verified copy if the chosen source fails
  before audio starts.
- **Camera** downloads the selected audio independently of player state and
  checks that a partial-content response contains the complete song. Keep
  original takes when soundtrack export needs a retry.
- Read the [source guide](docs/EXTERNAL_MUSIC.md), [native package notes](apps/client/packages/external_host/UPSTREAM.md)
  and [device checklist](docs/PLAYBACK_AND_CAMERA_CHECKS.md). Account details,
  signed URLs, verification grants and local delivery paths stay private.
- The [previous handoff](docs/history.md) contains older milestones, the
  Python import prototype, developer commands and historical validation.

## Local checks

Use Flutter 3.47.9 and Rust 1.99.0. The Flutter native build hook needs Cargo
on PATH. The Flutter installation on this PC is at `D:\Tools\flutter`.
From the repository root, run the following with Flutter on PATH.

```powershell
Set-Location apps/client
flutter pub get --enforce-lockfile
cargo +1.99.0 test --locked --manifest-path packages/external_host/rust/Cargo.toml
flutter analyze --no-pub
flutter test --no-pub
flutter run -d windows
```

## Release and open checks

[**0.72.2 build 109**](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52477831169)
is the latest verified delivery. It uses the same app code as 0.72.1 build 108.
The release command
`python tools/release.py build` runs the iOS build and checks in parallel
on two Intel Macs. Use `--serial-checks` for one Mac.
[Build measurements](docs/build-measurements.md) include the cache results
and Apple Silicon queue failures.

Follow the [release guide](docs/ios-github-actions.md). Review and integrate
the intended version into `main` and hand the full pushed SHA to a fresh Sol
worker for release from a clean checkout. Verify artifacts, checksums and
the version tag before delivery. Never release from this development checkout.

Live playback with verified provider sessions, Apple camera export and a
physical iPhone pass remain open. The [client guide](apps/client/README.md)
covers platform setup and the source tree.
