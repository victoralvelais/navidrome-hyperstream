import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/library.dart';
import '../models/source_reference.dart';
import 'external_sources.dart';
import 'music_link.dart';
import 'music_provider.dart';
import 'source_stream_proxy.dart';
import 'playback_audio_probe.dart';
import 'remote_transfer_background.dart';
import 'source_audio_preparation.dart';
import 'playback_diagnostics.dart';

part 'spotify_recording_search.dart';

class MornyeProvider implements MusicProvider {
  MornyeProvider(this.sources, this.extensionId, this.proxy, {this.linkClient});
  final MornyeSources sources;

  /// Transport for expanding provider-owned short links only.
  final http.Client Function()? linkClient;
  final String extensionId;
  final SourceStreamProxy proxy;
  @override
  String get id => 'mornye:$extensionId';
  @override
  String get name => sources.name(extensionId);

  Future<dynamic> _call(
    String method,
    List<dynamic> args, {
    Future<void>? abort,
  }) => sources.execute({
    'op': 'call',
    'id': extensionId,
    'method': method,
    'args': args,
  }, abort: abort);

  @override
  Future<SourceSearch> search(String query, {Future<void>? abort}) async {
    final pasted = PastedLink.parse(query);
    if (pasted != null) {
      final (_, collection, track) = await _resolveLink(pasted, abort: abort);
      return SourceSearch(tracks: [?track], albums: [?collection]);
    }
    final response = await _call('customSearch', [
      query,
      {'limit': 30, 'type': 'all'},
    ], abort: abort);
    return parseSearch(extensionId, response);
  }

  /// Opens a pasted link with one provider request. A collection's songs come
  /// from that same response, with the same validation and metadata as
  /// [album]; provider order and repeats are kept.
  Future<OpenedLink> openLink(PastedLink pasted, {Future<void>? abort}) async {
    final (result, collection, track) = await _resolveLink(
      pasted,
      abort: abort,
    );
    return (
      track: track,
      collection: collection,
      tracks: collection == null
          ? const <Track>[]
          : _collectionTracks(collection, result),
    );
  }

  Future<(Map, SourceAlbum?, Track?)> _resolveLink(
    PastedLink pasted, {
    Future<void>? abort,
  }) async {
    if (pasted is UnsupportedLink) {
      throw SourceException(pasted.message, retryable: false);
    }
    var link = pasted as MusicLink;
    if (link.providerId != extensionId) {
      throw const SourceException(
        'Choose the matching source for this music link. Public song, album and playlist links are supported.',
        retryable: false,
      );
    }
    if (link.shortLink) {
      final client = linkClient?.call();
      try {
        link = await link.expand(client: client, abort: abort);
      } finally {
        client?.close();
      }
    }
    final query = link.uri.toString();
    // SoundCloud uses creator/slugs, including slugs named "track" or
    // "album". Resolve them through its own URL handler, never as IDs.
    final kind = link.resolvedByProvider ? null : link.kind?.name;
    final collectionId = link.resolvedByProvider ? null : link.id;
    final response = kind == null
        ? await _call('handleUrl', [query], abort: abort)
        : await _call(
            switch (kind) {
              'playlist' => 'getPlaylist',
              'album' => 'getAlbum',
              _ => 'getTrack',
            },
            [collectionId],
            abort: abort,
          );
    final result = kind == 'track' ? {'track': response} : response;
    if (result is! Map) {
      throw const SourceException('This link did not return music.');
    }
    final tracks = result['tracks'] ?? result['track_list'];
    if (tracks is List) {
      final collection = result['album'] is Map
          ? result['album'] as Map
          : result;
      return (
        result,
        SourceAlbum(
          id: collectionId == null
              ? 'link:$query'
              : '${kind == 'playlist' ? 'playlist:' : ''}$collectionId',
          sourceId: id,
          title: _string(collection['name'], 'Shared playlist'),
          artist: _string(
            collection['artists'],
            kind == 'playlist' || result['type'] == 'playlist'
                ? 'Playlist'
                : name,
          ),
          artwork: publicArtwork(
            collection['cover_url'] ?? result['cover_url'],
          ),
          trackCount: _count(collection['total_tracks']) ?? tracks.length,
        ),
        null,
      );
    }
    final track = result['track'];
    if (track is Map) return (result, null, parseTrack(extensionId, track));
    throw const SourceException(
      'This link has no playable songs. Try a public song, album or playlist link.',
    );
  }

