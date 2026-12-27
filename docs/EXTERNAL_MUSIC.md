# External music

## Use

1. Open **Home > Music sources**. Install Spotify Web for catalog search and
   enable at least one audio source. Amazon Music, Deezer, Tidal, Qobuz,
   YouTube Music and SoundCloud can also be searched directly. Each package
   comes from a pinned location and must pass a checksum check.
2. HyperStream chooses among enabled audio sources automatically. The saved
   Spotify source is a preference. A rate limit (HTTP 429) pauses attempts
   on that service for 90 seconds. Playback looks for the same recording
   elsewhere, favoring sources on independent infrastructure. Temporary
   connection or server failures get a shorter cooldown. A missing song
   does not count against the service for the next song.
   If a Spotify audio source returns HTTP 401 or 403 before playback starts,
   another enabled source can independently match the song.
   A verification prompt, an explicit rights restriction, or a provider request
   to stop fallback ends that search. If identifier checks find no playable match,
   HyperStream can search eligible sources by title and artist. A single close
   match with a corroborating duration can play automatically. If Spotify only
   supplies a title, an exact title search can offer recordings for you to choose.
   When the recording is uncertain, tap **Choose recording** and select the edition or upload you
   want. HyperStream remembers that selection on this device for future plays
   of the same Spotify track. If a queued song fails, use Previous or Next to
   move through the queue in its current playback order. Imports use the preferred audio source.
   When search, playback or an import needs
   verification, its browser opens directly over the current screen. All-source
   searches instead show a Verify action for each affected source, so successful
   results remain usable without opening several verification flows. Complete
   verification to resume the action automatically. Concurrent requests share
   one browser; a cancelled or repeatedly rejected attempt does not reopen it.
   If the browser does not return automatically, copy the verification link/code,
   close the browser and use the paste dialog (also available as Paste
   verification on the provider card). A bare `grant=...` is supported. Codes
   expire quickly; close an expired attempt and retry the action. Pasting does not
   start a new challenge or change the chosen provider.
   Configure exposes the package's settings, including optional HTTPS endpoints.
3. The floating Search title bar is the text field, leaving more space for
   discovery and results. Tap the Online indicator to add online results
   alongside library matches; tap again to hide only the online results. The
   icon and label are gray when off and accent-colored when on, with no pill,
   background, border or checkmark. Keyboard focus is shown with an underline.
   Online searches all enabled sources by default. Hold it to choose All sources
   or one source from an anchored menu (right-click or Shift+F10 on
   Windows; an accessible source-selection action is also available). There is
   no separate source-selection field in unified search. Switching sources only
   refreshes online results. This device-local preference is saved securely and
   is independent of the audio provider chosen for Spotify. Online requests only run for a nonempty query while
   Online is enabled. Discovery remains visible when the query is empty.
   All/Albums/Songs filters apply across the displayed library and online
   sections. Artist results can come from the library or an enabled Bandcamp
   collection. Combined All results show
   a library preview with Show all library matches for expansion and pagination.
   Search songs/albums/playlists or paste a public music link.
   Pasted links: see "Paste a music link" below.
4. Open the collection and play it through the shared queue. Playlist order and
   repeat entries are retained. Each song has its own download control; the
   collection download imports one copy of each distinct recording.
5. Configure Home > Remote folder and choose a destination. Downloads in search,
   collection view and Now Playing use that saved folder, preserving lossy audio
   and converting lossless audio to MP3 320.
   Its Folder layout setting places new saves, from library songs and online
   sources alike, in `Album artist / Album` by default. The track artist is
   used when no album artist is reported; compilations reported as Various
   Artists stay together. Other presets are `Track artist / Album`, `Album
   artist`, `Album` and the earlier flat `No folders`. Missing names become
   `Unknown Artist`/`Unknown Album`, and unsafe characters are replaced. Missing
   folders are created inside the chosen folder. Filenames, ` (1)` collision
   suffixes and the no-overwrite publish are unchanged, and songs already sent
   are never moved. A running or retried import keeps the layout it was queued
   with.

