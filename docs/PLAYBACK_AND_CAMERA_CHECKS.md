# Playback and camera device checks

Use a test account and recordings you can play and export. Capture a
fresh diagnostic report before restarting the app. Record only the
version, provider, operation, stage, elapsed times and result. Keep private
links, account information and song identifiers out of the report.

## Playback

1. Upgrade from 0.71.1 with installed sources, including a disabled plugin.
   Launch offline, go online and check Music sources. Confirm Amazon Music
   2.3.26, Deezer 1.3.15, Tidal 1.2.25 and Qobuz 1.2.33 where installed.
   Verify settings, enabled state and preferred source survive a restart.
   Uninstalled sources stay uninstalled. Test a minor and a patch update,
   a major upgrade requiring review, a newer required runtime and a corrupt
   package. Confirm failed activation leaves a usable prior version.
2. Check an upgrade and a fresh installation on separate test devices.
   The upgrade should retain each existing provider session and may show
   individual prompts. On a fresh installation, start a request that needs
   verification. Cancel the prompt, retry and complete it. Confirm the
   request resumes once. Try the other three providers on the same device
   and endpoint. Confirm a linked device proceeds immediately when allowed
   and that a separate challenge goes to its owner.
   Reject expired or mismatched callbacks. Restart and check again. Play
   an authorized test recording through Qobuz and Tidal. For Amazon Music
   and Deezer, check catalog results, playback and import through a verified
   match on an enabled audio source. Check the label, time to audio and seek.
   Confirm clear feedback when no eligible audio source is enabled.

3. Play the previously failing Spotify playlist. In a test fixture, return
   HTTP 429 from Qobuz at checkAvailability. The same queue row should
   remain selected while another provider tries that recording. Start
   the next track immediately and confirm the cooling provider is skipped.
   A catalog 404 on one song should leave other songs eligible.
4. Search all sources for the same recording on two services. Check the
   grouped result, then compare a live recording, a remix and a cover.
   Verify that single-source results and repeats in a playlist stay intact.
5. Set **320 kbps or better**. Start a 160 kbps SoundCloud test recording.
   When a grouped result adds a verified Tidal or Qobuz copy, tap the row
   again. Check that the source count distinguishes audio and catalog-only
   services. A matching prepared FLAC or ALAC should win even without a
   reported bitrate. Check Now Playing, seek several times and confirm
   the same file plays without another transfer. Repeat with measured
   320 kbps audio, an ambiguous upload, a lower or unknown lossy bitrate
   and a timeout. Confirm the original plays when no upgrade qualifies.
   Check the quality events in Playback details. Try Next during file
   preparation and confirm late results cannot change the new song.
6. Try *Sewerslvt – inpeace* with sparse Spotify metadata. Check playback,
   a plausible recording choice or an explanation. Try Previous and Next
   while loading, during a failed attempt and after a choice is offered.

## Follow-up checks for the 0.71.0 reports

1. In All sources, search for *KENTENSHI – paranoia* and *siinamota – Young
   Girl A*. Compare the source count with individual catalogs. Open the count
   and select an entry. Check that the D'usse Jones collaboration and
   differently titled versions or uploads remain separate. Repeat with an
   entry missing its code and duration. Verify that a conflicting code or
   duration keeps a second version visible.
2. In a fixture, return a Qobuz availability 403, then a Tidal match and
   an unclassified resolve failure. Check that another eligible provider
   can play the Spotify queue entry. Exercise Qobuz's aggregate HTTP 400
   with a preferred quality and confirm one rejected request per load.
3. For legacy plugins, simulate Amazon reporting an unavailable
   recording or Deezer failing during preparation. Check for a verified
   alternative. With no alternate, count provider operations and player
   failures during native retries. Press Play and confirm a new attempt.
   Verify that changing songs cancels old work and that verification,
   rights restrictions and explicit stop requests are honored.
4. Compare time to player readiness and first audible audio separately.
   Capture a fresh report after a failed selection and inspect the method,
   failure origin, match events and final player result.

## Camera

1. Capture a short take from each of a remote Navidrome song, a prepared
   local file and a permitted online stream. Begin partway through the track.
   Pause, resume, seek and advance to another song. Check music in Photos
   against the actual section heard while recording, including silence.
2. Repeat at 0.75× and 1.5×. Check pitch and alignment for both tempo modes.
   The Apple toolchain fixture in `tools/check_camera_export.swift` exercises
   timeline behavior and the native HTTP response validator.
3. With a controlled source, exercise a full 200, a complete 206, a partial
   206 followed by a complete response to `Range: bytes=0-`, and a truncated
   or unavailable file. Confirm playback continues on a failed camera read.
   Keep the original take for retry. Verify that stream-only media cannot
   be copied through the camera path.

The desktop automated tests cannot demonstrate audibility on an iPhone.
Record live results and any remaining device-specific failures separately.