  static bool acceptsLink(String id, Uri uri) {
    if (uri.scheme != 'https' || uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    return switch (id) {
      'spotify-web' => host == 'open.spotify.com',
      'amazon' || 'deezer' =>
        (!uri.hasPort || uri.port == 443) &&
            PastedLink.providerForHost(host) == id,
      'tidal-web' => [
        'tidal.com',
        'www.tidal.com',
        'listen.tidal.com',
      ].contains(host),
      'qobuz-web' => [
        'qobuz.com',
        'www.qobuz.com',
        'open.qobuz.com',
        'play.qobuz.com',
      ].contains(host),
      'soundcloud' =>
        [
              'soundcloud.com',
              'www.soundcloud.com',
              'm.soundcloud.com',
              'on.soundcloud.com',
            ].contains(host) &&
            (!uri.hasPort || uri.port == 443),
      'ytmusic-spotiflac' => [
        'youtube.com',
        'www.youtube.com',
        'm.youtube.com',
        'music.youtube.com',
        'youtu.be',
      ].contains(host),
      _ => false,
    };
  }

  static Uri soundcloudLink(Uri link) {
    final path = link.pathSegments.where((p) => p.isNotEmpty).toList();
    final short = link.host.toLowerCase() == 'on.soundcloud.com';
    const profileSections = {
      'sets',
      'albums',
      'tracks',
      'likes',
      'followers',
      'following',
      'reposts',
      'playlists',
      'popular-tracks',
    };
    final valid = short
        ? path.length == 1
        : (path.length == 2 && !profileSections.contains(path[1])) ||
              (path.length == 3 && path[1] == 'sets');
    if (!valid) {
      throw const SourceException(
        'Paste a public SoundCloud song, album or playlist link.',
      );
    }
    // Discard tracking/private-link tokens; saved queues use public identities.
    return Uri(
      scheme: 'https',
      host: short ? 'on.soundcloud.com' : 'soundcloud.com',
      pathSegments: path,
    );
  }

  static (String, String) youtubeTarget(Uri link) {
    final path = link.pathSegments;
    final video = link.host == 'youtu.be'
        ? path.firstOrNull
        : link.queryParameters['v'] ??
              (path.length == 2 &&
                      ['shorts', 'live', 'embed', 'v'].contains(path.first)
                  ? path.last
                  : null);
    if (video != null && RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(video)) {
      return ('track', video);
    }
    final playlist = link.queryParameters['list'];
    if (playlist != null && RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(playlist)) {
      return ('playlist', playlist);
    }
    if (path.length == 2 &&
        path.first == 'browse' &&
        RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(path.last)) {
      return ('album', path.last);
    }
    throw const SourceException(
      'Paste a YouTube video, public playlist or YouTube Music album link.',
    );
  }

  @override
  Future<List<Track>> album(SourceAlbum album) async {
    if (album.sourceId != id) {
      throw const SourceException('This collection belongs to another source.');
    }
    final fromLink = album.id.startsWith('link:');
    final playlist = album.id.startsWith('playlist:');
    final result = await _call(
      fromLink
          ? 'handleUrl'
          : playlist
          ? 'getPlaylist'
          : 'getAlbum',
      [
        fromLink
            ? album.id.substring(5)
            : playlist
            ? album.id.substring(9)
            : album.id,
      ],
    );
    if (result is! Map) {
      throw const SourceException('This collection could not load.');
    }
    return _collectionTracks(album, result);
  }

  Future<List<SourceAlbum>> artistAlbums(SourceArtist artist) async {
    if (id != bandcampSourceId || artist.sourceId != id) {
      throw const SourceException('This artist belongs to another source.');
    }
    final result = await _call('getArtist', [artist.id]);
    return parseSearch(extensionId, result).albums;
  }

  List<Track> _collectionTracks(SourceAlbum album, Map result) {
    final fromLink = album.id.startsWith('link:');
    final playlist = album.id.startsWith('playlist:');
    final raw = result['tracks'] ?? result['track_list'];
    if (raw is! List) {
      throw const SourceException('This collection did not return its songs.');
    }
    final expected = _count(result['total_tracks']) ?? album.trackCount;
    if ((expected != null && raw.length != expected) ||
        raw.any((entry) => entry is! Map)) {
      throw const SourceException(
        'This source returned an incomplete collection. Try again before downloading it.',
      );
    }
    // Playlist metadata must never leak into tracks. Links may resolve to
    // either kind, so the response itself decides.
    final isPlaylist = playlist || result['type'] == 'playlist';
    final collection = result['album'] is Map ? result['album'] as Map : result;
    // The response's own album artist wins over the incoming SourceAlbum,
    // whose artist may be a track artist (e.g. from search results).
    final collectionArtist = isPlaylist
        ? null
        : _optionalString(
            collection['album_artist'] ??
                collection['album_artists'] ??
                collection['artists'] ??
                collection['artist'],
          );
    final albumArtist =
        collectionArtist ?? (isPlaylist || fromLink ? null : album.artist);
    final albumTitle = isPlaylist
        ? null
        : _optionalString(collection['name']) ??
              (fromLink ? null : album.title);
    // Playlist order and repeated songs are intentional. Never album-sort them.
    return raw
        .whereType<Map>()
        .map(
          (e) => parseTrack(
            extensionId,
            e,
            album: isPlaylist || fromLink ? null : album,
            albumArtist: albumArtist,
            albumTitle: albumTitle,
          ),
        )
        .toList();
  }

  @override
  Uri streamUri(SourceReference track) => proxy.uri(track);

  @override
  Future<http.StreamedResponse> download(
    SourceReference track,
    Future<void> abort,
  ) async {
    if (id == bandcampSourceId || !track.allowsDownload) {
      throw const SourceException(bandcampStreamOnlyMessage, retryable: false);
    }
    final audio = await MornyeAcquisition(sources).download(track, abort);
    Stream<List<int>> content() async* {
      try {
        yield* audio.file.openRead();
      } finally {
        await audio.dispose();
      }
    }

    return http.StreamedResponse(
      content(),
      200,
      contentLength: await audio.file.length(),
      headers: {'content-type': audioMime(audio.file.path)},
    );
  }

  @override
  void close() {}

  static SourceSearch parseSearch(String id, dynamic result) {
    final raw = result is List
        ? result
        : result is Map
        ? result['tracks'] ?? result['results'] ?? []
        : [];
    final albums = result is Map
        ? result['albums']
        : raw is List
        ? raw
              .whereType<Map>()
              .where((e) => ['album', 'playlist'].contains(e['item_type']))
              .toList()
        : null;
    final artists = id == 'bandcamp' && result is Map
        ? result['artists']
        : null;
    return SourceSearch(
      artists: artists is List
          ? artists
                .whereType<Map>()
                .where((e) => e['id'] is String)
                .map(
                  (e) => SourceArtist(
                    id: e['id'] as String,
                    sourceId: bandcampSourceId,
                    name: _string(e['name'], 'Unknown artist'),
                    artwork: publicArtwork(e['cover_url']),
                  ),
                )
                .toList()
          : [],
      tracks: raw is List
          ? raw
                .whereType<Map>()
                .where(
                  (e) =>
                      e['id'] != null &&
                      (e['item_type'] == null || e['item_type'] == 'track'),
                )
                .map((e) => parseTrack(id, e))
                .toList()
          : [],
      albums: albums is List
          ? albums
                .whereType<Map>()
                .where((e) => e['id'] != null)
                .map(
                  (e) => SourceAlbum(
                    id: '${e['item_type'] == 'playlist' ? 'playlist:' : ''}${e['id']}',
                    sourceId: 'mornye:$id',
                    title: _string(e['name'], 'Album'),
                    artist: _string(
                      e['artists'] ?? e['artist'],
                      'Unknown artist',
                    ),
                    artwork: publicArtwork(e['cover_url'] ?? e['images']),
                    trackCount: _count(e['total_tracks']),
                  ),
                )
                .toList()
          : [],
    );
  }

  static Track parseTrack(
    String id,
    Map raw, {
    SourceAlbum? album,
    String? albumArtist,
    String? albumTitle,
  }) {
    final trackId = raw['id']?.toString() ?? '';
    if (trackId.isEmpty) {
      throw const SourceException(
        'This source returned a song without an identity.',
      );
    }
    final albumId = raw['album_id']?.toString() ?? album?.id;
    final title = _string(raw['name'] ?? raw['title'], 'Untitled track');
    final artist =
        _optionalString(raw['artists'] ?? raw['artist']) ?? 'Unknown artist';
    final durationMs =
        _integer(raw['duration_ms']) ??
        ((_integer(raw['duration']) ?? 0) * 1000);
    final source = SourceReference(
      sourceId: 'mornye:$id',
      trackId: trackId,
      albumId: albumId,
      artwork:
          publicArtwork(
            raw['cover_url'] ??
                raw['images'] ??
                raw['image_url'] ??
                raw['thumbnail'],
          ) ??
          album?.artwork,
      isrc: raw['isrc'] as String?,
      catalogMetadata: (title: title, artist: artist, durationMs: durationMs),
      disc: (_integer(raw['disc_number']) ?? 1).clamp(1, 999),
      available: raw['is_playable'] != false && raw['available'] != false,
    );
    return Track(
      id: 'external:${source.sourceId}:$trackId',
      title: title,
      artist: artist,
      album: _string(
        raw['album_name'] ?? raw['album'],
        albumTitle ?? album?.title ?? '',
      ),
      // An explicit track album_artist wins; otherwise the album response's
      // artist (passed by album()). Never fall back to a track artist.
      albumArtist:
          _optionalString(raw['album_artist']) ??
          _optionalString(raw['album_artists']) ??
          _optionalString(albumArtist) ??
          _optionalString(album?.artist),
      duration: Duration(milliseconds: durationMs),
      number: _integer(raw['track_number']),
      albumId: albumId,
      source: source,
    );
  }
}

String _string(dynamic value, String fallback) =>
    value is String && value.isNotEmpty ? value : fallback;
String? _optionalString(dynamic value) {
  final text = value is List
      ? [
          for (final item in value)
            if (item is String)
              item.trim()
            else if (item is Map && item['name'] is String)
              (item['name'] as String).trim(),
        ].where((name) => name.isNotEmpty).join(', ')
      : _string(value, '').trim();
  return text.isEmpty || text == 'Unknown artist' ? null : text;
}

int? _integer(dynamic value) =>
    value is num ? value.toInt() : int.tryParse('$value');
int? _count(dynamic value) {
  final count = _integer(value);
  return count != null && count > 0 ? count : null;
}

String audioMime(String file) => switch (file.toLowerCase().split('.').last) {
  'mp3' => 'audio/mpeg',
  'm4a' || 'mp4' => 'audio/mp4',
  'aac' => 'audio/aac',
  'ogg' || 'opus' => 'audio/ogg',
  _ => 'audio/flac',
};

class PreparedSourceAudio {
  PreparedSourceAudio(
    this.file,
    this.directory, {
    this.sourceId,
    this.wasTranscoded = false,
  });
  final File file;
  final Directory directory;
  final String? sourceId;
  final bool wasTranscoded;
  SourcePlaybackInfo? playbackInfo;
  Future<void> dispose() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

CatalogMetadata _providerRecordingMetadata(Map raw) => (
  title: _optionalString(raw['name']) ?? _optionalString(raw['title']) ?? '',
  artist:
      _optionalString(raw['artists']) ?? _optionalString(raw['artist']) ?? '',
  durationMs:
      _integer(raw['duration_ms']) ?? ((_integer(raw['duration']) ?? 0) * 1000),
);

bool _sameProviderRecording(String provider, Object? actual, String expected) =>
    (actual is String || actual is int) &&
    providerMediaId(provider, actual.toString()) ==
        providerMediaId(provider, expected);

enum _PlaybackProviderFailureKind {
  tidalResolve,
  qobuzResolve,
  amazonPrepare,
  deezerPrepare,
}

class _PlaybackProviderFailure extends SourceException {
  _PlaybackProviderFailure(SourceException error, this.kind)
    : super(
        error.message,
        facts: error.facts,
        retryable: error.retryable,
        skipFallback: error.skipFallback,
        failureOrigin: error.failureOrigin,
      );