Monochrome remains available as an optional built-in source. If enabled, it can
be selected alongside installed extensions in the Online source picker.

### Combined search and source badges

Songs and albums are each ranked across sources using title/artist matches,
query-word coverage and a smaller contribution from the provider's result order.
Exact matches rank ahead of loose matches; unavailable results are penalized.
This is metadata relevance, not audio similarity. Results appear incrementally
and can move as better matches arrive. At most three sources run concurrently,
with a 25-second deadline per source request; some providers time out sooner.
Changing the query, hiding Online or leaving search cancels outstanding work.

A slow or failed source does not remove other results. Its inline Retry or Verify
action reruns only that source. Verification browser time is excluded from the
request deadline. Pasted collections retain the source's order when opened.

Each result has a small source badge on its artwork, with the source name in its
tooltip/accessibility label. Spotify, SoundCloud, YouTube and Tidal use bundled
brand glyphs. Amazon Music, Deezer, Qobuz, Bandcamp and Monochrome use letter
marks. The badge identifies the catalog result. Now Playing identifies the
source that supplies audio. Sending a song to a folder still uses its original
catalog selection and import settings.

In **All sources**, tap a song to play or tap the source or version count
to select an individual catalog entry. The count includes catalog matches.
Hold the count to see which services can supply audio and which only list
the recording. A service that supports audio may still lack an eligible copy.
Single-source searches, pasted links, albums and playlists keep their own
entries and order.

Grouping compares full titles and artist credits, ignoring case and extra
spaces. Durations must agree within two seconds when both are known. Different
valid recording codes (ISRCs), artist credits or edition titles stay separate.
Album information can corroborate a missing duration. A title-and-artist-only
entry can appear in a single matching group when there is no competing version.
Those entries remain available for manual selection. Only enabled audio
providers with matching recording codes and corroborating title, artist and
duration can become automatic alternatives from the group.

### Playback details and quality

In **Home > Music sources > Preferred streaming quality**, choose **Auto**
(the default), **256 kbps or better**, **320 kbps or better** or **Lossless**.
The setting applies to playback and leaves import conversion settings alone.
With an explicit target, Spotify entries, SoundCloud tracks and grouped
results can check up to three eligible sources before playback. The recording
code, title, artist and duration must agree. HyperStream uses the first
confirmed copy that meets the target. Checks share up to six seconds for
catalog lookups and up to twelve seconds for preparing and inspecting files.
The player reserves time for the original source.

At **320 kbps or better**, a matching Tidal or Qobuz FLAC can take the place
of a 160 kbps SoundCloud stream. HyperStream checks the prepared audio and
plays the same file if it qualifies. FLAC and ALAC meet every quality target
even when the bitrate is unknown or below 320 kbps. For lossy files, the
audio stream's bitrate must meet the target. Container estimates and local
conversions do not count. If no upgrade is confirmed, the original remains
eligible.

The selected recording stays fixed once playback starts, including during
seeks and camera soundtrack capture. A saved manual recording choice takes
priority. Provider verification and stream-only restrictions still apply.

Now Playing shows the audio provider's colored icon and name; Spotify catalog
matches show the provider actually supplying audio. Your server songs show a
library icon and **Navidrome**, rather than implying the file is on the phone.
Known codec, format and kbps appear alongside the source. Files checked for a
quality upgrade reuse the result in Now Playing. Other prepared files are
checked in the background. Direct streams use provider-reported bitrate
when available. An **≈** marks a file-level estimate that can include artwork or
container overhead. Unknown bitrate stays absent, and bitrate is not a measure of
lossless compression quality or the original upload's quality.

If playback fails or the quality is lower than expected, open **Playback details**
and tap **Copy diagnostics**. You can also reach the report under
**Queue → Player info → Playback details** after recovery. Look for `quality`
events such as `below-target`, `quality-unknown` and `timeout`.

