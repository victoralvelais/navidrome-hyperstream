typedef CatalogMetadata = ({String title, String artist, int durationMs});

String? recordingCode(Object? raw) {
  if (raw is! String) return null;
  final code = raw.toUpperCase().trim().replaceAll('-', '');
  return RegExp(r'^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$').hasMatch(code) ? code : null;
}

bool sameCatalogRecording(CatalogMetadata? a, CatalogMetadata? b) {
  String normal(String text) =>
      text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  if (a == null ||
      b == null ||
      a.durationMs <= 0 ||
      b.durationMs <= 0 ||
      (a.durationMs - b.durationMs).abs() > 2000) {
    return false;
  }
  for (final pair in [(a.title, b.title), (a.artist, b.artist)]) {
    final text = normal(pair.$1);
    if (text.isEmpty ||
        text == 'unknown artist' ||
        text == 'untitled track' ||
        text != normal(pair.$2)) {
      return false;
    }
  }
  return true;
}

const bandcampSourceId = 'mornye:bandcamp';
const bandcampStreamOnlyMessage =
    'Bandcamp recordings are available for streaming. Manage your downloads on Bandcamp.';

/// Stable catalog identity. Playback URLs and credentials are resolved at use.
class SourceReference {
  const SourceReference({
    required this.sourceId,
    required this.trackId,
    this.albumId,
    this.artwork,
    this.isrc,
    this.catalogMetadata,
    this.alternates = const [],
    this.disc = 1,
    this.available = true,
  });

  final String sourceId;
  final String trackId;
  final String? albumId;
  final Uri? artwork;
  final String? isrc;
  // The containing Track already persists these fields in saved queues.
  final CatalogMetadata? catalogMetadata;
  final List<SourceReference> alternates;

  SourceReference withAlternates(List<SourceReference> matches) =>
      SourceReference(
        sourceId: sourceId,
        trackId: trackId,
        albumId: albumId,
        artwork: artwork,
        isrc: isrc,
        catalogMetadata: catalogMetadata,
        disc: disc,
        available: available,
        alternates: List.unmodifiable(matches),
      );
  final int disc;
  final bool available;

  bool get allowsDownload => sourceId != bandcampSourceId;

  String get identity => '$sourceId/$trackId';

  Map<String, Object?> toJson() => {
    'sourceId': sourceId,
    'trackId': trackId,
    'albumId': albumId,
    'artwork': artwork?.toString(),
    'isrc': isrc,
    if (alternates.isNotEmpty)
      'alternateRecordings': [
        for (final ref in alternates.take(12))
          if (ref.available && _persistableSource(ref.sourceId, ref.trackId))
            {'sourceId': ref.sourceId, 'trackId': ref.trackId},
      ],
    'disc': disc,
    'available': available,
  };

  static bool _persistableSource(String source, String track) =>
      RegExp(r'^mornye:[a-z0-9-]{1,50}$').hasMatch(source) &&
      RegExp(r'^[a-zA-Z0-9_-]{1,180}$').hasMatch(track);

  factory SourceReference.fromJson(
    Map<String, dynamic> data, {
    CatalogMetadata? catalogMetadata,
  }) {
    final source = data['sourceId'] as String;
    final track = data['trackId'] as String;
    if (source.isEmpty || track.isEmpty) throw const FormatException();
    return SourceReference(
      sourceId: source,
      trackId: track,
      albumId: data['albumId'] as String?,
      artwork: publicArtwork(data['artwork']),
      isrc: data['isrc'] as String?,
      catalogMetadata: catalogMetadata,
      alternates: [
        if (data['alternateRecordings'] case final List rows)
          for (final row in rows.take(12))
            if (row case {
              'sourceId': final String provider,
              'trackId': final String id,
            })
              if (provider != source &&
                  _persistableSource(provider, id) &&
                  recordingCode(data['isrc'] as String?) != null)
                SourceReference(
                  sourceId: provider,
                  trackId: id,
                  isrc: data['isrc'] as String?,
                  catalogMetadata: catalogMetadata,
                ),
      ],
      disc: (data['disc'] as int?) ?? 1,
      available: data['available'] as bool? ?? true,
    );
  }
}

String musicSourceName(String id) => switch (id) {
  'navidrome' => 'Navidrome',
  bandcampSourceId => 'Bandcamp',
  'mornye:spotify-web' => 'Spotify',
  'mornye:ytmusic-spotiflac' => 'YouTube',
  'mornye:soundcloud' => 'SoundCloud',
  'mornye:qobuz-web' => 'Qobuz',
  'mornye:tidal-web' => 'Tidal',
  'mornye:amazon' => 'Amazon Music',
  'mornye:deezer' => 'Deezer',
  _ when id.startsWith('monochrome-') => 'Monochrome',
  _ => 'Online',
};

/// Public media facts only. Resolved URLs and authorization never reach the UI.
class SourcePlaybackInfo {
  const SourcePlaybackInfo({
    required this.sourceId,
    this.format,
    this.codec,
    this.bitRate,
    this.bitRateEstimated = false,
  });
  final String sourceId;
  final String? format;
  final String? codec;
  final int? bitRate;
  final bool bitRateEstimated;

  String get label => [
    musicSourceName(sourceId),
    if (format != null &&
        const [
          'flac',
          'mp3',
          'm4a',
          'mp4',
          'aac',
          'opus',
          'ogg',
          'wav',
          'caf',
        ].contains(format!.toLowerCase()))
      format!.toUpperCase(),
    if (codec != null &&
        ['aac', 'alac', 'opus', 'vorbis'].contains(codec) &&
        codec != format?.toLowerCase())
      codec!.toUpperCase(),
    if (bitRate != null && bitRate! > 0 && bitRate! <= 10000)
      '${bitRateEstimated ? '≈' : ''}$bitRate kbps',
  ].join(' · ');
}

Uri? publicArtwork(Object? value) {
  final uri = value is String ? Uri.tryParse(value) : null;
  return uri != null &&
          uri.scheme == 'https' &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty &&
          !uri.hasQuery &&
          !uri.hasFragment
      ? uri
      : null;
}