  final _PlaybackProviderFailureKind kind;
}

class MornyeAcquisition {
  MornyeAcquisition(
    this.sources, {
    this.playbackBudget = const Duration(seconds: 60),
    this.probeAudio = PlaybackAudioProbe.read,
  });
  final Duration playbackBudget;
  final Future<SourcePlaybackInfo?> Function(File, String) probeAudio;
  final MornyeSources sources;

  Future<(String, String)> match(
    SourceReference track,
    Future<void> abort,
  ) async {
    if (!track.available) {
      throw const SourceException(
        'This recording is unavailable from its source.',
      );
    }
    final catalog = track.sourceId.replaceFirst('mornye:', '');
    if (!sources.has(catalog)) {
      throw const SourceException(
        'Enable this song’s source in Music sources.',
      );
    }
    if (_requiresAlternateAudio(catalog)) {
      final providers = _audioProviders().where((id) => id != 'bandcamp');
      if (providers.isEmpty) {
        throw const SourceException(
          'Choose a download source in Music sources.',
        );
      }
      final (original, metadata) = await _catalogRecording(
        track,
        catalog,
        abort,
      );
      SourceException? last;
      for (final id in providers) {
        try {
          final recording = await _matchAudio(
            track,
            original,
            id,
            abort,
            verifyMetadata: metadata,
          );
          return (id, recording);
        } on SourceException catch (error) {
          if (error is ProviderVerificationRequired ||
              error.skipFallback ||
              error.failureOrigin ==
                  AvailabilityFailureOrigin.sessionPreflight ||
              error.facts?.allowsRecordingFallback != true) {
            rethrow;
          }
          last = error;
        }
      }
      throw last!;
    }
    if (catalog != 'spotify-web') return (catalog, track.trackId);
    final audio = sources.audioProvider;
    if (audio == null || !sources.has(audio)) {
      throw const SourceException('Choose an audio source in Music sources.');
    }
    if (audio == 'bandcamp') {
      throw const SourceException(bandcampStreamOnlyMessage, retryable: false);
    }
    final original = await _original(track, abort);
    return (audio, await _matchAudio(track, original, audio, abort));
  }

  bool _requiresAlternateAudio(String id) =>
      _signedGatewayAudio.contains(id) &&
      sources.enabled.any((item) => item.id == id && !item.audio);

  List<String> _audioProviders() {
    final enabled = sources.enabled
        .where((item) => item.audio)
        .map((item) => item.id);
    final preferred = sources.audioProvider;
    return {
      if (preferred != null && enabled.contains(preferred)) preferred,
      ...enabled,
    }.toList();
  }

  Future<(Map, CatalogMetadata)> _catalogRecording(
    SourceReference track,
    String catalog,
    Future<void> abort,
  ) async {
    final queued = track.catalogMetadata;
    var metadata = queued;
    final queuedCode = recordingCode(track.isrc);
    var code = queuedCode;
    if (code == null || !sameCatalogRecording(metadata, metadata)) {
      final detail = await sources.execute({
        'op': 'call',
        'id': catalog,
        'method': 'getTrack',
        'args': [track.trackId],
      }, abort: abort);
      if (detail is Map &&
          _sameProviderRecording(catalog, detail['id'], track.trackId) &&
          detail['available'] != false &&
          detail['is_playable'] != false) {
        final actual = _providerRecordingMetadata(detail);
        final detailCode = recordingCode(detail['isrc']);
        final expected = queued == null
            ? actual
            : (
                title: queued.title,
                artist: queued.artist,
                durationMs: queued.durationMs > 0
                    ? queued.durationMs
                    : actual.durationMs,
              );
        if (sameCatalogRecording(expected, actual) &&
            (queuedCode == null ||
                detailCode == null ||
                detailCode == queuedCode)) {
          code = detailCode ?? queuedCode;
          metadata = expected;
        }
      }
    }
    if (code == null ||
        metadata == null ||
        !sameCatalogRecording(metadata, metadata)) {
      throw const SourceException(
        'The same recording could not be verified on another source.',
        retryable: false,
        facts: PlaybackFailureFacts.insufficientRecordingMetadata(),
      );
    }
    return (
      {
        'isrc': code,
        'name': metadata.title,
        'artists': metadata.artist,
        'duration_ms': metadata.durationMs,
      },
      metadata,
    );
  }

  Future<Map> _original(SourceReference track, Future<void> abort) async {
    final original = await sources.execute({
      'op': 'call',
      'id': 'spotify-web',
      'method': 'getTrack',
      'args': [track.trackId],
    }, abort: abort);
    if (original is! Map) {
      throw const SourceException('The source could not identify this song.');
    }
    // A playlist row and getTrack describe the same Spotify ID. A sparse
    // detail response should not erase information already shown in the queue.
    final queued = track.catalogMetadata;
    String? known(dynamic value, String placeholder) {
      final text = _optionalString(value);
      return text?.toLowerCase() == placeholder ? null : text;
    }

    final title =
        known(original['name'], 'untitled track') ??
        known(original['title'], 'untitled track') ??
        known(queued?.title, 'untitled track');
    final artist =
        known(original['artists'], 'unknown artist') ??
        known(original['artist'], 'unknown artist') ??
        known(queued?.artist, 'unknown artist');
    final seconds = _integer(original['duration']) ?? 0;
    return {
      ...original,
      'name': title ?? '',
      'artists': artist ?? '',
      if ((_integer(original['duration_ms']) ?? 0) <= 0)
        'duration_ms': seconds > 0 ? seconds * 1000 : queued?.durationMs ?? 0,
      'isrc': _optionalString(original['isrc']) ?? track.isrc,
    };
  }

  Future<String> _matchAudio(
    SourceReference track,
    Map original,
    String audio,
    Future<void> abort, {
    String? knownRecording,
    CatalogMetadata? verifyMetadata,
  }) async {
    final spotify = track.sourceId == 'mornye:spotify-web';
    final result = knownRecording != null
        ? {'available': true, 'track_id': knownRecording}
        : await sources.execute({
            'op': 'call',
            'id': audio,
            'method': 'checkAvailability',
            'args': [
              original['isrc'] ?? track.isrc ?? '',
              original['name'] ?? '',
              original['artists'] ?? '',
              {
                if (spotify) 'spotify_id': track.trackId,
                'duration_ms': original['duration_ms'] ?? 0,
                if (spotify) 'track': original,
              },
            ],
          }, abort: abort);
    final matched = result is Map ? result['track_id'] : null;
    if (result is! Map ||
        result['available'] != true ||
        (matched is! String && matched is! int) ||
        matched.toString().trim().isEmpty) {
      final noMatch = result is Map && result['available'] == false;
      final facts = noMatch
          ? const PlaybackFailureFacts.noMatchingRecording()
          : const PlaybackFailureFacts.incompleteProviderResponse();
      sources.diagnostics.record(
        stage: PlaybackStage.match,
        outcome: PlaybackOutcome.failed,
        sourceId: 'mornye:$audio',
        recording: sources.diagnostics.recording(track.sourceId, track.trackId),
        facts: facts,
      );
      throw SourceException(
        noMatch
            ? '${sources.name(audio)} found no matching recording.'
            : '${sources.name(audio)} returned an incomplete match response.',
        facts: facts,
      );
    }
    if (!spotify) {
      final candidate = await sources.execute({
        'op': 'call',
        'id': audio,
        'method': 'getTrack',
        'args': [matched.toString()],
      }, abort: abort);
      if (candidate is! Map ||
          candidate['available'] == false ||
          candidate['is_playable'] == false ||
          recordingCode(candidate['isrc']) != original['isrc'] ||
          (candidate['id'] != null &&
              !_sameProviderRecording(
                audio,
                candidate['id'],
                matched.toString(),
              )) ||
          (verifyMetadata != null &&
              !sameCatalogRecording(
                verifyMetadata,
                _providerRecordingMetadata(candidate),
              ))) {
        const facts = PlaybackFailureFacts.noMatchingRecording();
        sources.diagnostics.record(
          stage: PlaybackStage.match,
          outcome: PlaybackOutcome.failed,
          sourceId: 'mornye:$audio',
          recording: sources.diagnostics.recording(
            track.sourceId,
            track.trackId,
          ),
          facts: facts,
        );
        throw SourceException(
          '${sources.name(audio)} could not confirm the same recording.',
          facts: facts,
        );
      }
    }
    sources.diagnostics.record(
      stage: PlaybackStage.match,
      outcome: PlaybackOutcome.ready,
      sourceId: 'mornye:$audio',
      recording: sources.diagnostics.recording(track.sourceId, track.trackId),
      matchedRecording: sources.diagnostics.recording(
        'mornye:$audio',
        result['track_id'].toString(),
      ),
    );
    return result['track_id'].toString();
  }

