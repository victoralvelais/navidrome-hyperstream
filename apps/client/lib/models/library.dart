import 'source_reference.dart';

class Artist {
  const Artist({
    required this.id,
    required this.name,
    this.coverArt,
    this.albumCount = 0,
  });
  factory Artist.fromJson(Map<String, dynamic> json) => Artist(
    id: json['id'] as String,
    name: json['name'] as String? ?? 'Unknown artist',
    coverArt: json['coverArt'] as String?,
    albumCount: (json['albumCount'] as num?)?.toInt() ?? 0,
  );
  final String id;
  final String name;
  final String? coverArt;
  final int albumCount;
}

class Album {
  const Album({
    required this.id,
    required this.name,
    required this.artist,
    this.coverArt,
    this.songCount = 0,
    this.starred = false,
  });

  factory Album.fromJson(Map<String, dynamic> json) => Album(
    id: json['id'] as String,
    name: json['name'] as String? ?? 'Untitled album',
    artist: json['artist'] as String? ?? 'Unknown artist',
    coverArt: json['coverArt'] as String?,
    songCount: (json['songCount'] as num?)?.toInt() ?? 0,
    starred: json['starred'] != null,
  );

  final String id;
  final String name;
  final String artist;
  final String? coverArt;
  final int songCount;
  final bool starred;
}

class Track {
  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.albumArtist,
    this.number,
    this.coverArt,
    this.starred = false,
    this.addedAt,
    this.lastPlayedAt,
    this.playCount = 0,
    this.invalidActivityDates = false,
    this.albumId,
    this.artistId,
    this.container,
    this.bitRate,
    this.userRating = 0,
    this.genres = const [],
    this.year,
    this.source,
  });

  factory Track.fromJson(Map<String, dynamic> json, {bool saved = false}) =>
      Track(
        id: json['id'] as String,
        title: json['title'] as String? ?? 'Untitled track',
        artist: json['artist'] as String? ?? 'Unknown artist',
        album: json['album'] as String? ?? 'Unknown album',
        albumArtist: _albumArtist(json),
        duration: Duration(seconds: (json['duration'] as num?)?.toInt() ?? 0),
        number: (json['track'] as num?)?.toInt(),
        coverArt: json['coverArt'] as String?,
        albumId: json['albumId'] as String?,
        artistId: json['artistId'] as String?,
        container: json['suffix'] as String?,
        bitRate: (json['bitRate'] as num?)?.toInt(),
        userRating: _boundedInteger(json['userRating'], 0, 5) ?? 0,
        genres: _trackGenres(json),
        year: _boundedInteger(json['year'], 1, 9999),
        source: saved && json['source'] is Map<String, dynamic>
            ? SourceReference.fromJson(
                json['source'] as Map<String, dynamic>,
                catalogMetadata: (
                  title: json['title'] as String? ?? '',
                  artist: json['artist'] as String? ?? '',
                  durationMs: ((json['duration'] as num?)?.toInt() ?? 0) * 1000,
                ),
              )
            : null,
        starred: json['starred'] != null,
        addedAt: activityDate(json['created']),
        lastPlayedAt: activityDate(json['played']),
        playCount: (json['playCount'] as num?)?.toInt() ?? 0,
        invalidActivityDates: [
          'created',
          'played',
        ].any((key) => json[key] != null && activityDate(json[key]) == null),
      );

  final String id;
  final String title;
  final String artist;
  final String album;

  /// Present when the library or source reports it. Compilations usually use
  /// a shared name such as "Various Artists".
  final String? albumArtist;
  final Duration duration;
  final int? number;
  final String? coverArt;
  final bool starred;
  final DateTime? addedAt;
  final DateTime? lastPlayedAt;
  final int playCount;
  final bool invalidActivityDates;
  final String? albumId;
  final String? artistId;
  final String? container;
  final int? bitRate;
  final int userRating;
  final List<String> genres;
  final int? year;
  final SourceReference? source;

  String get audioDetails => [
    if (container?.isNotEmpty == true) container!.toUpperCase(),
    if (bitRate != null && bitRate! > 0) '$bitRate kbps',
  ].join(' · ');

  /// Overlay local activity without claiming a server play-count change.
  Track withLastPlayedAt(DateTime value) => withActivity(playedAt: value);

  Track withActivity({
    DateTime? playedAt,
    int? playCount,
    bool? favorite,
    int? rating,
    SourceReference? recording,
  }) => Track(
    id: id,
    title: title,
    artist: artist,
    album: album,
    albumArtist: albumArtist,
    duration: duration,
    number: number,
    coverArt: coverArt,
    starred: favorite ?? starred,
    addedAt: addedAt,
    lastPlayedAt: playedAt ?? lastPlayedAt,
    playCount: playCount ?? this.playCount,
    invalidActivityDates: invalidActivityDates,
    albumId: albumId,
    artistId: artistId,
    container: container,
    bitRate: bitRate,
    userRating: rating ?? userRating,
    genres: genres,
    year: year,
    source: recording ?? source,
  );
}

