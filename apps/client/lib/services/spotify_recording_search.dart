part of 'external_provider.dart';

/// A user decision can be retried once their selected recording is saved.
class SpotifyMatchChoiceRequired extends SourceException {
  SpotifyMatchChoiceRequired(this.track, List<Track> candidates)
    : candidates = List.unmodifiable(candidates),
      super(
        'Choose the recording to play for this Spotify song.',
        retryable: false,
        skipFallback: true,
        facts: const PlaybackFailureFacts.recordingChoiceRequired(),
      );

  final SourceReference track;
  final List<Track> candidates;
}

class _RecordingTerms {
  const _RecordingTerms(this.title, this.artist, this.durationMs);

  final String title;
  final String artist;
  final int durationMs;

  // Keep letters and digits from all scripts. Removing only separators
  // prevents an unrelated non-Latin recording from collapsing to an empty key.
  static final _separators = RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true);
  static String _key(String value) =>
      value.toLowerCase().replaceAll(_separators, ' ').trim();
  static final _artistTitle = RegExp(r'^(.+?)\s+[-–—]\s+(.+)$');
  static final _edition = RegExp(
    r'\s*(?:\(|\[|\s[-–—]\s)\s*(?:[^()\[\]]*\s)?(?:live|remix|edit|acoustic|instrumental|remaster(?:ed)?|karaoke|version|cover|sped up|slowed)\b[^()\[\]]*[)\]]?$',
    caseSensitive: false,
  );

  static _RecordingTerms? from(Map raw, {String? embeddedArtist}) {
    var title = _optionalString(raw['name'] ?? raw['title']) ?? '';
    var artist = _optionalString(raw['artists'] ?? raw['artist']) ?? '';
    final parts = _artistTitle.firstMatch(title);
    if (_key(artist) == 'unknown artist') artist = '';
    if (parts != null &&
        (artist.isEmpty ||
            _key(parts[1]!) == _key(artist) ||
            (embeddedArtist != null &&
                _key(parts[1]!) == _key(embeddedArtist)))) {
      artist = parts[1]!.trim();
      title = parts[2]!.trim();
    }
    if (title.isEmpty ||
        title.length > 300 ||
        artist.length > 300 ||
        _key(title).isEmpty ||
        _key(title) == 'untitled track' ||
        _key(artist) == 'unknown artist') {
      return null;
    }
    final durationMs =
        _integer(raw['duration_ms']) ??
        ((_integer(raw['duration']) ?? 0) * 1000);
    return _RecordingTerms(
      title,
      _key(artist).isEmpty ? '' : artist,
      durationMs,
    );
  }

  List<(Track, bool)> matches(
    String providerId,
    dynamic response,
    Set<(String, String)> attempted,
  ) {
    final rows = response is Map
        ? response['tracks'] ?? response['results']
        : response;
    if (rows is! List) return [];
    final matches = <(Track, bool)>[];
    final seen = <String>{};
    for (final raw in rows.take(8).whereType<Map>()) {
      final id = raw['id'];
      if ((id is! String && id is! int) ||
          id.toString().trim().isEmpty ||
          (raw['item_type'] != null && raw['item_type'] != 'track') ||
          raw['available'] == false ||
          raw['is_playable'] == false ||
          raw['streamable'] == false ||
          raw['preview_only'] == true ||
          attempted.contains((providerId, id.toString()))) {
        continue;
      }
      final upload =
          providerId == 'ytmusic-spotiflac' || providerId == 'soundcloud';
      final creditedArtist = _optionalString(raw['artists'] ?? raw['artist']);
      final candidate = from(raw, embeddedArtist: upload ? artist : null);
      if (candidate == null ||
          (artist.isNotEmpty && _key(candidate.artist) != _key(artist))) {
        continue;
      }
      final sameTitle = _key(candidate.title) == _key(title);
      if (artist.isEmpty && !sameTitle) continue;
      if (!sameTitle &&
          _key(candidate.title.replaceFirst(_edition, '')) !=
              _key(title.replaceFirst(_edition, ''))) {
        continue;
      }
      final timed = durationMs > 0 && candidate.durationMs > 0;
      final difference = (durationMs - candidate.durationMs).abs();
      if (timed && difference > 12000) continue;
      if (!seen.add(id.toString())) continue;
      final track = MornyeProvider.parseTrack(providerId, {
        ...raw,
        'name': candidate.title,
        'artists': creditedArtist ?? candidate.artist,
        'isrc': _optionalString(raw['isrc']),
      });
      final credited = !upload || _key(creditedArtist ?? '') == _key(artist);
      matches.add((
        track,
        artist.isNotEmpty &&
            credited &&
            sameTitle &&
            timed &&
            difference <= 3000,
      ));
    }
    return matches;
  }
}