  Future<Map<String, dynamic>> resolve(
    SourceReference track,
    Future<void> abort,
  ) async {
    return MornyePlaybackSession._(
      this,
      track,
      abort,
      allowQualityPreparation: false,
    ).next((result, _, _) async => result);
  }

  MornyePlaybackSession playback(SourceReference track, Future<void> abort) =>
      MornyePlaybackSession._(this, track, abort);

  Future<Map<String, dynamic>> _resolveMatched(
    String id,
    String trackId,
    Future<void> abort,
  ) async {
    try {
      final result = await sources.execute({
        'op': 'call',
        'id': id,
        'method': 'hyperstreamResolve',
        'args': [
          providerMediaId(id, trackId),
          id == 'soundcloud'
              ? 'aac_160'
              : id == 'ytmusic-spotiflac'
              ? 'best'
              : id == 'tidal-web'
              ? (sources.streamingQuality == StreamingQuality.auto
                    ? 'HIGH'
                    : 'LOSSLESS')
              : 'LOSSLESS',
        ],
      }, abort: abort);
      if (result is! Map) {
        throw const SourceException(
          'This source did not return playable audio.',
        );
      }
      return {...Map<String, dynamic>.from(result), 'sourceId': 'mornye:$id'};
    } on SourceException catch (error) {
      final facts = error.facts;
      if (!error.skipFallback &&
          error is! ProviderVerificationRequired &&
          error.failureOrigin != AvailabilityFailureOrigin.sessionPreflight &&
          facts != null) {
        if (id == 'tidal-web' &&
            facts.httpStatuses.isEmpty &&
            facts.reasons.length == 1 &&
            facts.reasons.single == 'unclassified-error') {
          throw _PlaybackProviderFailure(
            error,
            _PlaybackProviderFailureKind.tidalResolve,
          );
        }
        if (id == 'qobuz-web' &&
            facts.httpStatuses.length == 1 &&
            facts.httpStatuses.single == 400 &&
            facts.reasons.contains('all-audio-providers-failed') &&
            facts.allowsRecordingFallback) {
          throw _PlaybackProviderFailure(
            error,
            _PlaybackProviderFailureKind.qobuzResolve,
          );
        }
      }
      rethrow;
    }
  }

  Future<PreparedSourceAudio> download(
    SourceReference track,
    Future<void> abort, {
    bool forPlayback = false,
  }) async {
    if (forPlayback) {
      return playback(track, abort).next((_, prepare, _) => prepare());
    }
    final (id, trackId) = await match(track, abort);
    return _downloadMatched(id, trackId, abort, forPlayback: false);
  }

  Future<PreparedSourceAudio> _downloadMatched(
    String id,
    String trackId,
    Future<void> abort, {
    required bool forPlayback,
  }) async {
    if (id == 'bandcamp') {
      throw const SourceException(bandcampStreamOnlyMessage, retryable: false);
    }
    final directory = await Directory('${sources.root!.path}/downloads')
        .createTemp('audio-');
    var cancelled = false;
    unawaited(abort.then((_) => cancelled = true));
    try {
      await RemoteTransferBackground().prepareDirectory(directory);
      if (cancelled) throw const SourceException('Import cancelled.');
      final result = await sources.execute({
        'op': 'download',
        'id': id,
        'method': 'hyperstreamDownload',
        'directory': directory.path,
        'args': [
          providerMediaId(id, trackId),
          id == 'soundcloud'
              ? 'aac_160'
              : id == 'ytmusic-spotiflac'
              ? 'best'
              : 'LOSSLESS',
          '${directory.path}/source.${['ytmusic-spotiflac', 'soundcloud'].contains(id) ? 'm4a' : 'flac'}',
        ],
      }, abort: abort);
      if (cancelled) throw const SourceException('Import cancelled.');
      if (result is! Map ||
          result['success'] != true ||
          result['file_path'] is! String) {
        throw const SourceException(
          'The provider did not finish downloading this song.',
        );
      }
      final file = File(result['file_path'] as String);
      final path = await file.resolveSymbolicLinks();
      final root = await directory.resolveSymbolicLinks();
      if (!path.startsWith('$root${Platform.pathSeparator}') ||
          await file.length() == 0) {
        throw const SourceException(
          'The provider returned an invalid audio file.',
        );
      }
      final playable = forPlayback
          ? await SourceAudioPreparation.prepare(file, abort)
          : file;
      if (cancelled) {
        throw const SourceException('Playback cancelled.', retryable: false);
      }
      return PreparedSourceAudio(
        playable,
        directory,
        sourceId: 'mornye:$id',
        wasTranscoded: playable.path != file.path,
      );
    } on Object catch (error) {
      if (await directory.exists()) await directory.delete(recursive: true);
      final facts = error is SourceException ? error.facts : null;
      if (forPlayback &&
          (id == 'amazon' || id == 'deezer') &&
          error is SourceException &&
          error is! ProviderVerificationRequired &&
          !error.skipFallback &&
          error.failureOrigin != AvailabilityFailureOrigin.sessionPreflight &&
          facts != null) {
        if (id == 'amazon' &&
            facts.reasons.length == 1 &&
            facts.reasons.single == 'recording-unavailable' &&
            facts.httpStatuses.every((status) => status == 404)) {
          throw _PlaybackProviderFailure(
            error,
            _PlaybackProviderFailureKind.amazonPrepare,
          );
        }
        if (id == 'deezer' &&
            facts.httpStatuses.isEmpty &&
            facts.reasons.length == 1 &&
            facts.reasons.single == 'unclassified-error') {
          throw _PlaybackProviderFailure(
            error,
            _PlaybackProviderFailureKind.deezerPrepare,
          );
        }
      }
      rethrow;
    }
  }
}

typedef UseMornyePlayback<T> = Future<T> Function(
  Map<String, dynamic> result,
  Future<PreparedSourceAudio> Function() prepare,
  Future<void> candidateAbort,
);

const _signedGatewayAudio = {'qobuz-web', 'tidal-web', 'amazon', 'deezer'};

class _PlaybackSourceCooldowns {
  static final bySources = Expando<_PlaybackSourceCooldowns>();
  final _clock = Stopwatch()..start();
  final _until = <String, Duration>{};
  Duration _gatewayUntil = Duration.zero;

  bool get gatewayCoolingDown => _gatewayUntil > _clock.elapsed;

  bool contains(String id) {
    final until = _until[id];
    if (until == null) return false;
    if (until > _clock.elapsed) return true;
    _until.remove(id);
    return false;
  }

  void record(String id, PlaybackFailureFacts facts, Duration cooldown) {
    final now = _clock.elapsed;
    _until.removeWhere((_, until) => until <= now);
    final until = now + cooldown;
    if (until > (_until[id] ?? Duration.zero)) _until[id] = until;
    if (_signedGatewayAudio.contains(id) &&
        facts.reasons.contains('rate-limited') &&
        until > _gatewayUntil) {
      _gatewayUntil = until;
    }
  }
}

/// A playback attempt keeps its catalog identity and advances through enabled
/// audio sources before the proxy starts serving bytes from a recording.
class MornyePlaybackSession {
  MornyePlaybackSession._(
    this._acquisition,
    this._track,
    Future<void> abort, {
    this._allowQualityPreparation = true,
  }) {
    // The proxy's shutdown future may outlive many evicted recordings.
    final session = WeakReference(this);
    unawaited(abort.then((_) => session.target?._cancel()));
  }

  final MornyeAcquisition _acquisition;
  final SourceReference _track;
  final bool _allowQualityPreparation;
  static const _cancelledError = SourceException(
    'Playback cancelled.',
    retryable: false,
  );
  bool _cancelled = false;
  final _active = <_PlaybackOperation>{};
  (String, String)? _winner;
  List<String>? _providers;
  final _searchProviders = <String>{};
  final _attemptedRecordings = <(String, String)>{};
  final _choices = <Track>[];
  final _blockedProviders = <String>{};
  bool _checkedRemembered = false;
  bool _checkedQuality = false;
  bool get _canSeekQuality =>
      !_catalogOnly &&
      _sources.streamingQuality != StreamingQuality.auto &&
      (_isSpotify || _catalog == 'soundcloud' || _track.alternates.isNotEmpty);
  final _tried = <String>{};
  Map? _metadata;
  late final String _catalog = _track.sourceId.replaceFirst('mornye:', '');
  late String? _directIsrc = _signedGatewayAudio.contains(_catalog)
      ? recordingCode(_track.isrc)
      : null;
  late final _PlaybackSourceCooldowns _cooldowns =
      _PlaybackSourceCooldowns.bySources[_sources] ??=
          _PlaybackSourceCooldowns();
  final _elapsed = Stopwatch();
  late Duration _budget = _acquisition.playbackBudget;