Copy the report before restarting. The last 80 events live only in memory.
Reports include stage labels, timing, provider versions, recognized failure
reasons and HTTP or native codes. They omit song names and IDs, account data,
addresses, paths, URLs and raw error text. Nothing is automatically uploaded.
Release builds include the app version. An unclassified error needs further
investigation.

For failed availability checks, `availability_failure_origin` distinguishes
a signed session check (`sessionPreflight`), a provider's returned response
(`providerResponse`) and a thrown host error (`hostCall`). Other failed
extension calls, including resolution and file preparation, report this as
`failure_origin`. A host error alone cannot identify which remote service
rejected a request. A cancelled search is reported as `cancelled` when no
other error was detected.

Reports also include operation numbers and known method names, plus temporary
recording numbers assigned in memory. A `match` event links Spotify's catalog
recording to `matched_recording` on its audio provider. Compare these numbers to
tell whether direct and matched selections resolve the same recording; the
numbers have no meaning outside that app session. The bounded identity map may
assign a fresh number to an old entry after 512 distinct recordings.

Qobuz resolution failures include sanitized `provider_failures` entries with
candidate ordinals, quality codes, recognized service codes and retry modes.
Unknown codes are reported as `UNRECOGNIZED`, never copied as arbitrary text.
The label `all-audio-providers-failed` describes the attempts inside Qobuz.
Other enabled HyperStream sources may still be able to play that recording.
An exhausted chain stops automatic player retries. Repeated native byte-range
requests for the same failed load reuse its terminal result. Pressing Play
again or completing verification starts a fresh attempt. Network interruptions
can still recover automatically. Errors are
scoped to their recording, so a different queued song's preload cannot overwrite
the current error. Selecting Spotify can match a different edition on the chosen
audio provider; success there does not guarantee that every direct result works.

### Amazon Music and Deezer

Install either source in **Home > Music sources** and complete verification
if requested. Search all sources or hold **Online** to search one catalog.
Amazon Music 2.3.26 and Deezer 1.3.15 supply catalog results. For playback
and imports, enable another audio source. HyperStream looks for the same
recording on that source. An unavailable match or a different edition may
require a choice. These versions cannot confirm unprotected audio before
a direct transfer. Earlier installed versions retain their original
capabilities until upgraded.

Qobuz 1.2.33 and Tidal 1.2.25 can prepare audio in private temporary storage.
A successful resolve means preparation can begin. Check the download and
player outcomes to confirm playback. All four packages support shared device
verification on a new installation with a new secure key. A second source
can reuse device verification when the gateway permits. Upgrading keeps
your existing provider identities. You can still receive a separate
prompt for each provider. Complete any prompt that appears to resume
the original action.

### Bandcamp

The Bandcamp extension plays music from your fan collection in HyperStream's
native queue. Install a build that includes Bandcamp, then open **Home > Music
sources > Bandcamp > Install**. The package ships with the app and is disabled
until you install it. Use the switch on its card to turn it off or back on.