int? _boundedInteger(Object? value, int minimum, int maximum) =>
    value is num &&
        value.isFinite &&
        value == value.roundToDouble() &&
        value >= minimum &&
        value <= maximum
    ? value.toInt()
    : null;

/// OpenSubsonic `displayAlbumArtist`, then its `albumArtists` list, then the
/// legacy/cached `albumArtist` field.
String? _albumArtist(Map<String, dynamic> json) {
  String? text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;
  final display = text(json['displayAlbumArtist']);
  if (display != null) return display;
  final artists = json['albumArtists'];
  if (artists is List) {
    final names = [
      for (final artist in artists)
        if (artist is Map) ?text(artist['name']),
    ];
    if (names.isNotEmpty) return names.join(', ');
  }
  return text(json['albumArtist']);
}

List<String> _trackGenres(Map<String, dynamic> json) {
  final values = <String, String>{};
  void add(Object? value) {
    if (value is! String || value.trim().isEmpty) return;
    final name = value.trim();
    values.putIfAbsent(name.toLowerCase(), () => name);
  }

  final genres = json['genres'];
  if (genres is List) {
    for (final genre in genres) {
      if (genre is Map) add(genre['name']);
    }
  }
  if (values.isEmpty) add(json['genre']);
  return List.unmodifiable(values.values);
}

/// Activity dates must specify a timezone; never interpret server time as local.
DateTime? activityDate(Object? value) {
  if (value is! String) return null;
  final parts = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|[+-](\d{2}):(\d{2}))$',
  ).firstMatch(value);
  if (parts == null) return null;
  final year = int.parse(parts[1]!);
  final month = int.parse(parts[2]!);
  final day = int.parse(parts[3]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      int.parse(parts[4]!) > 23 ||
      int.parse(parts[5]!) > 59 ||
      int.parse(parts[6]!) > 59 ||
      (parts[7] != null && int.parse(parts[7]!) > 23) ||
      (parts[8] != null && int.parse(parts[8]!) > 59)) {
    return null;
  }
  return DateTime.tryParse(value)?.toUtc();
}

class MusicPlaylist {
  const MusicPlaylist({
    required this.id,
    required this.name,
    required this.owner,
    this.songCount = 0,
    this.coverArt,
    this.tracks = const [],
    this.readOnly = false,
  });

  factory MusicPlaylist.fromJson(Map<String, dynamic> json) => MusicPlaylist(
    id: json['id'] as String,
    name: json['name'] as String? ?? 'Untitled playlist',
    owner: json['owner'] as String? ?? '',
    songCount: (json['songCount'] as num?)?.toInt() ?? 0,
    coverArt: json['coverArt'] as String?,
    readOnly: json['readonly'] == true,
    tracks: (json['entry'] as List<dynamic>? ?? [])
        .map((entry) => Track.fromJson(entry as Map<String, dynamic>))
        .toList(),
  );

  final String id;
  final String name;
  final String owner;
  final int songCount;
  final String? coverArt;
  final List<Track> tracks;
  final bool readOnly;
}

class LibrarySearchResults {
  const LibrarySearchResults({
    this.albums = const [],
    this.tracks = const [],
    this.artists = const [],
  });

  final List<Album> albums;
  final List<Track> tracks;
  final List<Artist> artists;
}