  bool _directRecovery = false;
  bool _groupedTidalRecovery = false;
  late final Map<String, String> _knownRecordings = _groupedRecordings();

  Map<String, String> _groupedRecordings() {
    final code = recordingCode(_track.isrc);
    return {
      for (final ref in _track.alternates)
        if (code != null &&
            ref.available &&
            ref.trackId.trim().isNotEmpty &&
            ref.sourceId != _track.sourceId &&
            ref.sourceId.startsWith('mornye:') &&
            recordingCode(ref.isrc) == code &&
            sameCatalogRecording(_track.catalogMetadata, ref.catalogMetadata))
          ref.sourceId.substring(7): ref.trackId,
    };
  }

  bool get _isSpotify => _catalog == 'spotify-web';
  bool get _catalogOnly => _acquisition._requiresAlternateAudio(_catalog);
  CatalogMetadata? _recoveryMetadata;
  bool get _canEnrichDirectIdentity {
    final metadata = _track.catalogMetadata;
    if (!const {'qobuz-web', 'amazon', 'deezer'}.contains(_catalog) ||
        _track.trackId.trim().isEmpty ||
        metadata == null) {
      return false;
    }
    if (_catalog != 'amazon' || metadata.durationMs > 0) {
      return sameCatalogRecording(metadata, metadata);
    }
    final titleAndArtist = (
      title: metadata.title,
      artist: metadata.artist,
      durationMs: 1,
    );
    return sameCatalogRecording(titleAndArtist, titleAndArtist);
  }

  bool get canFallback =>
      _isSpotify ||
      _catalogOnly ||
      _directIsrc != null ||
      _canEnrichDirectIdentity ||
      _track.alternates.isNotEmpty ||
      (_canSeekQuality && _catalog == 'soundcloud');
  MornyeSources get _sources => _acquisition.sources;
  Duration get remainingBudget => _budget - _elapsed.elapsed;

  /// Include time the proxy has already spent opening the upstream stream.
  void limitRemainingTo(Duration timeRemaining) {
    if (timeRemaining < remainingBudget) {
      _budget = _elapsed.elapsed + timeRemaining;
    }
  }

  void _cancel() {
    _cancelled = true;
    for (final operation in _active) {
      operation.stop(_cancelledError);
    }
  }