1. Open Bandcamp's Fan Settings in your browser. In the **Subsonic** section,
   generate credentials for a music player. [Bandcamp Fan Settings](https://bandcamp.com/settings)
2. Open **Configure** on HyperStream's Bandcamp card, enter the generated
   credentials, and save. HyperStream stores these separately from the
   credentials for your Navidrome server.
3. In Search, turn on **Online**, hold it and choose **Bandcamp**, then search
   for an artist, album or song in your collection. Select a track to play it.

Bandcamp's Subsonic service is in beta. The collection available for native
streaming belongs to the fan account used during setup. An artist's public
catalog can contain additional releases. [Bandcamp's Subsonic announcement](https://blog.bandcamp.com/2026/07/16/discover-improvements-and-subsonic-implementation/)

For example, paste the public link to **Draining Love Story** in Search, then
choose **Open on Bandcamp**. The official page opens in a browser, where
Bandcamp handles listening limits and purchases. To add an owned track from
this album to HyperStream's native queue, find it through the collection
search instead. **Search public Bandcamp catalog** opens Bandcamp's public
search for the same words. The extension supports streaming. Purchases and downloads
are available through Bandcamp. [Sewerslvt's album](https://sewerslvt.bandcamp.com/album/draining-love-story)

An enabled Bandcamp collection can also supply audio for a Spotify selection.
HyperStream checks for a unique matching recording identifier (ISRC) in the
collection. Its usual title, artist and duration matching can also apply when
the identifier lookup misses. A Spotify playlist can include tracks that the
fan account does not own.

The development checks installed the bundled package through Music sources,
exercised the source selector and public-link actions, and queued a track
using Sewerslvt fixture metadata. The local HTTP proxy returned the requested
range of generated audio with HTTP 206. Live authenticated playback from an
owned Bandcamp release and physical
iPhone playback still need verification.

### SoundCloud

Install SoundCloud in Home > Music sources, then hold Online in Search and choose
SoundCloud. Search uploads, remixes, albums and playlists, or paste a public link.
Use the shared player and the same song/collection download controls to send
audio to your saved Remote folder. No new server or gateway verification is
required by this pinned extension, and it has no account configuration fields.

Native playback streams a full progressive M4A/MP3 when available. HLS-only
uploads are downloaded and remuxed privately before playback; long DJ sets may
take longer to start and remain subject to execution/transfer time limits. Opus
fallbacks use the existing temporary AAC playback conversion. The import path
keeps lossy AAC/MP3/Opus/Vorbis audio packets without re-encoding. Codec detection
uses the downloaded audio, not its filename: AAC in M4A is preserved, while ALAC
in M4A is lossless and converts to MP3 320. Bitrate is not increased artificially.

Preview-only, blocked and nonstreamable uploads are marked unavailable when the
provider exposes that status and rechecked at acquisition. A set with missing
records fails rather than silently importing a shortened or reordered playlist.
Repeated entries remain in playback and are imported once per upload. Provider
availability can change; the extension uses SoundCloud's web interfaces, not a
Hyperstream-hosted official API application.

Validation: live search, public-link identity, complete AAC HLS download, duration
and local MP3 320 conversion passed on Windows. Automated tests cover ordering,
missing records, playback resolution, unavailable uploads and import routing.
Verify iPhone playback/seek/lock-screen behavior and an actual Send to folder on
your device; the automated checks do not access personal remote destinations.

Songs download into a private temporary directory. Lossless audio converts with
LAME to stereo 44.1 kHz MP3 at 320 kbps. Supported lossy audio is remuxed with
stream copy, preserving codec, sample rate and channels. Every output undergoes
duration and audio validation before publication; MP3 conversions also verify
320 kbps. Title, artist, album, track/disc number and ISRC are written as tags.
Artwork is included where supported; failed artwork retries with audio only.
Publication uses the existing SMB temporary-file, size-check and rename flow.
Existing filenames get numbered alternatives. Temporary source and conversion
files are cleaned after each attempt. Navidrome indexes delivered files through
its configured library scan when the selected destination is in its music path.

## Transfer behavior

Album downloads run sequentially and continue independently of the initiating
page. Success produces the existing quiet completion notification or an in-app
message. A failure stops the album and exposes the remaining-song retry in Music
sources. Confirmed songs are omitted from that retry.

iOS quiet background time remains limited. If it expires, an explicit retry can
use iOS activity. Screen-off acceptance needs testing on a device. Force-quitting
ends the transfer and clears in-memory batch progress. An uncertain rename
acknowledgment requires checking the destination before starting another import.

Provider settings use the existing protected device storage. External artwork
uses an independent unauthenticated HTTP client. Playback stores catalog IDs and
public cover references, then resolves audio URLs through the configured source.
Navidrome scrobbling, favorites and server-playlist actions apply to library tracks.

## Extension runtime and playback

After a playback error, Play, automatic recovery or choosing another song releases
the native player and renews the local external-stream session before loading.
Retries preserve the queue, selected song, position, shuffle order, repeat,
volume and tempo. Pause or changing the queue still wins over pending recovery.
A native error releases an unfinished load immediately, so the serialized retry
can reach its reset even if the original native load never finishes.
The old listener's requests are canceled; late resolutions cannot evict new
streams or overwrite their status, and late prepared files are cleaned up.
Bad stream URLs are evicted, while normal native seek/preload cancellations
retain prepared audio. A pending verification for one service does not block
unrelated sources. Recovery remains bounded and cannot make an unavailable
recording or rejected provider session playable.

If Qobuz exhausts its audio routes with HTTP 400, an older Amazon plugin reports an
unavailable recording during preparation, or an older Deezer plugin returns an unclassified
preparation error without an HTTP status, HyperStream can check for another
copy. It can request missing catalog details once, within two seconds and the
remaining playback budget. A confirmed ID and compatible metadata let it
check known alternatives first. A matched Tidal recording that fails to
resolve without a classified reason or HTTP status can also yield to the next
eligible source. Verification, session preflight failures, explicit provider
stops and licensing restrictions still take precedence. A short quality
check timing out leaves the full playback attempt available.

### Plugin updates

The [reviewed catalog](../apps/client/packages/external_host/assets/catalog.json)
includes Spotify Web 1.10.9, Tidal Web 1.2.25, Qobuz Web 1.2.33, YouTube Music
2.4.10, SoundCloud 1.0.16, Amazon Music 2.3.26 and Deezer 1.3.15. Bandcamp
1.0.0 ships as a local asset and updates with the app.

HyperStream checks installed remote providers at startup and hourly while
running. Installing a source also triggers a check for that provider. Use
**Home > Music sources > Check for updates** to check immediately. Installation
remains opt-in. Updates keep enabled state, settings and preferred sources.

The app automatically installs stable minor and patch releases in each
provider's reviewed major version, including Amazon Music and Deezer. Only
a new major version in the official registry awaits compatibility review.
If a plugin requires a newer embedded Mornye runtime, Music sources shows
the required version. That update needs a HyperStream build with a compatible
runtime. The four shared verification providers use Mornye's package
manager to preserve the original archive identity. See the
[native package notes](../apps/client/packages/external_host/UPSTREAM.md).

The host verifies the package checksum, identity, runtime requirements
and the provider functions used by the adapter before activation. A rejected
package leaves the installed version in place. If an activated package fails
its integrity or runtime checks on load, the host tries the previous working
version and avoids reinstalling the failed version. A temporary outage or
an unavailable recording is handled through playback fallback.

The native host is pinned to Mornye 5.6.0's runtime and retains its feature gates,
network permissions, encrypted extension storage, signed sessions, cancellation
and temporary file grants. Hyperstream's app version remains independent.

The Dart adapter runs native calls in worker isolates. Its FFmpegKit command
pump supports extension media preparation. Spotify playback tries a saved recording
choice first. Otherwise, it checks identifiers across enabled audio sources before
searching by title and artist. Both passes share the playback time limit.
The host preflights signed sessions before matching, streaming or downloading.
Verification failures retain the audio provider's identity even when the queue
fails before its first song loads. Successful verification resumes that song;
pause, queue changes and account changes prevent an old callback from restarting
playback. Imports release transfer resources before verification and retry only
the unconfirmed song, with a fresh background grant. A screen-off request waits
until the app is foregrounded before presenting its browser.

Playback queue entries contain stable source identities. A per-launch loopback
listener resolves audio when the native player requests it, forwards range
requests for seeking, and retries URL resolution once after an expired-link
response. Segmented responses use the extension downloader and may wait for
media preparation before playback begins. Prepared audio is temporary; app-side
stream resolution is not a persistent offline library.

YouTube searches merge YouTube Music's general and Videos categories. General
results alone can omit creator mashups and edits that lead the Videos category.
The adapter interleaves the two bounded result sets, removes duplicate upload IDs
and retains distinct uploads and albums; the shared search then ranks by relevance.
Creator names need not match the artists named in a mashup's title. Search still
uses YouTube Music's index rather than unrestricted YouTube video search.
Pasted videos keep their exact upload ID, uploader, title and available
thumbnail/duration. Native playback prefers M4A and forwards only the resolver's
public User-Agent, Origin and Referer headers. If a direct link remains blocked,
the package downloader tries its supported paths. Opus/WebM/Ogg playback copies
are converted to AAC for the native players, so fallback playback may take longer
to start. Imports keep the original lossy audio without another lossy encode,
using the acquired source file rather than the temporary playback copy. There is no
signed-session Verify button for YouTube; optional token settings use Configure.

YouTube collection pagination retains repeated uploads and fails if a page is
missing or the continuation chain loops/exceeds its bound. A failed page is not
silently treated as a complete downloadable playlist.

Installed packages, the host's encrypted store and temporary media live in app
storage. The encryption key and source selection use the existing protected
device store. Remote-folder and Navidrome credentials are never passed into an
extension. Its file grant covers one private staging directory; Hyperstream
alone publishes the validated MP3 to SMB.

Build details, source revisions, licensing and replacement instructions:
[native host](../apps/client/packages/external_host/UPSTREAM.md).

Earlier live checks returned Spotify, Tidal and YouTube metadata, resolved a direct
YouTube M4A URL, and reached Qobuz's verification requirement.
End-to-end gateway verification, provider audio, actual iPhone
playback and remote delivery still need user acceptance. Service availability is
controlled by the provider and gateway. Automatic source selection applies
to playback. Imports still use the preferred source. Durable import recovery
and library-index confirmation remain future work. See the
[device checklist](PLAYBACK_AND_CAMERA_CHECKS.md) for the remaining checks.

## Existing shared import pipeline

`MusicProvider` defines search, album lookup, stream resolution and download.
`MonochromeProvider` implements the tracks API. `SourceReference` identifies the
provider/endpoint and recording in the shared track model. `SourceImports` owns
sequential batch delivery and uses `AudioFileShare`, `Mp3Converter` and
`RemoteTransfer` for download, processing and SMB publication.

The original built-in Monochrome adapter is retained alongside the new host.

The adapter follows the observed [Monochrome tracks API](https://github.com/monochrome-music/monochrome/blob/e677a8fd65ea53aeb7db51911120b7b3529ce058/js/tracks-api.js).
Future extension work draws on the [Mornye extension registry](https://github.com/mornyeapp/Mornye-Extension).

## Research preceding the 0.56.0 implementation

The user identifies Mornye as their current acquisition workflow and reports
stability problems with Monochrome. Prioritize Mornye-compatible extensions for
the next implementation milestone. The following review checked Mornye revision
`45df9860661e9c4e731ef26a60c44b2b5d8cf125` and its registry revision
`e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555` on November 16, 2026.

The registry already supplies package locations, versions and SHA-256 digests.
Its JavaScript catalog includes the providers below. Hyperstream can discover
them through that registry. The user can choose providers within the app once
the extension host is implemented. [Registry](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/registry.json)

| Extension | Reviewed version | Declared role |
| --- | --- | --- |
| Spotify Web | 1.10.6 | Catalog metadata |
| Apple Music | 1.4.17 | Catalog metadata and lyrics |
| Tidal Web | 1.2.14 | Catalog metadata and downloads |
| Qobuz Web | 1.2.27 | Catalog metadata and downloads |
| Amazon Music | 2.3.19 | Catalog metadata and downloads |
| Deezer | 1.3.11 | Catalog metadata and downloads |
| SoundCloud | 1.0.15 | Catalog metadata and downloads |
| YouTube Music | 2.4.7 | Catalog metadata and downloads |

Mornye runs extension JavaScript in QuickJS through its Rust backend. The host
implements networking, per-extension storage, file operations, conversion,
authentication and session APIs. Hyperstream needs a tested host contract for
the selected packages. [Runtime](https://github.com/mornyeapp/Mornye/blob/45df9860661e9c4e731ef26a60c44b2b5d8cf125/rust_backend/crates/extensions/src/runtime/vm.rs),
[extension API](https://mornye.com/docs)

Catalog selection and audio acquisition have separate priorities. Mornye checks
recording identity during cross-provider matching and uses the selected provider,
availability, health and failure type when considering fallback. Its catalog
metadata can therefore originate from a different service than the audio.
[Download orchestration](https://github.com/mornyeapp/Mornye/blob/45df9860661e9c4e731ef26a60c44b2b5d8cf125/rust_backend/crates/extensions/src/backend/downloads.rs),
[identity validation](https://github.com/mornyeapp/Mornye/blob/45df9860661e9c4e731ef26a60c44b2b5d8cf125/rust_backend/crates/extensions/src/backend/downloads/matching.rs)

The reviewed Amazon, Tidal, Qobuz and Deezer packages declare signed sessions
against the same gateway. Implement the host's browser verification, callback,
grant exchange and protected session storage before claiming compatibility.
Hyperstream access to that gateway still requires live verification. Tidal and
Qobuz also expose optional custom download endpoints in their manifests.
[Amazon manifest](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/sources/amazon/manifest.json),
[Tidal manifest](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/sources/tidal-web/manifest.json),
[Qobuz manifest](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/sources/qobuz-web/manifest.json),
[Deezer manifest](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/sources/deezer/manifest.json)

Streaming needs an explicit compatibility check. Some packages implement the
file-download contract and return no value from `getDownloadUrl`. Replace the
current synchronous `streamUri` assumption with asynchronous provider resolution
that can carry headers, expiry and supported stream formats. Test each provider's
playback path, then connect its acquisition output to MP3 conversion and SMB
delivery. [Amazon download contract](https://github.com/mornyeapp/Mornye-Extension/blob/e9d2499688f77d8cbc224c1c1a1fe2ccfdb94555/sources/amazon/index.js)

The next implementation sequence is registry/package management, the required
JavaScript host APIs and verification flow, catalog/acquisition selection with
strict recording matching, then shared-player streaming and remote import
acceptance. Endpoint uptime and full package compatibility remain unverified.

## Verification

- Automated provider tests cover catalog parsing, incomplete albums, source IDs,
  protected settings, sanitized failures and partial-download rejection.
- Playback tests cover shared tempo/transport, restored external identities and
  isolation from Navidrome listening history. Widget tests exercise online search,
  album navigation and playback in light/dark themes with enlarged text.
- Import tests cover partial-album retry, uncertain publication, concurrent
  requests and account changes. Existing SMB tests cover collision-safe delivery.
- The Windows native integration check generates synthetic FLAC, converts it to
  MP3 320, and verifies duration, metadata and attached artwork. CI builds both
  platform packages with the pinned audio conversion dependency.

On an iPhone, verify external playback and seeking, lock-screen controls, tempo,
camera playback, individual/album transfers, metadata/artwork in Navidrome after
scanning, and quiet-timeout retry. Check the same folder before retrying any
publication reported as uncertain.

Native license texts ship in Open-source licenses. Windows also includes the
audio bundle's `licenses` directory beside the executable. The native bundle
versions and source references appear in those notices.

## Paste a music link

Entry points: the normal Search field (`LibrarySearch`, whether Online is on or
off) and the Online Music page (`ExternalMusicPage` without a collection). Both
render `MusicLinkResult`; parsing lives in `services/music_link.dart`.

- A recognized link opens through its owning source only, even when Online is
  off or another source is selected. Online and the saved source choice are not
  changed, so the next text query behaves as before.
- Links are never sent to Navidrome or unrelated sources as search text. Any
  URL is handled as a link; scheme-less text counts only for the hosts below.
- Playlist add-song pickers stay library-only and say links can't be added.
- A song shows its identity and Play. An album or playlist shows identity,
  songs in provider order (repeats kept, unavailable songs marked) and Play,
  which queues every playable entry and starts at the first playable one.
  Tapping a row starts there.
- Pasting, editing or loading never changes playback. Play first resolves the
  chosen song through the normal playback cache (for Spotify, including the
  audio-source match); only then is the queue replaced. A failure, an edit or
  a new link while starting leaves the current queue playing.
- Short links are expanded with redirects that must stay on the same
  service's hosts (max 4 hops, 10 s). Anything else (HTML/app handoff, other
  hosts) asks for the full link.

| Service | Recognized links | Notes |
| --- | --- | --- |
| Spotify | `open.spotify.com` / `play.spotify.com` `track`, `album`, `playlist` (with `intl-xx`, `embed`, `?si=`); `spotify:track:…` URIs; `spotify.link`, `spotify.app.link` short links | Needs an audio source for playback. Short links depend on Spotify answering with an HTTP redirect (not verified live). Artists, shows and episodes are unsupported. |
| Bandcamp | Artist pages on `{artist}.bandcamp.com`, including `/music`, `/track/{slug}` and `/album/{slug}` | **Open on Bandcamp** opens the official page in a browser. Use collection search for native playback. |
| Amazon Music | Regional Music storefront links for tracks, albums and playlists, including an album link with `trackAsin` | Keeps the selected song and region. |
| Deezer | `www.deezer.com` track, album and playlist URLs with optional locale, plus `link.deezer.com` and `deezer.page.link` | Short links require a redirect to a supported Deezer link. |
| Qobuz | `open.qobuz.com` / `play.qobuz.com` `track`, `album`, `playlist`; `www.qobuz.com/{locale}/album/{slug}/{id}` and `/playlists/{slug}/{id}` | May require verification. |
| Tidal | `tidal.com`, `listen.tidal.com`, `desktop.tidal.com` `[/browse]/track|album|playlist/{id}[/u]`; `embed.tidal.com/tracks/{id}` | Videos, mixes and artists are unsupported. May require verification. |
| SoundCloud | `soundcloud.com`, `www.`, `m.` `/{user}/{track}` and `/{user}/sets/{name}`; `on.soundcloud.com/{code}` short links | Tracking and private-link tokens are dropped; private uploads, profiles and likes are unsupported. Short links must redirect to a public link. |
| Monochrome (built-in, optional) | `monochrome.st` (current official frontend) and `monochrome.tf`, with or without `www.`: `/album/{id}`, `/album/tracks|mono|monochrome/{id}`; `tracks.monochrome.st/releases/{id}` | Albums only. A pasted album keeps the API's track order and repeated entries; normal Monochrome browsing still sorts by disc/track and rejects repeated IDs. They are fetched with `GET /releases/{id}` from the configured endpoint, never the pasted host. Song links get clear feedback: the [tracks API](https://github.com/monochrome-music/monochrome/blob/e677a8fd65ea53aeb7db51911120b7b3529ce058/js/tracks-api.js) has no song lookup (`/track/{id}` is stream-only). Playlist and user-playlist links get feedback too, because there is no playlist endpoint. So do `/album/t/…` and `/album/apple/…` links, which come from other catalogs. An unprefixed `/album/{id}` is tried against the tracks catalog, and if the lookup fails the album shows as unavailable. Self-hosted Monochrome hosts are not recognized. |
| YouTube / YouTube Music | `watch?v=`, `youtu.be/`, `shorts/`, `live/`, `embed/`, `playlist?list=`, `music.youtube.com/browse/{album}` | A link with both `v` and `list` opens the video. |

Feedback: unsupported sites, unsupported link kinds, non-HTTPS or credentialed
links, disabled sources (with a Music sources action), Spotify without an audio
source, private/empty collections, timeouts and provider failures each show a
short message; Retry is offered where it can help.

Limits: only the starting song is checked before the queue changes; later songs
fail individually as in other queues. Collections load whole (no paging).

