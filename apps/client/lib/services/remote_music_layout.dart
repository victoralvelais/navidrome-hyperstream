import 'dart:convert';

import '../models/library.dart';

/// Folder presets for new remote music saves, modelled on Mornye's folder
/// organization options. Files already on the share are never moved.
enum RemoteMusicLayout {
  albumArtistAlbum(
    'albumArtistAlbum',
    'Album artist / Album',
    'Uses the track artist when a song has no album artist.',
  ),
  artistAlbum(
    'artistAlbum',
    'Track artist / Album',
    'Compilations are split by each song’s artist.',
  ),
  albumArtist(
    'albumArtist',
    'Album artist',
    'One folder per artist. Uses the track artist when needed.',
  ),
  album('album', 'Album', 'One folder per album.'),
  flat('flat', 'No folders', 'Saves every song directly in the chosen folder.');

  const RemoteMusicLayout(this.id, this.label, this.description);
  final String id;
  final String label;
  final String description;

  static const defaultLayout = RemoteMusicLayout.albumArtistAlbum;

  /// Unknown or missing saved values use the default rather than failing.
  static RemoteMusicLayout restore(Object? value) => values.firstWhere(
    (layout) => layout.id == value,
    orElse: () => defaultLayout,
  );

  /// Relative folders, outermost first, each already a safe single component.
  List<String> folders(Track track) {
    final artist = _artist(track.artist);
    final albumArtist = _artist(track.albumArtist) ?? artist;
    final album = _album(track.album);
    return switch (this) {
      RemoteMusicLayout.albumArtistAlbum => [
        remoteFolderName(albumArtist, unknownArtist),
        remoteFolderName(album, unknownAlbum),
      ],
      RemoteMusicLayout.artistAlbum => [
        remoteFolderName(artist, unknownArtist),
        remoteFolderName(album, unknownAlbum),
      ],
      RemoteMusicLayout.albumArtist => [
        remoteFolderName(albumArtist, unknownArtist),
      ],
      RemoteMusicLayout.album => [remoteFolderName(album, unknownAlbum)],
      RemoteMusicLayout.flat => const [],
    };
  }

  /// Settings preview, e.g. `Artist/Album/Song.mp3`.
  String example({String filename = 'Song.mp3'}) =>
      [...folders(_exampleTrack), filename].join(' / ');

  static const unknownArtist = 'Unknown Artist';
  static const unknownAlbum = 'Unknown Album';
  static const _exampleTrack = Track(
    id: 'example',
    title: 'Song',
    artist: 'Track Artist',
    albumArtist: 'Album Artist',
    album: 'Album',
    duration: Duration.zero,
  );
}

// Library and provider parsers use these placeholders for missing values.
String? _artist(String? value) {
  final name = value?.trim() ?? '';
  return name.isEmpty || name.toLowerCase() == 'unknown artist' ? null : name;
}

String? _album(String value) {
  final name = value.trim();
  return name.isEmpty || name.toLowerCase() == 'unknown album' ? null : name;
}

/// One portable folder name for SMB shares on Windows, macOS and Samba.
/// Metadata can never add a separator, dot segment, reserved device name or
/// hidden (leading-dot) folder.
String remoteFolderName(String? value, String fallback) {
  var result = (value ?? '')
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
      .replaceAll(RegExp(r'[<>:"/\\|?*]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  // Leave headroom under common 255-byte component limits.
  final buffer = StringBuffer();
  var bytes = 0;
  for (final rune in result.runes) {
    final char = String.fromCharCode(rune);
    bytes += utf8.encode(char).length;
    if (bytes > 120) break;
    buffer.write(char);
  }
  result = buffer.toString().replaceAll(RegExp(r'[. ]+$'), '');
  if (result.isEmpty) return fallback;
  if (RegExp(
    r'^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³])(?:\.|$)',
    caseSensitive: false,
  ).hasMatch(result)) {
    result = '_$result';
  }
  return result;
}