  Future<T> next<T>(
    UseMornyePlayback<T> use, {
    SourceException? previousFailure,
    Duration? timeRemaining,
  }) async {
    if (timeRemaining != null) limitRemainingTo(timeRemaining);
    // Observe an already completed cancellation signal before dispatching.
    await Future<void>.value();
    if (_cancelled) throw _cancelledError;
    final winner = _winner;
    if (previousFailure != null) {
      final failedSource = winner?.$1 ?? _catalog;
      if (!_canTryAnother(failedSource, previousFailure)) throw previousFailure;
      if (_needsIdentityRecovery(failedSource, previousFailure)) {
        await _recoverDirectIdentity(failedSource, previousFailure);
        _tried.add(failedSource);
      }
      _afterProviderFailure(failedSource, previousFailure);
    }
    if (!_track.available) {
      throw const SourceException(
        'This recording is unavailable from its source.',
      );
    }
    if (!_sources.has(_catalog)) {
      throw const SourceException(
        'Enable this song’s source in Music sources.',
      );
    }

    // A catalog-only reference must match through the enabled audio provider.
    final known = _catalogOnly ? const <String, String>{} : _knownRecordings;
    final providers = _providers ??= _isSpotify || _catalogOnly
        ? _audioProviders()
        : [
            _catalog,
            if (_directIsrc != null)
              ..._audioProviders().where((id) => id != _catalog),
            ...known.keys.where(_audioProviders().contains),
          ];
    if (providers.isEmpty) {
      throw const SourceException('Choose an audio source in Music sources.');
    }
    if (_isSpotify && _tried.isEmpty && providers.every(_cooldowns.contains)) {
      throw const SourceException(
        'The enabled Spotify audio sources are temporarily unavailable. Try again shortly.',
        retryable: false,
      );
    }
    if (_isSpotify && _metadata == null) {
      _metadata = await _run(
        remainingBudget,
        (operation) => _acquisition._original(_track, operation.abort.future),
      );
      if (_metadata!['is_playable'] == false ||
          _metadata!['available'] == false) {
        throw const SourceException(
          'This recording is unavailable from Spotify.',
          retryable: false,
        );
      }
    }
    if (_catalogOnly && _metadata == null) {
      final (original, metadata) = await _run(
        remainingBudget,
        (operation) => _acquisition._catalogRecording(
          _track,
          _catalog,
          operation.abort.future,
        ),
      );
      _metadata = original;
      _recoveryMetadata = metadata;
    }
    if (!_isSpotify && !_catalogOnly && _directIsrc != null) {
      final metadata = _track.catalogMetadata;
      _metadata ??= {
        'isrc': _directIsrc,
        if (metadata != null) ...{
          'name': metadata.title,
          'artists': metadata.artist,
          'duration_ms': metadata.durationMs,
        },
      };
    }
    var last = previousFailure;
    if (_isSpotify && !_checkedRemembered) {
      _checkedRemembered = true;
      final remembered = await _run(
        remainingBudget,
        (_) => _sources.rememberedSpotifyMatch(_track.trackId),
      );
      if (remembered != null && remembered.available) {
        final id = remembered.sourceId.replaceFirst('mornye:', '');
        if (providers.contains(id) && _isEligible(id)) {
          try {
            return await _useCandidate(
              id,
              remembered.trackId,
              _candidateBudget(reserveForOthers: true),
              use,
            );
          } on SourceException catch (error) {
            if (_cancelled) throw _cancelledError;
            if (!_canTryAnother(id, error)) rethrow;
            last = error;
            if (error is _PlaybackProviderFailure) _tried.add(id);
            _afterProviderFailure(id, error, search: false);
          }
        }
      }
    }
    if (!_checkedQuality && _canSeekQuality && previousFailure == null) {
      _checkedQuality = true;
      const maxReserve = Duration(seconds: 6);
      final halfBudget = remainingBudget ~/ 2;
      final fallbackReserve = halfBudget < maxReserve ? halfBudget : maxReserve;
      final metadataTime = Stopwatch()..start();
      final (code, original) = await _qualityIdentity(
        remainingBudget - fallbackReserve,
      );
      metadataTime.stop();
      // Candidate IDs restored from a queue may lack duration. The provider's
      // track facts below still verify every alternate before resolving audio.
      final scoutKnown = {
        ...known,
        if (_catalog == 'soundcloud' && code != null)
          for (final ref in _track.alternates)
            if (ref.available &&
                ref.trackId.trim().isNotEmpty &&
                ref.sourceId != _track.sourceId &&
                ref.sourceId.startsWith('mornye:') &&
                recordingCode(ref.isrc) == code)
              ref.sourceId.substring(7): ref.trackId,
      };
      if (code != null && sameCatalogRecording(original, original)) {
        final enabled = _audioProviders().toSet();
        final candidates = <String>{
          if (_catalog != 'soundcloud' &&
              !_isSpotify &&
              enabled.contains(_catalog))
            _catalog,
          ...scoutKnown.keys.where(enabled.contains),
          ...enabled.where(_signedGatewayAudio.contains),
        }.where(_isEligible).toList();
        final quality = _sources.streamingQuality;
        final preferLossless =
            quality == StreamingQuality.veryHigh ||
            quality == StreamingQuality.lossless;
        final ordered = {
          if (_cooldowns.gatewayCoolingDown)
            ...candidates.where((id) => !_signedGatewayAudio.contains(id))
          else if (preferLossless) ...[
            if (candidates.contains(_catalog)) _catalog,
            ...candidates.where(
              (id) =>
                  const {'tidal-web', 'qobuz-web'}.contains(id) &&
                  scoutKnown.containsKey(id),
            ),
          ],
          ...candidates,
        }.take(3);
        const metadataBudget = Duration(seconds: 6);
        final stagingTime = Stopwatch();
        for (final id in ordered) {
          if (!_isEligible(id)) continue;
          final limit = [
            metadataBudget - metadataTime.elapsed,
            remainingBudget - fallbackReserve,
            remainingBudget ~/ 3,
            const Duration(seconds: 3),
          ].reduce((a, b) => a < b ? a : b);
          if (limit <= Duration.zero) break;
          try {
            metadataTime.start();
            final result = await _run(limit, (op) async {
              if (id == _catalog) {
                final resolved = await _acquisition._resolveMatched(
                  id,
                  _track.trackId,
                  op.abort.future,
                );
                op.check();
                return (_track.trackId, resolved);
              }
              String? recording = scoutKnown[id];
              if (recording == null) {
                final found = await _sources.execute({
                  'op': 'call',
                  'id': id,
                  'method': 'checkAvailability',
                  'args': [
                    code,
                    original.title,
                    original.artist,
                    {'duration_ms': original.durationMs},
                  ],
                }, abort: op.abort.future);
                op.check();
                if (found is! Map || found['available'] != true) return null;
                final candidate = found['track_id'];
                if (candidate is! String && candidate is! int) return null;
                recording = candidate.toString();
              }
              if (recording.isEmpty) return null;
              final facts = await _sources.execute({
                'op': 'call',
                'id': id,
                'method': 'getTrack',
                'args': [recording],
              }, abort: op.abort.future);
              op.check();
              if (facts is! Map ||
                  facts['available'] == false ||
                  facts['is_playable'] == false ||
                  (facts['id'] != null &&
                      !_sameProviderRecording(id, facts['id'], recording)) ||
                  recordingCode(_optionalString(facts['isrc'])) != code ||
                  !sameCatalogRecording(
                    original,
                    _providerRecordingMetadata(facts),
                  )) {
                return null;
              }
              final resolved = await _acquisition._resolveMatched(
                id,
                recording,
                op.abort.future,
              );
              op.check();
              return (recording, resolved);
            }).whenComplete(metadataTime.stop);
            if (result == null) {
              _recordQuality(
                id,
                facts: const PlaybackFailureFacts.noMatchingRecording(),
              );
              continue;
            }
            if (!_canSeekQuality ||
                !_isEligible(id) ||
                !_sources.has(_catalog)) {
              continue;
            }
            final (recording, resolved) = result;
            PreparedSourceAudio? staged;
            var consumed = false;
            var used = false;
            try {
              if (resolved['prepare'] == true) {
                if (!_allowQualityPreparation) continue;
                final stagingLimit = [
                  remainingBudget - fallbackReserve,
                  const Duration(seconds: 12) - stagingTime.elapsed,
                ].reduce((a, b) => a < b ? a : b);
                if (stagingLimit <= Duration.zero) continue;
                stagingTime.start();
                try {
                  staged = await _stageQuality(id, recording, stagingLimit);
                } finally {
                  stagingTime.stop();
                }
                if (staged == null ||
                    !_isEligible(id) ||
                    !_sources.has(_catalog)) {
                  continue;
                }
              } else if (!_sources.streamingQuality.accepts(resolved)) {
                final rate = resolved['bitrate_kbps'];
                _recordQuality(
                  id,
                  facts: rate is num && rate > 0 && rate <= 10000
                      ? const PlaybackFailureFacts.belowQualityTarget()
                      : const PlaybackFailureFacts.qualityUnknown(),
                );
                continue;
              }
              final value = await _useCandidate(
                id,
                recording,
                _candidateBudget(reserveForOthers: true),
                use,
                resolvedAudio: resolved,
                preparedAudio: staged,
                onPreparedUsed: () => consumed = true,
              );
              used = true;
              _recordQuality(id);
              _tried.add(id);
              return value;
            } finally {
              if (!used || !consumed) await staged?.dispose();
            }
          } on SourceException catch (error) {
            if (_cancelled) throw _cancelledError;
            if (_needsIdentityRecovery(id, error)) {
              await _recoverDirectIdentity(id, error);
              last = error;
              _tried.add(id);
              _afterProviderFailure(id, error, search: false);
              break;
            }
            if (error is _PlaybackProviderFailure &&
                _canTryAnother(id, error)) {
              last = error;
              _tried.add(id);
              _afterProviderFailure(id, error, search: false);
              continue;
            }
            if (error.skipFallback ||
                error is ProviderVerificationRequired ||
                error.failureOrigin ==
                    AvailabilityFailureOrigin.sessionPreflight) {
              rethrow;
            }
            // A local scouting timeout leaves the full attempt available.
            if (error.failureOrigin == null &&
                error.retryable &&
                error.facts?.reasons.length == 1 &&
                error.facts?.reasons.single == 'timeout') {
              _recordQuality(id, facts: PlaybackFailureFacts.read('timeout'));
              continue;
            }
            if (id != _catalog || error.facts?.sourceCooldown != null) {
              _tried.add(id);
            }
            if (id == _catalog &&
                error.facts?.allowsRecordingFallback == false) {
              rethrow;
            }
            if (error.facts?.allowsIndependentAudioSource == false) break;
            _afterProviderFailure(id, error, search: false);
          }
        }
      } else {
        _recordQuality(
          _catalog,
          facts: const PlaybackFailureFacts.insufficientRecordingMetadata(),
        );
      }
    }
    while (true) {
      if (_cancelled) throw _cancelledError;
      if (!_sources.has(_catalog)) {
        throw const SourceException(
          'Enable this song’s source in Music sources.',
        );
      }
      final preferOriginal =
          !_isSpotify &&
          !_catalogOnly &&
          !_tried.contains(_catalog) &&
          (known.isEmpty || _isEligible(_catalog));
      final remaining = providers.where(
        (id) =>
            !_tried.contains(id) &&
            (!_groupedTidalRecovery || known.containsKey(id)),
      );
      final id = preferOriginal
          ? _catalog
          : _pickProvider(
              _directRecovery
                  ? {...remaining.where(known.containsKey), ...remaining}
                  : remaining,
            );
      if (id == null) break;
      if (canFallback && remainingBudget <= Duration.zero) {
        last ??= SourceException(
          'Audio preparation timed out.',
          facts: PlaybackFailureFacts.read('timeout'),
        );
        break;
      }
      _tried.add(id);
      final limit = canFallback
          ? _candidateBudget(
              reserveForOthers: providers.any(
                (id) => !_tried.contains(id) && _isEligible(id),
              ),
            )
          : null;
      try {
        return await _useCandidate(
          id,
          id == _catalog && !_isSpotify && !_catalogOnly
              ? _track.trackId
              : known[id],
          limit,
          use,
        );
      } on SourceException catch (error) {
        if (_cancelled) throw _cancelledError;
        if (!_canTryAnother(id, error)) rethrow;
        if (_needsIdentityRecovery(id, error)) {
          await _recoverDirectIdentity(id, error);
        }
        _afterProviderFailure(id, error);
        // A later catalog miss adds no explanation for an earlier provider
        // that matched the recording but failed to supply audio.
        if (last == null || error.facts?.isNoMatch != true) {
          last = error;
        }
      }
    }
    if (_cancelled) throw _cancelledError;
    final terms = _isSpotify ? _RecordingTerms.from(_metadata!) : null;
    if (terms == null && _searchProviders.isNotEmpty) {
      _sources.diagnostics.record(
        stage: PlaybackStage.match,
        outcome: PlaybackOutcome.failed,
        recording: _sources.diagnostics.recording(
          _track.sourceId,
          _track.trackId,
        ),
        sourceId: _track.sourceId,
        facts: const PlaybackFailureFacts.insufficientRecordingMetadata(),
      );
    }
    while (terms != null && remainingBudget > Duration.zero) {
      final id = _pickProvider(_searchProviders);
      if (id == null) break;
      _searchProviders.remove(id);
      try {
        final limit = _candidateBudget(
          reserveForOthers: _searchProviders.any(_isEligible),
        );
        final matches = await _search(id, terms, limit);
        if (!_sources.has(id) || matches.isEmpty) continue;
        if (matches.length == 1 && matches.single.$2) {
          final candidate = matches.single.$1.source!;
          _sources.diagnostics.record(
            stage: PlaybackStage.match,
            outcome: PlaybackOutcome.ready,
            sourceId: candidate.sourceId,
            recording: _sources.diagnostics.recording(
              _track.sourceId,
              _track.trackId,
            ),
            matchedRecording: _sources.diagnostics.recording(
              candidate.sourceId,
              candidate.trackId,
            ),
          );
          final resolveBudget = _candidateBudget(
            reserveForOthers: _searchProviders.any(_isEligible),
          );
          return await _useCandidate(id, candidate.trackId, resolveBudget, use);
        }
        _choices.addAll(matches.map((match) => match.$1));
      } on SourceException catch (error) {
        if (_cancelled) throw _cancelledError;
        if (!_canTryAnother(id, error)) rethrow;
        _afterProviderFailure(id, error, search: false);
        if (last == null || error.facts?.isNoMatch != true) last = error;
      }
    }
    if (_cancelled) throw _cancelledError;
    final choices = _choices
        .where(
          (track) =>
              _isEligible(track.source!.sourceId.replaceFirst('mornye:', '')),
        )
        .toList();
    if (choices.isNotEmpty) {
      final choice = SpotifyMatchChoiceRequired(_track, choices);
      _sources.diagnostics.record(
        stage: PlaybackStage.match,
        outcome: PlaybackOutcome.failed,
        sourceId: _track.sourceId,
        recording: _sources.diagnostics.recording(
          _track.sourceId,
          _track.trackId,
        ),
        facts: choice.facts,
      );
      throw choice;
    }
    final sourcesTried = _tried.isEmpty
        ? ''
        : ' using ${_tried.map(_sources.name).join(', ')}';
    if (last?.facts?.isNoMatch == true) {
      throw SourceException(
        'No matching recording was found$sourcesTried. Search by title and artist or paste a direct music link.',
        retryable: false,
        facts: last!.facts,
      );
    }
    throw SourceException(
      'Could not play this ${_isSpotify ? 'Spotify ' : ''}recording$sourcesTried.'
      '${last == null ? '' : ' ${last.message}'}'
      '${_isSpotify && last?.facts?.reasons.contains('access-rejected') == true ? ' You can choose a different preferred audio source for Spotify in Home > Music sources.' : ''}',
      retryable: false,
      facts: last?.facts,
    );
  }

