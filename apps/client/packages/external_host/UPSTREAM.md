# Mornye host adapter

Hyperstream embeds Mornye's Rust extension runtime at
[`fc3503a`](https://github.com/mornyeapp/Mornye/tree/fc3503a6bb840b60b73df3234f2052652e5660f4)
from [Mornye 5.6.0](https://github.com/mornyeapp/Mornye/releases/tag/v5.6.0).
The runtime version is independent of Hyperstream's app version. Keep the
native and Dart runtime versions aligned with the pinned dependency.

The JavaScript packages in `assets/catalog.json` come from the
[Mornye-Extension registry at 8070d64](https://github.com/mornyeapp/Mornye-Extension/blob/8070d641823881d863079b107b4b21914ec2c723/registry-unified.json).
The pins are Spotify Web 1.10.9, Amazon Music 2.3.26, Tidal 1.2.25, Qobuz 1.2.33,
YouTube Music 2.4.10, SoundCloud 1.0.16 and Deezer 1.3.15. All seven can
advance automatically to compatible stable releases within the reviewed major.
Installation checks the archive SHA-256, manifest identity, runtime version
and required features. `rust/src/adapter.js` adds methods at load time for
providers that use the original direct loader.

For shared device verification, Mornye must recognize the original package,
manifest and script. The host saves the checked archive with each generation
and installs it unmodified through Mornye's
[Backend](https://github.com/mornyeapp/Mornye/blob/fc3503a6bb840b60b73df3234f2052652e5660f4/rust_backend/crates/extensions/src/backend.rs).
It restores active packages on startup. In line with
[Mornye storage initialization](https://github.com/mornyeapp/Mornye/blob/fc3503a6bb840b60b73df3234f2052652e5660f4/lib/services/extension_storage_service.dart),
only fresh installations with a new key confirmed in secure storage opt in
to shared device identity. Preserve existing signed sessions and quota
identities across upgrades and rollbacks. Never infer fresh status from a
missing session or reset an identity to enable sharing.

The manager owns the provider
runtimes and signed sessions. The host calls registered methods through
`rust/src/managed_providers.rs` and keeps prepared contexts inside native code.

Spotify's manifest allows `itunes.apple.com` for its new podcast metadata
fallback. SoundCloud adds artist albums. Six packages, including Spotify, expose an
explicit/clean edition preference for equivalent search results. Spotify's
registry minimum is 4.3.0 and its manifest minimum is 4.2.3. Both run under the
embedded compatibility version 5.6.0.

HyperStream also ships its own Bandcamp extension for the fan-collection
Subsonic API. Its source is in `extensions/bandcamp`. Run
`python tools/package_bandcamp.py` from the repository root after editing
the source. This rebuilds the bundled archive and updates its SHA-256 in the
catalog. Installing it uses the same digest and manifest checks as installing
an upstream package. [Bandcamp API announcement](https://blog.bandcamp.com/2026/07/16/discover-improvements-and-subsonic-implementation/)

SoundCloud 1.0.16 uses its public web client bootstrap and direct SoundCloud media;
it does not declare a signed gateway session or user configuration. The adapter
retains exact upload IDs, adds playback-availability metadata, hydrates abbreviated
playlist records in their original positions and fails incomplete collections.
Playback refreshes track authorization and resolves progressive M4A/MP3, or uses
the original downloader for full HLS preparation. That downloader rejects previews,
checks HLS duration/end markers, supports byte ranges and initialization segments,
and remuxes only local files through the existing FFmpeg command pump. Downloads
request `aac_160` and use the actual returned M4A/MP3/Opus file extension before
Hyperstream's separate MP3 320/SMB import. No provider session or stream URL is
committed or stored in the playback queue. Long HLS-only sets can take longer to
start because they require preparation; the existing operation limits still apply.

YouTube Music 2.4.10 accepts regular YouTube video IDs as well as music searches.
General searches combine its general and Videos categories because creator
uploads may be omitted from the general response. The adapter retains creator
metadata and exact upload IDs, deduplicates category overlap, bounds the merged
list, and preserves specific category requests. The adapter applies upstream
explicit/clean ordering across the merged categories when available. The app
supplies relevance ranking.
The adapter reads pasted-video metadata synchronously, preserves repeated playlist
entries across continuation pages, and rejects interrupted pagination. Native
playback prefers direct M4A audio with the resolver's public request headers.
Video containers, Opus, and failed direct streams use the extension downloader
and a temporary AAC playback copy when needed. The new Preferred format setting
controls the extension downloader's Opus/M4A preference for staged playback and
imports. Imports use the downloaded audio for MP3 conversion.
The YouTube package does not declare the signed-session verification used by
Tidal/Qobuz; its optional token settings remain in Configure.

The new Amazon Music and Deezer packages provide search and recording
metadata. Their registered download methods cannot confirm clear audio
before transfer. The host reports them as catalog sources so playback
and imports can match the recording on an enabled audio source. The
pinned Qobuz and Tidal packages support private preparation through the
manager. Its internal fallback is disabled so HyperStream can verify
each alternative. A new shared package can install automatically even
when only its catalog is supported. Confirm that its audio path accepts
only authorized, unprotected media before enabling direct preparation.

The catalog lists the earlier shipped pins in each provider's
`previous_versions`, including Tidal 1.2.14 and 1.2.19. Earlier installations
remain usable while the new package is downloaded and validated. Settings,
enabled state, and source preferences use the same provider ID across versions.

The host uses Mornye's network permissions, QuickJS limits, encrypted storage,
signed sessions, file grants, cancellation and FFmpeg command registry. File
grants cover a single private staging directory, never an SMB share. Hyperstream
provides the FFmpegKit command pump, native player and final MP3/SMB delivery.
Provider manifests and their callback protocol stay unchanged. Hyperstream's
scoped authentication browser captures the pending callback scheme without
registering Mornye's scheme globally. The manager can report that a
device is already verified. Otherwise it identifies the owner of the
pending browser challenge. HyperStream validates the callback scheme,
owner and live state and asks the owner to finish verification. A bare
`grant=...` can be pasted against the live challenge. The original
requester must confirm authentication before the app resumes. Never log
verification values.

The runtime's Cargo workspace patches concern Android and Windows UNC paths.
This adapter currently targets iOS/Windows and gives the runtime only local app
storage; it does not access UNC paths. SMB remains in Hyperstream's existing
client. All resolved Cargo dependencies are pinned in `rust/Cargo.lock`.

## Build and replace

Install Rust 1.99.0 (`rustup toolchain install 1.99.0 --profile minimal`). On macOS,
also run `rustup target add --toolchain 1.99.0 aarch64-apple-ios
aarch64-apple-ios-sim x86_64-apple-ios`. Flutter's native asset hook builds the dynamic library
with `cargo +1.99.0 build --release --locked --target <target>` and bundles it into
the Windows distribution or iOS app framework. Native tests use `cargo +1.99.0
test --locked` inside `rust/`. Windows requires the Visual Studio C++ toolchain;
Apple builds require Xcode's SDK and libclang.
The hook supplies target-specific SDK and Clang arguments for QuickJS binding
generation, following Mornye's iOS build script. This keeps the header parser on
the iPhone or simulator SDK instead of the build host's macOS SDK.

To replace the runtime, change its Cargo dependency and rebuild this package and
the open-source app. The release workflow documents the complete build process,
including unsigned iOS packaging. No account data is needed to build or test.
Mornye and its linked libraries retain their licenses; the Hyperstream adapter
source is Apache-2.0. The combined dynamic library includes LGPL-3.0-only Mornye
code. Full notices are bundled in the app's open-source licenses screen and in
`apps/client/assets/licenses/EXTERNAL-NOTICES.txt`.

Generate notices from the locked graph with `tools/generate_external_notices.py`.
Package versions, source references, build configuration and the lockfile are
public; device keys, verification grants, provider settings and resolved audio
URLs are not repository configuration.
