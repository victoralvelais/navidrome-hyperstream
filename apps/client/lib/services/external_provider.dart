import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/library.dart';
import '../models/source_reference.dart';
import 'external_sources.dart';
import 'music_link.dart';
import 'music_provider.dart';
import 'source_stream_proxy.dart';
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
    return SourceSearch(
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
      disc: (_integer(raw['disc_number']) ?? 1).clamp(1, 999),
      available: raw['is_playable'] != false && raw['available'] != false,
    );
    return Track(
      id: 'external:${source.sourceId}:$trackId',
      title: _string(raw['name'] ?? raw['title'], 'Untitled track'),
      artist: _string(raw['artists'] ?? raw['artist'], 'Unknown artist'),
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
      duration: Duration(
        milliseconds:
            _integer(raw['duration_ms']) ??
            ((_integer(raw['duration']) ?? 0) * 1000),
      ),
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
  PreparedSourceAudio(this.file, this.directory, {this.sourceId});
  final File file;
  final Directory directory;
  final String? sourceId;
  Future<void> dispose() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

class MornyeAcquisition {
  MornyeAcquisition(
    this.sources, {
    this.playbackBudget = const Duration(seconds: 60),
  });
  final Duration playbackBudget;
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
    if (catalog != 'spotify-web') return (catalog, track.trackId);
    final audio = sources.audioProvider;
    if (audio == null || !sources.has(audio)) {
      throw const SourceException('Choose an audio source in Music sources.');
    }
    final original = await _original(track, abort);
    return (audio, await _matchAudio(track, original, audio, abort));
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
    return original;
  }

  Future<String> _matchAudio(
    SourceReference track,
    Map original,
    String audio,
    Future<void> abort,
  ) async {
    final result = await sources.execute({
      'op': 'call',
      'id': audio,
      'method': 'checkAvailability',
      'args': [
        original['isrc'] ?? track.isrc ?? '',
        original['name'] ?? '',
        original['artists'] ?? '',
        {
          'spotify_id': track.trackId,
          'duration_ms': original['duration_ms'] ?? 0,
          'track': original,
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
    return playback(track, abort).next((result, _, _) async => result);
  }

  MornyePlaybackSession playback(SourceReference track, Future<void> abort) =>
      MornyePlaybackSession._(this, track, abort);

  Future<Map<String, dynamic>> _resolveMatched(
    String id,
    String trackId,
    Future<void> abort,
  ) async {
    final result = await sources.execute({
      'op': 'call',
      'id': id,
      'method': 'hyperstreamResolve',
      'args': [
        trackId,
        id == 'soundcloud'
            ? 'aac_160'
            : id == 'ytmusic-spotiflac'
            ? 'best'
            : id == 'tidal-web'
            ? 'HIGH'
            : 'LOSSLESS',
      ],
    }, abort: abort);
    if (result is! Map) {
      throw const SourceException('This source did not return playable audio.');
    }
    return {...Map<String, dynamic>.from(result), 'sourceId': 'mornye:$id'};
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
          trackId,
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
      return PreparedSourceAudio(playable, directory, sourceId: 'mornye:$id');
    } on Object {
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    }
  }
}

typedef UseMornyePlayback<T> = Future<T> Function(
  Map<String, dynamic> result,
  Future<PreparedSourceAudio> Function() prepare,
  Future<void> candidateAbort,
);

/// A Spotify playback attempt keeps its catalog metadata and consumes each
/// enabled audio extension once, including when a resolved stream later fails.
class MornyePlaybackSession {
  MornyePlaybackSession._(this._acquisition, this._track, Future<void> abort) {
    // The proxy's shutdown future may outlive many evicted recordings.
    final session = WeakReference(this);
    unawaited(abort.then((_) => session.target?._cancel()));
  }

  final MornyeAcquisition _acquisition;
  final SourceReference _track;
  static const _cancelledError = SourceException(
    'Playback cancelled.',
    retryable: false,
  );
  bool _cancelled = false;
  final _active = <_PlaybackOperation>{};
  (String, String)? _winner;
  List<String>? _providers;
  int _nextProvider = 0;
  final _searchProviders = <String>[];
  int _nextSearch = 0;
  final _attemptedRecordings = <(String, String)>{};
  final _choices = <Track>[];
  final _blockedProviders = <String>{};
  bool _checkedRemembered = false;
  final _tried = <String>[];
  Map? _metadata;
  final _elapsed = Stopwatch();
  late Duration _budget = _acquisition.playbackBudget;

  bool get canFallback => _track.sourceId == 'mornye:spotify-web';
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
    if (previousFailure != null &&
        (!canFallback || !_canTryAnother(previousFailure))) {
      throw previousFailure;
    }
    final catalog = _track.sourceId.replaceFirst('mornye:', '');
    if (!_track.available) {
      throw const SourceException(
        'This recording is unavailable from its source.',
      );
    }
    if (!_sources.has(catalog)) {
      throw const SourceException(
        'Enable this song’s source in Music sources.',
      );
    }

    final providers = _providers ??= canFallback
        ? _audioProviders()
        : [catalog];
    if (providers.isEmpty) {
      throw const SourceException('Choose an audio source in Music sources.');
    }
    if (canFallback && _metadata == null) {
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
    var last = previousFailure;
    if (previousFailure != null && _winner != null) {
      _afterProviderFailure(_winner!.$1, previousFailure);
    }
    if (canFallback && !_checkedRemembered) {
      _checkedRemembered = true;
      final remembered = await _run(
        remainingBudget,
        (_) => _sources.rememberedSpotifyMatch(_track.trackId),
      );
      if (remembered != null && remembered.available) {
        final id = remembered.sourceId.replaceFirst('mornye:', '');
        if (providers.contains(id) && _sources.has(id)) {
          try {
            return await _useCandidate(
              id,
              remembered.trackId,
              remainingBudget * (2 / 3),
              use,
            );
          } on SourceException catch (error) {
            if (_cancelled) throw _cancelledError;
            if (!_canTryAnother(error)) rethrow;
            last = error;
            if (error.facts?.allowsAudioFallback == false) {
              _blockedProviders.add(id);
            }
          }
        }
      }
    }
    while (_nextProvider < providers.length) {
      if (_cancelled) throw _cancelledError;
      final id = providers[_nextProvider++];
      if (!_sources.has(id) || _blockedProviders.contains(id)) continue;
      final availableTime = remainingBudget;
      if (canFallback && availableTime <= Duration.zero) {
        last = SourceException(
          'Audio preparation timed out.',
          facts: PlaybackFailureFacts.read('timeout'),
        );
        break;
      }
      _tried.add(id);
      final limit = !canFallback
          ? null
          : _nextProvider == providers.length
          ? availableTime
          : availableTime * (2 / 3);
      try {
        return await _useCandidate(
          id,
          canFallback ? null : _track.trackId,
          limit,
          use,
        );
      } on SourceException catch (error) {
        if (_cancelled) throw _cancelledError;
        if (!canFallback || !_canTryAnother(error)) rethrow;
        _afterProviderFailure(id, error);
        // A later catalog miss adds no explanation for an earlier provider
        // that matched the recording but failed to supply audio.
        if (last == null || error.facts?.isNoMatch != true) {
          last = error;
        }
      }
    }
    if (_cancelled) throw _cancelledError;
    final terms = _metadata == null ? null : _RecordingTerms.from(_metadata!);
    while (terms != null &&
        _nextSearch < _searchProviders.length &&
        remainingBudget > Duration.zero) {
      final id = _searchProviders[_nextSearch++];
      if (!_sources.has(id) || _blockedProviders.contains(id)) continue;
      try {
        final limit = _nextSearch == _searchProviders.length
            ? remainingBudget
            : remainingBudget * (2 / 3);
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
          final resolveBudget = _nextSearch < _searchProviders.length
              ? remainingBudget * (2 / 3)
              : remainingBudget;
          return await _useCandidate(id, candidate.trackId, resolveBudget, use);
        }
        _choices.addAll(matches.map((match) => match.$1));
      } on SourceException catch (error) {
        if (_cancelled) throw _cancelledError;
        if (!_canTryAnother(error)) rethrow;
        if (last == null || error.facts?.isNoMatch != true) last = error;
      }
    }
    if (_cancelled) throw _cancelledError;
    final choices = _choices
        .where(
          (track) =>
              _sources.has(track.source!.sourceId.replaceFirst('mornye:', '')),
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
      'Could not play this Spotify recording$sourcesTried.'
      '${last == null ? '' : ' ${last.message}'}'
      '${last?.facts?.reasons.contains('access-rejected') == true ? ' You can choose a different preferred audio source for Spotify in Home > Music sources.' : ''}',
      retryable: false,
      facts: last?.facts,
    );
  }

  void _afterProviderFailure(String id, SourceException error) {
    final facts = error.facts;
    if (facts == null) return;
    if (!facts.allowsAudioFallback) _blockedProviders.add(id);
    final causes = facts.reasons.where(
      (reason) => reason != 'all-audio-providers-failed',
    );
    if (causes.isNotEmpty &&
        causes.every(
          (r) => r == 'no-matching-recording' || r == 'recording-unavailable',
        ) &&
        !_searchProviders.contains(id)) {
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
        '${terms.title} ${terms.artist}',
        {'limit': 8, 'type': 'track'},
      ],
    }, abort: op.abort.future);
    op.check();
    return terms.matches(id, response, _attemptedRecordings);
  });

  /// A range request for an already playing stream must stay on the same file.
  Future<T> refresh<T>(UseMornyePlayback<T> use) async {
    final winner = _winner;
    if (winner == null || !_sources.has(winner.$1)) {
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
    UseMornyePlayback<T> use,
  ) async {
    final spent = Stopwatch()..start();
    late String recording;
    try {
      final value = await _run(limit, (op) async {
        recording =
            matched ??
            await _acquisition._matchAudio(
              _track,
              _metadata!,
              id,
              op.abort.future,
            );
        op.check();
        if (matched == null && _attemptedRecordings.contains((id, recording))) {
          throw const SourceException(
            'This recording was already tried.',
            facts: PlaybackFailureFacts.noMatchingRecording(),
          );
        }
        _attemptedRecordings.add((id, recording));
        final resolved = await _acquisition._resolveMatched(
          id,
          recording,
          op.abort.future,
        );
        op.check();
        Future<PreparedSourceAudio> download(Future<void> abort) => _acquisition
            ._downloadMatched(id, recording, abort, forPlayback: true);
        Future<PreparedSourceAudio> prepare() {
          op.check();
          if (_active.contains(op)) return download(op.abort.future);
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

  List<String> _audioProviders() {
    final enabled = _sources.enabled
        .where((item) => item.audio)
        .map((item) => item.id);
    final preferred = _sources.audioProvider;
    return {
      if (preferred != null && enabled.contains(preferred)) preferred,
      ...enabled,
    }.toList();
  }

  static bool _canTryAnother(SourceException error) {
    if (error is ProviderVerificationRequired || error.skipFallback) {
      return false;
    }
    return error.facts?.allowsIndependentAudioSource ?? error.retryable;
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