  Future<(String?, CatalogMetadata)> _qualityIdentity(Duration budget) async {
    final code = recordingCode(_metadata?['isrc'] ?? _track.isrc);
    final metadata =
        _track.catalogMetadata ??
        _providerRecordingMetadata(_metadata ?? const {});
    if (_catalog != 'soundcloud' || (code != null && metadata.durationMs > 0)) {
      return (code, metadata);
    }
    if (budget <= Duration.zero) return (code, metadata);
    const maxLookup = Duration(seconds: 2);
    Object? detail;
    try {
      detail = await _run(
        budget < maxLookup ? budget : maxLookup,
        (op) => _sources.execute({
          'op': 'call',
          'id': _catalog,
          'method': 'getTrack',
          'args': [_track.trackId],
        }, abort: op.abort.future),
      );
    } on SourceException catch (error) {
      if (_cancelled) throw _cancelledError;
      if (error is ProviderVerificationRequired ||
          error.skipFallback ||
          error.failureOrigin == AvailabilityFailureOrigin.sessionPreflight) {
        rethrow;
      }
    }
    if (detail is! Map || detail['id']?.toString() != _track.trackId) {
      return (code, metadata);
    }
    if (detail['available'] == false || detail['is_playable'] == false) {
      throw const SourceException(
        'This recording is unavailable from its source.',
        retryable: false,
      );
    }
    final current = _providerRecordingMetadata(detail);
    final detailCode = recordingCode(detail['isrc']);
    final original = (
      title: metadata.title,
      artist: metadata.artist,
      durationMs: metadata.durationMs > 0
          ? metadata.durationMs
          : current.durationMs,
    );
    if ((code != null && detailCode != null && code != detailCode) ||
        !sameCatalogRecording(original, current)) {
      return (code, metadata);
    }
    return (detailCode ?? code, original);
  }

  void _recordQuality(String id, {PlaybackFailureFacts? facts}) {
    _sources.diagnostics.record(
      stage: PlaybackStage.quality,
      outcome: facts == null ? PlaybackOutcome.ready : PlaybackOutcome.failed,
      sourceId: 'mornye:$id',
      facts: facts,
    );
  }

  Future<PreparedSourceAudio?> _stageQuality(
    String id,
    String recording,
    Duration limit,
  ) => _run(limit, (op) async {
    PreparedSourceAudio? audio;
    var keep = false;
    try {
      audio = await _acquisition._downloadMatched(
        id,
        recording,
        op.abort.future,
        forPlayback: true,
      );
      op.check();
      SourcePlaybackInfo? info;
      if (!audio.wasTranscoded) {
        try {
          info = await Future.any([
            _acquisition.probeAudio(audio.file, 'mornye:$id'),
            op.abort.future.then<SourcePlaybackInfo?>((_) => null),
          ]);
        } on Object {
          // Probe metadata is optional.
        }
      }
      op.check();
      final codec = info?.codec?.toLowerCase();
      final streamRate = info?.streamBitRateBps;
      final measuredRate = streamRate == null
          ? info?.bitRate
          : streamRate / 1000;
      final rate = info?.bitRateEstimated == false ? measuredRate : null;
      final lossless = codec == 'flac' || codec == 'alac';
      if (!lossless &&
          (codec == null || rate == null || rate <= 0 || rate > 10000)) {
        _recordQuality(id, facts: const PlaybackFailureFacts.qualityUnknown());
        return null;
      }
      final quality = _sources.streamingQuality;
      if (quality == StreamingQuality.auto) return null;
      if (!quality.accepts({'codec': codec, 'bitrate_kbps': rate})) {
        _recordQuality(
          id,
          facts: const PlaybackFailureFacts.belowQualityTarget(),
        );
        return null;
      }
      audio.playbackInfo = info;
      keep = true;
      return audio;
    } on FileSystemException {
      op.check();
      _recordQuality(id, facts: const PlaybackFailureFacts.qualityUnknown());
      return null;
    } finally {
      if (!keep) await audio?.dispose();
    }
  });

  bool _isDirectRecovery(String id, SourceException error) =>
      id == _catalog &&
      error is _PlaybackProviderFailure &&
      error.kind != _PlaybackProviderFailureKind.tidalResolve;

  bool _needsIdentityRecovery(String id, SourceException error) =>
      _isDirectRecovery(id, error) || _canRecoverGroupedTidal(id, error);

  bool _canRecoverGroupedTidal(String id, SourceException error) =>
      !_isSpotify &&
      !_catalogOnly &&
      error is _PlaybackProviderFailure &&
      error.kind == _PlaybackProviderFailureKind.tidalResolve &&
      (id == _catalog ||
          (_directIsrc == null && _knownRecordings.containsKey(id))) &&
      _audioProviders().any(
        (candidate) =>
            candidate != id &&
            _knownRecordings.containsKey(candidate) &&
            !_tried.contains(candidate) &&
            _isEligible(candidate),
      );

