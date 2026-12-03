# Now Playing: E3

The user-supplied Flutter handoff is adapted into the existing Hyperstream
player. `features/player/e3_now_playing_part.dart` owns the screen composition;
`e3/` contains the album palette, artwork loader and visual components. The
handoff's demo controller and standalone app are not part of the application.
`PlaybackService` remains the only audio/queue/settings owner.

The portrait cover fills the width and fades into a blurred continuation of the
artwork behind the controls. The title, artist and library favorite sit near
the lower edge of the sharp cover. A plain caption below the artist identifies
the source and any known format and bitrate. Wide layouts place the artwork
beside the controls on the same background. Short windows and large text can
scroll.

The seek bar, playback controls and app volume sit above a row containing Close,
audio output, Queue and More. More shows a badge when the playback rate differs
from 1×.

More opens a single scrollable sheet. Tempo and pitch, Sleep timer and Rating
each have a detail view with a back button. Song actions appear directly in the
list, including Song Transitions next to Instant Mix for library tracks. The
sheet also provides remote save and its status, sharing, camera and playback
details.

Share audio file is the primary share action. On iOS it hands the system share
sheet a genuine file: library songs use Navidrome's `download` endpoint (the
account's download permission applies); available external recordings use the
enabled provider's own download, the same acquisition as Save to remote folder,
untranscoded and named by the format its bytes contain. Unavailable recordings,
disabled providers, refused downloads and other platforms are reported plainly.

Share cover image is the secondary option and captures only the cover/title card.
iOS uses the existing native file-share bridge and temporary sandbox, retaining
files for delayed receivers and reclaiming old exports after a day on a later
export. Windows saves a PNG into Downloads. No account details, stream URLs,
diagnostics or native output picker are included in the captured card.

Ambient orbit/drift, sheen and progress shimmer run only during ready playback.
Reduce Motion disables animation; high contrast or disabled glass effects omit
the aurora and reflected blur. Palette transitions last 800 ms unless motion is
disabled. Sliders use Flutter's accessible input handling and seek only when a
drag ends. Playback, source matching and import policies are unchanged.

Physical iOS animation performance, AirPlay presentation and native audio-file and
cover-image sharing still require device testing after installing the release.
