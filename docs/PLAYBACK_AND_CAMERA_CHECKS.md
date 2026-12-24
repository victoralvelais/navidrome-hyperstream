# Playback and camera device checks

Use a test account and recordings you can play and export. Capture a
fresh diagnostic report before restarting the app. Record only the
version, provider, operation, stage, elapsed times and result. Keep private
links, account information and song identifiers out of the report.

## Playback

1. Upgrade a 0.70.2 installation with several providers installed, including
   Tidal 1.2.14. Try an offline launch, then go online and check for updates
   in Music sources. Verify all installed versions, enabled states, settings
   and the Spotify preference. Test a corrupt archive and a provider that
   fails to load in a fixture. Confirm the previous version still works
   after restart and the failure is visible. Uninstalled sources must stay
   uninstalled.
2. Install Amazon Music and Deezer separately. Verify each as prompted.
   Search for a known song, open a public album link and play a full
   recording that the provider makes available. Check the provider label
   in Now Playing and seek forward. Record startup time to audible music.
3. Play the previously failing Spotify playlist. In a test fixture, return
   HTTP 429 from Qobuz at checkAvailability. The same queue row should
   remain selected while another provider tries that recording. Start
   the next track immediately and confirm the cooling provider is skipped.
   A catalog 404 on one song should leave other songs eligible.
4. Search all sources for the same recording on two services. Check the
   grouped result, then compare a live recording, a remix and a cover.
   Verify that single-source results and repeats in a playlist stay intact.
5. Set preferred streaming quality to 320 kbps or better. Pick an eligible
   160 kbps SoundCloud recording with a verified higher-quality copy.
   Check the provider and actual quality shown after playback starts.
   Repeat with only the original available, with an ambiguous upload and
   after reopening the app. Seek several times and check the recording
   does not change during playback.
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
3. Complete verification, then simulate Amazon reporting an unavailable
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