  Future<void> _recoverDirectIdentity(
    String id,
    SourceException originalError,
  ) async {
    if (_directRecovery) return;
    _groupedTidalRecovery = _canRecoverGroupedTidal(id, originalError);
    var metadata = _track.catalogMetadata;
    var code = _groupedTidalRecovery ? recordingCode(_track.isrc) : _directIsrc;
    final remaining = remainingBudget;
    if (code == null &&
        metadata != null &&
        _canEnrichDirectIdentity &&
        remaining > Duration.zero) {
      const detailBudget = Duration(seconds: 2);
      try {
        final detail = await _run(
          remaining < detailBudget ? remaining : detailBudget,
          (op) => _sources.execute({
            'op': 'call',
            'id': _catalog,
            'method': 'getTrack',
            'args': [_track.trackId],
          }, abort: op.abort.future),
        );
        if (_cancelled) throw _cancelledError;
        if (detail is Map &&
            detail['available'] != false &&
            detail['is_playable'] != false) {
          final detailId = detail['id']?.toString();
          final details = _providerRecordingMetadata(detail);
          final missingDuration = metadata.durationMs <= 0;
          final original = missingDuration
              ? (
                  title: metadata.title,
                  artist: metadata.artist,
                  durationMs: details.durationMs,
                )
              : metadata;
          if ((_sameProviderRecording(id, detailId, _track.trackId) ||
                  (detailId == null && !missingDuration)) &&
              sameCatalogRecording(original, details)) {
            code = recordingCode(detail['isrc']);
            _directIsrc = code;
            metadata = original;
          }
        }
      } on SourceException catch (error) {
        if (_cancelled) throw _cancelledError;
        if (error is ProviderVerificationRequired ||
            error.skipFallback ||
            error.failureOrigin == AvailabilityFailureOrigin.sessionPreflight ||
            error.facts?.allowsRecordingFallback == false) {
          rethrow;
        }
      }
    }
    if (code == null) {
      throw SourceException(
        '${originalError.message} The same recording could not be verified on another source.',
        retryable: false,
        facts: const PlaybackFailureFacts.insufficientRecordingMetadata(),
      );
    }
    _directRecovery = true;
    _recoveryMetadata = metadata;
    _metadata = {
      'isrc': code,
      if (metadata != null) ...{
        'name': metadata.title,
        'artists': metadata.artist,
        'duration_ms': metadata.durationMs,
      },
    };
    final providers = _providers;
    if (!_groupedTidalRecovery && providers != null) {
      providers.addAll(
        _audioProviders().where(
          (id) => id != _catalog && !providers.contains(id),
        ),
      );
    }
  }

  void _afterProviderFailure(
    String id,
    SourceException error, {
    bool search = true,
  }) {
    final facts = error.facts;
    if (facts == null) return;
    final cooldown = facts.sourceCooldown;
    if (cooldown != null) _cooldowns.record(id, facts, cooldown);
    if (cooldown != null ||
        !facts.allowsAudioFallback ||
        error is _PlaybackProviderFailure) {
      _blockedProviders.add(id);
    }
    if (!_isSpotify || !search) return;
    final causes = facts.reasons.where(
      (reason) => reason != 'all-audio-providers-failed',
    );
    if (causes.isNotEmpty &&
        causes.every(
          (r) => r == 'no-matching-recording' || r == 'recording-unavailable',
        )) {
      _searchProviders.add(id);
    }
  }

  Future<List<(Track, bool)>> _search(
    String id,
    _RecordingTerms terms,
    Duration limit,
  ) => _run(limit, (op) async {
    final response = await _sources.execute({
      'op': 'call',
      'id': id,
      'method': 'customSearch',
      'args': [
        [terms.title, if (terms.artist.isNotEmpty) terms.artist].join(' '),
        {'limit': 8, 'type': 'track'},
      ],
    }, abort: op.abort.future);
    op.check();
    return terms.matches(id, response, _attemptedRecordings);
  });

  /// A range request for an already playing stream must stay on the same file.
  Future<T> refresh<T>(UseMornyePlayback<T> use) async {
    final winner = _winner;
    if (winner == null ||
        !_sources.has(winner.$1) ||
        _acquisition._requiresAlternateAudio(winner.$1)) {
      throw const SourceException(
        'The playing audio source is no longer available.',
      );
    }
    return _useCandidate(
      winner.$1,
      winner.$2,
      canFallback ? _acquisition.playbackBudget : null,
      use,
    );
  }

  Future<T> _useCandidate<T>(
    String id,
    String? matched,
    Duration? limit,
    UseMornyePlayback<T> use, {
    Map<String, dynamic>? resolvedAudio,
    PreparedSourceAudio? preparedAudio,
    void Function()? onPreparedUsed,
  }) async {
    final spent = Stopwatch()..start();
    late String recording;
    try {
      final value = await _run(limit, (op) async {
        final verifyAlternate =
            (_directRecovery || _catalogOnly) &&
            id != _catalog &&
            _winner != (id, matched);
        final metadata = _recoveryMetadata;
        recording = matched != null && !verifyAlternate
            ? matched
            : await _acquisition._matchAudio(
                _track,
                _metadata!,
                id,
                op.abort.future,
                knownRecording: matched,
                verifyMetadata:
                    verifyAlternate && sameCatalogRecording(metadata, metadata)
                    ? metadata
                    : null,
              );
        op.check();
        if (matched == null && _attemptedRecordings.contains((id, recording))) {
          throw const SourceException(
            'This recording was already tried.',
            facts: PlaybackFailureFacts.noMatchingRecording(),
          );
        }
        _attemptedRecordings.add((id, recording));
        final resolved =
            resolvedAudio ??
            await _acquisition._resolveMatched(id, recording, op.abort.future);
        op.check();
        Future<PreparedSourceAudio> download(Future<void> abort) => _acquisition
            ._downloadMatched(id, recording, abort, forPlayback: true);
        Future<PreparedSourceAudio> prepare() {
          op.check();
          if (_active.contains(op)) {
            if (preparedAudio != null) {
              onPreparedUsed?.call();
              return Future.value(preparedAudio);
            }
            return download(op.abort.future);
          }
          if (preparedAudio != null) throw _cancelledError;
          // A direct stream can request temporary file preparation later.
          var share = limit == null ? null : limit - spent.elapsed;
          if (share != null && remainingBudget < share) share = remainingBudget;
          return _run(share, (later) => download(later.abort.future));
        }

        return use(resolved, prepare, op.abort.future);
      });
      _winner = (id, recording);
      return value;
    } finally {
      spent.stop();
    }
  }

  List<String> _audioProviders() => _acquisition._audioProviders();

  bool _isEligible(String id) =>
      _sources.has(id) &&
      !_acquisition._requiresAlternateAudio(id) &&
      !_blockedProviders.contains(id) &&
      !_cooldowns.contains(id);

  String? _pickProvider(Iterable<String> candidates) {
    final eligible = candidates.where(_isEligible);
    final first = eligible.firstOrNull;
    if (!_cooldowns.gatewayCoolingDown ||
        first == null ||
        (_isSpotify && _tried.isEmpty && first == _sources.audioProvider) ||
        !_signedGatewayAudio.contains(first)) {
      return first;
    }
    return eligible
            .where((id) => !_signedGatewayAudio.contains(id))
            .firstOrNull ??
        first;
  }

  Duration _candidateBudget({required bool reserveForOthers}) {
    const maxPerSource = Duration(seconds: 14);
    final share = reserveForOthers
        ? remainingBudget * (2 / 3)
        : remainingBudget;
    return share < maxPerSource ? share : maxPerSource;
  }

  bool _canTryAnother(String id, SourceException error) {
    if (error is ProviderVerificationRequired ||
        error.skipFallback ||
        error.failureOrigin == AvailabilityFailureOrigin.sessionPreflight) {
      return false;
    }
    if (_needsIdentityRecovery(id, error)) return true;
    if (!canFallback) return false;
    if (error is _PlaybackProviderFailure &&
        (_isSpotify ||
            _catalogOnly ||
            (id != _catalog && _directIsrc != null))) {
      return true;
    }
    final facts = error.facts;
    if (_isSpotify ||
        (id != _catalog && _winner?.$1 == id && _checkedQuality)) {
      return facts?.allowsIndependentAudioSource ?? error.retryable;
    }
    if (id == _catalog) {
      return facts?.sourceCooldown != null ||
          (_track.alternates.isNotEmpty &&
              facts?.allowsIndependentAudioSource == true);
    }
    return facts?.allowsRecordingFallback ?? false;
  }

  Future<T> _run<T>(
    Duration? limit,
    Future<T> Function(_PlaybackOperation operation) action,
  ) async {
    if (_cancelled) throw _cancelledError;
    final timeout = SourceException(
      'The audio source took too long to respond.',
      facts: PlaybackFailureFacts.read('timeout'),
    );
    if (limit != null && limit <= Duration.zero) throw timeout;
    final op = _PlaybackOperation();
    _active.add(op);
    _elapsed.start();
    final timer = limit == null ? null : Timer(limit, () => op.stop(timeout));
    try {
      return await Future.any([
        action(op),
        op.abort.future.then<T>((_) => throw op.failure!),
      ]);
    } finally {
      timer?.cancel();
      _active.remove(op);
      if (_active.isEmpty) _elapsed.stop();
    }
  }
}

class _PlaybackOperation {
  final abort = Completer<void>();
  SourceException? failure;
  void stop(SourceException error) {
    if (abort.isCompleted) return;
    failure = error;
    abort.complete();
  }

  void check() {
    if (failure case final error?) throw error;
  }
}
