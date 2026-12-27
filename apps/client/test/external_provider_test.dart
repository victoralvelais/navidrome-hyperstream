import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/models/source_reference.dart';
import 'package:hyperstream_client/services/external_provider.dart';
import 'package:hyperstream_client/services/external_sources.dart';
import 'package:hyperstream_client/services/music_provider.dart';
import 'package:hyperstream_client/services/playback_audio_probe.dart';
import 'package:hyperstream_client/services/playback_diagnostics.dart';
import 'package:hyperstream_client/services/source_stream_proxy.dart';
import 'package:external_host/external_host.dart';

Map<String, dynamic> extension(String id, {bool audio = true}) => {
  'id': id,
  'display_name': id,
  'version': '1.0.0',
  'download_url': 'https://example.test/provider.sflx',
  'sha256': '0' * 64,
  'audio': audio,
  'installed': true,
  'enabled': true,
};

const _spotifyRecording = SourceReference(
  sourceId: 'mornye:spotify-web',
  trackId: 'spotify-recording',
);
const _spotifyMetadata = {
  'id': 'spotify-recording',
  'name': 'Song',
  'artists': 'Artist',
  'isrc': 'SYNTHETICISRC',
  'duration_ms': 120000,
};
const _searchRecording = {
  'id': 'searched-recording',
  'name': 'Song',
  'artists': 'Artist',
  'duration_ms': 120000,
};

Map<String, String> _pendingVerification(String id) => {
  'extension_id': id,
  'auth_url': 'https://example.test/verify?secret=hidden',
  'callback_url': 'mornye://session-grant?state=synthetic-$id',
};

void main() {
  test('mixed search distinguishes songs, albums, playlists and artists', () {
    final results = MornyeProvider.parseSearch('tidal-web', [
      {
        'id': 't1',
        'name': 'Song',
        'item_type': 'track',
        'artists': 'Artist',
        'duration_ms': 12500,
        'disc_number': 0,
      },
      {'id': 'a1', 'name': 'Album', 'item_type': 'album', 'total_tracks': 10},
      {
        'id': 'p1',
        'name': 'Playlist',
        'item_type': 'playlist',
        'total_tracks': 4,
      },
      {'id': 'artist1', 'name': 'Artist', 'item_type': 'artist'},
    ]);
    expect(results.tracks.single.title, 'Song');
    expect(results.tracks.single.duration, const Duration(milliseconds: 12500));
    expect(results.tracks.single.source!.disc, 1);
    expect(results.albums.map((a) => a.id), ['a1', 'playlist:p1']);
    expect(results.tracks.single.source!.toJson().containsKey('url'), false);
  });
  test('links require the selected provider’s actual public hostname', () {
    expect(
      MornyeProvider.acceptsLink(
        'spotify-web',
        Uri.parse('https://open.spotify.com/playlist/public?si=example'),
      ),
      true,
    );
    for (final link in [
      'https://open.spotify.com.evil.test/playlist/a',
      'http://open.spotify.com/playlist/a',
      'https://user:pass@open.spotify.com/playlist/a',
    ]) {
      expect(MornyeProvider.acceptsLink('spotify-web', Uri.parse(link)), false);
    }
  });

  late Directory root;
  late MornyeSources sources;
  late SourceStreamProxy proxy;
  late Map<String, String> store;
  late Future<dynamic> Function(Map<String, dynamic>) operation;
  MornyeSources makeSources() => MornyeSources(
    diagnostics: PlaybackDiagnostics(),
    directory: () async => root,
    read: (k) async => store[k],
    write: (k, v) async {
      store[k] = v;
    },
    native: (r) async {
      if (r['op'] == 'init') {
        await Directory('${r['root']}/downloads').create(recursive: true);
        return null;
      }
      if (r['op'] == 'list') {
        return [
          extension('spotify-web', audio: false),
          extension('tidal-web'),
          extension('ytmusic-spotiflac'),
          extension('soundcloud'),
          extension('qobuz-web'),
        ];
      }
      if (r['op'] == 'ffmpeg_poll') return [];
      return operation(r);
    },
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('hyperstream-mornye-test-');
    store = {};
    operation = (r) async => null;
    sources = makeSources();
    await sources.restore();
    expect(sources.error, isNull);
    proxy = SourceStreamProxy(sources);
  });
  tearDown(() async {
    await proxy.close();
    sources.dispose();
    await root.delete(recursive: true);
  });

  for (final catalog in ['amazon', 'deezer', 'qobuz-web', 'tidal-web']) {
    test(
      '$catalog catalog-only playback and imports use an exact audio match',
      () async {
        sources.extensions = [
          MornyeExtension(extension(catalog, audio: false)),
          MornyeExtension(extension('first-audio')),
          MornyeExtension(extension('matched-audio')),
          MornyeExtension({...extension('disabled-audio'), 'enabled': false}),
        ];
        await sources.choose(audio: 'first-audio');
        final reference = SourceReference(
          sourceId: 'mornye:$catalog',
          trackId: 'original',
          catalogMetadata: (
            title: 'Song',
            artist: 'Artist',
            durationMs: 120000,
          ),
        );
        final matchedFrom = <String>[];
        final acquiredFrom = <String>[];
        operation = (request) async {
          final id = request['id'] as String;
          final args = request['args'] as List;
          switch (request['method']) {
            case 'checkAvailability':
              expect(args, [
                'USABC2412345',
                'Song',
                'Artist',
                {'duration_ms': 120000},
              ]);
              matchedFrom.add(id);
              return {'available': true, 'track_id': '$id-match'};
            case 'getTrack':
              expect(args, [id == catalog ? 'original' : '$id-match']);
              return {
                'id': args.first,
                'name': id == 'first-audio' ? 'Song (Live)' : 'Song',
                'artists': 'Artist',
                'duration_ms': 120000,
                'isrc': 'USABC2412345',
              };
            case 'hyperstreamResolve':
              expect(args.first, 'matched-audio-match');
              acquiredFrom.add(id);
              return {'url': 'https://media.example.test/matched'};
            case 'hyperstreamDownload':
              expect(args.first, 'matched-audio-match');
              acquiredFrom.add(id);
              final path = args[2] as String;
              await File(path).writeAsBytes([1, 2, 3]);
              return {'success': true, 'file_path': path};
          }
          fail('Unexpected provider operation: ${request['method']}');
        };
        final acquisition = MornyeAcquisition(sources);
        final abort = Completer<void>().future;
        expect(
          await acquisition.resolve(reference, abort),
          containsPair('sourceId', 'mornye:matched-audio'),
        );
        final download = await acquisition.download(reference, abort);
        try {
          expect(download.sourceId, 'mornye:matched-audio');
          expect(await download.file.readAsBytes(), [1, 2, 3]);
        } finally {
          await download.dispose();
        }
        expect(matchedFrom, [
          'first-audio',
          'matched-audio',
          'first-audio',
          'matched-audio',
        ]);
        expect(acquiredFrom, ['matched-audio', 'matched-audio']);
      },
    );
  }

  test(
    'catalog-only recovery stops for verification on the audio source',
    () async {
      sources.extensions = [
        MornyeExtension(extension('amazon', audio: false)),
        MornyeExtension(extension('tidal-web')),
        MornyeExtension(extension('qobuz-web')),
      ];
      await sources.choose(audio: 'tidal-web');
      operation = (request) async {
        expect(request['id'], 'tidal-web');
        if (request['op'] == 'pending') {
          return _pendingVerification('tidal-web');
        }
        expect(request['method'], 'checkAvailability');
        return {'needs_verification': true, 'session_preflight': true};
      };
      const reference = SourceReference(
        sourceId: 'mornye:amazon',
        trackId: 'original',
        isrc: 'USABC2412345',
        catalogMetadata: (title: 'Song', artist: 'Artist', durationMs: 120000),
      );
      final acquisition = MornyeAcquisition(sources);
      final abort = Completer<void>().future;
      final verification = throwsA(
        isA<ProviderVerificationRequired>().having(
          (e) => e.providerId,
          'providerId',
          'tidal-web',
        ),
      );
      await expectLater(acquisition.resolve(reference, abort), verification);
      await expectLater(acquisition.download(reference, abort), verification);
    },
  );

  test(
    'album response supplies the compilation artist for its tracks',
    () async {
      operation = (request) async {
        expect(request['method'], 'getAlbum');
        expect(request['args'], ['album-id']);
        return {
          'name': 'Compilation',
          'artists': 'Various Artists',
          'tracks': [
            {'id': 'track-id', 'name': 'Song', 'artists': 'Solo Artist'},
          ],
        };
      };
      final provider = MornyeProvider(sources, 'tidal-web', proxy);
      final tracks = await provider.album(
        const SourceAlbum(
          id: 'album-id',
          sourceId: 'mornye:tidal-web',
          title: '',
          artist: 'Solo Artist',
        ),
      );
      expect(tracks.single.artist, 'Solo Artist');
      expect(tracks.single.albumArtist, 'Various Artists');
      expect(tracks.single.album, 'Compilation');
    },
  );

  test(
    'linked albums supply album credit and linked playlists do not',
    () async {
      operation = (request) async {
        expect(request['method'], 'handleUrl');
        final isAlbum = (request['args'].single as String).endsWith('/album');
        return {
          'type': isAlbum ? 'album' : 'playlist',
          'name': isAlbum ? 'Compilation' : 'Favorites',
          'artists': isAlbum ? 'Various Artists' : 'Playlist Curator',
          'tracks': [
            {
              'id': 'track-id',
              'name': 'Song',
              'artists': 'Solo Artist',
              if (!isAlbum) 'album_name': 'Original Album',
            },
          ],
        };
      };
      final provider = MornyeProvider(sources, 'soundcloud', proxy);
      final album = await provider.search(
        'https://soundcloud.com/artist/sets/album',
      );
      final albumTracks = await provider.album(album.albums.single);
      expect(albumTracks.single.albumArtist, 'Various Artists');
      expect(albumTracks.single.album, 'Compilation');

      final playlist = await provider.search(
        'https://soundcloud.com/artist/sets/favorites',
      );
      final playlistTracks = await provider.album(playlist.albums.single);
      expect(playlistTracks.single.albumArtist, isNull);
      expect(playlistTracks.single.album, 'Original Album');
    },
  );

  test(
    'SoundCloud links use its own resolver and strip tracking tokens',
    () async {
      final requests = <Map<String, dynamic>>[];
      operation = (r) async {
        requests.add(r);
        return {
          'track': {
            'id': '12345',
            'name': 'Midnight remix',
            'artists': 'Independent DJ',
            'duration_ms': 240000,
            'is_playable': true,
          },
        };
      };
      final provider = MornyeProvider(
        sources,
        'soundcloud',
        proxy,
        linkClient: () => MockClient((request) async {
          expect(request.url.toString(), 'https://on.soundcloud.com/example');
          expect(request.followRedirects, false);
          return http.Response(
            '',
            302,
            headers: {
              'location':
                  'https://soundcloud.com/artist/redirected?si=tracking',
            },
          );
        }),
      );
      for (final link in [
        'https://soundcloud.com/artist/track?utm_source=test',
        'https://www.soundcloud.com/track/remix#t=3',
        'https://m.soundcloud.com/artist/remix',
        'https://on.soundcloud.com/example?si=tracking',
      ]) {
        final found = await provider.search(link);
        final track = found.tracks.single;
        expect(track.title, 'Midnight remix');
        expect(track.source!.sourceId, 'mornye:soundcloud');
        expect(track.source!.trackId, '12345');
        expect(track.duration, const Duration(minutes: 4));
      }
      expect(requests.every((r) => r['method'] == 'handleUrl'), true);
      expect(requests.map((r) => r['args'][0]), [
        'https://soundcloud.com/artist/track',
        'https://soundcloud.com/track/remix',
        'https://soundcloud.com/artist/remix',
        'https://soundcloud.com/artist/redirected',
      ]);
      for (final link in [
        'http://soundcloud.com/artist/track',
        'https://soundcloud.com.evil.test/artist/track',
        'https://user:secret@soundcloud.com/artist/track',
        'https://soundcloud.com:9443/artist/track',
        'https://soundcloud.com/artist',
        'https://soundcloud.com/artist/likes',
        'https://soundcloud.com/artist/track/private-token',
        'https://on.soundcloud.com/artist/track',
      ]) {
        await expectLater(
          provider.search(link),
          throwsA(isA<SourceException>()),
        );
      }
      expect(requests, hasLength(4));
    },
  );

  test(
    'SoundCloud set links retain repeats and expose unavailable entries',
    () async {
      operation = (r) async {
        expect(r['method'], 'handleUrl');
        expect(r['args'], ['https://soundcloud.com/artist/sets/practice']);
        return {
          'type': 'playlist',
          'name': 'Practice',
          'total_tracks': 3,
          'tracks': [
            for (final id in ['123', '456', '123'])
              {'id': id, 'name': 'Upload $id', 'is_playable': id != '456'},
          ],
        };
      };
      final provider = MornyeProvider(sources, 'soundcloud', proxy);
      final found = await provider.search(
        'https://soundcloud.com/artist/sets/practice?si=tracking',
      );
      expect(
        found.albums.single.id,
        'link:https://soundcloud.com/artist/sets/practice',
      );
      final tracks = await provider.album(found.albums.single);
      expect(tracks.map((t) => t.source!.trackId), ['123', '456', '123']);
      expect(tracks[1].source!.available, false);
    },
  );

  test(
    'SoundCloud acquisition keeps the upload and uses its returned format',
    () async {
      await sources.choose(audio: 'tidal-web');
      const ref = SourceReference(
        sourceId: 'mornye:soundcloud',
        trackId: '12345',
      );
      final calls = <String>[];
      String? downloaded;
      operation = (r) async {
        calls.add(r['method'] as String);
        expect(r['id'], 'soundcloud');
        expect(r['args'][0], '12345');
        expect(r['args'][1], 'aac_160');
        if (r['method'] == 'hyperstreamResolve') return {'prepare': true};
        downloaded = (r['args'][2] as String).replaceFirst('.m4a', '.mp3');
        await File(downloaded!).writeAsBytes([1, 2, 3]);
        return {'success': true, 'file_path': downloaded};
      };
      expect(
        await MornyeAcquisition(sources).resolve(ref, Completer<void>().future),
        {'prepare': true, 'sourceId': 'mornye:soundcloud'},
      );
      final response = await MornyeProvider(
        sources,
        'soundcloud',
        proxy,
      ).download(ref, Completer<void>().future);
      expect(response.headers['content-type'], 'audio/mpeg');
      expect(await response.stream.toBytes(), [1, 2, 3]);
      expect(await File(downloaded!).exists(), false);
      expect(calls, ['hyperstreamResolve', 'hyperstreamDownload']);
    },
  );

  test('SoundCloud unavailable responses are actionable without exposing provider details', () async {
    operation = (r) async => r['op'] == 'pending'
        ? null
        : {
            'success': false,
            'error_code': 'track_unavailable',
            'error_message': 'https://example.test/?secret=hidden',
          };
    await expectLater(
      MornyeAcquisition(sources).resolve(
        const SourceReference(sourceId: 'mornye:soundcloud', trackId: '12345'),
        Completer<void>().future,
      ),
      throwsA(
        isA<SourceException>().having(
          (e) => e.message,
          'message',
          'This SoundCloud upload does not offer a full playable stream. Try another upload.',
        ),
      ),
    );
    expect(sources.verification.value, isNull);
  });

  test(
    'YouTube links resolve exact uploads synchronously and reject lookalikes',
    () async {
      final requests = <Map<String, dynamic>>[];
      operation = (r) async {
        requests.add(r);
        return {
          'id': r['args'][0],
          'name': 'A homemade remix',
          'artists': 'Uploader',
          'duration_ms': 145000,
          'cover_url': 'https://i.ytimg.com/vi/abcdefghijk/hqdefault.jpg',
        };
      };
      final provider = MornyeProvider(sources, 'ytmusic-spotiflac', proxy);
      for (final link in [
        'https://www.youtube.com/watch?v=abcdefghijk&list=PLother',
        'https://music.youtube.com/watch?v=abcdefghijk',
        'https://youtu.be/abcdefghijk?t=20',
        'https://m.youtube.com/shorts/abcdefghijk',
        'https://www.youtube.com/live/abcdefghijk',
      ]) {
        final found = await provider.search(link);
        expect(found.tracks.single.source!.trackId, 'abcdefghijk');
        expect(found.tracks.single.title, 'A homemade remix');
        expect(found.tracks.single.duration, const Duration(seconds: 145));
        expect(found.tracks.single.source!.artwork?.host, 'i.ytimg.com');
      }
      expect(requests.every((r) => r['method'] == 'getTrack'), true);
      for (final link in [
        'https://youtube.com.evil.test/watch?v=abcdefghijk',
        'https://user:pass@youtube.com/watch?v=abcdefghijk',
        'https://youtube.com/watch?v=bad',
        'https://youtube.com/@channel',
      ]) {
        await expectLater(
          provider.search(link),
          throwsA(isA<SourceException>()),
        );
      }
      expect(requests, hasLength(5));
    },
  );

  test('YouTube public playlists retain upload IDs and repeat order', () async {
    operation = (r) async {
      expect(r['method'], 'getPlaylist');
      expect(r['args'], ['PLpublic']);
      return {
        'name': 'Practice uploads',
        'total_tracks': 3,
        'tracks': [
          for (final id in ['abcdefghijk', 'lmnopqrstuv', 'abcdefghijk'])
            {'id': id, 'name': 'Upload $id', 'artists': 'Uploader'},
        ],
      };
    };
    final provider = MornyeProvider(sources, 'ytmusic-spotiflac', proxy);
    final found = await provider.search(
      'https://youtube.com/playlist?list=PLpublic',
    );
    expect(found.albums.single.id, 'playlist:PLpublic');
    final tracks = await provider.album(found.albums.single);
    expect(tracks.map((t) => t.source!.trackId), [
      'abcdefghijk',
      'lmnopqrstuv',
      'abcdefghijk',
    ]);
  });

  test(
    'YouTube acquisition uses best audio and the actual returned format',
    () async {
      final recording = const SourceReference(
        sourceId: 'mornye:ytmusic-spotiflac',
        trackId: 'abcdefghijk',
      );
      final calls = <String>[];
      operation = (r) async {
        calls.add(r['method'] as String);
        expect(r['id'], 'ytmusic-spotiflac');
        expect(r['args'][0], 'abcdefghijk');
        expect(r['args'][1], 'best');
        if (r['method'] == 'hyperstreamResolve') return {'prepare': true};
        final path = (r['args'][2] as String).replaceFirst('.m4a', '.opus');
        await File(path).writeAsBytes([1, 2, 3]);
        return {'success': true, 'file_path': path};
      };
      final acquisition = MornyeAcquisition(sources);
      expect(await acquisition.resolve(recording, Completer<void>().future), {
        'prepare': true,
        'sourceId': 'mornye:ytmusic-spotiflac',
      });
      final response = await MornyeProvider(
        sources,
        'ytmusic-spotiflac',
        proxy,
      ).download(recording, Completer<void>().future);
      expect(response.headers['content-type'], 'audio/ogg');
      expect(await response.stream.toBytes(), [1, 2, 3]);
      expect(calls, ['hyperstreamResolve', 'hyperstreamDownload']);
    },
  );

  test(
    'playlist links open a collection and retain repeat tracks in order',
    () async {
      final requests = <Map<String, dynamic>>[];
      operation = (r) async {
        requests.add(r);
        return {
          'success': true,
          'type': 'playlist',
          'name': 'Practice',
          'tracks': [
            {
              'id': 'b',
              'name': 'Second',
              'artists': 'Artist',
              'album_name': 'Record',
              'item_type': 'track',
            },
            {
              'id': 'a',
              'name': 'First',
              'artists': 'Artist',
              'album_name': 'Record',
              'item_type': 'track',
            },
            {
              'id': 'b',
              'name': 'Second',
              'artists': 'Artist',
              'album_name': 'Record',
              'item_type': 'track',
            },
          ],
        };
      };
      final provider = MornyeProvider(sources, 'spotify-web', proxy);
      final search = await provider.search(
        'https://open.spotify.com/playlist/public',
      );
      expect(search.albums.single.title, 'Practice');
      final tracks = await provider.album(search.albums.single);
      expect(tracks.map((t) => t.source!.trackId), ['b', 'a', 'b']);
      expect(requests.every((r) => r['method'] == 'getPlaylist'), true);
    },
  );
  test(
    'incomplete collections are not silently offered as full downloads',
    () async {
      operation = (r) async => {
        'total_tracks': 3,
        'tracks': [
          {'id': 'a', 'name': 'Song'},
        ],
      };
      final provider = MornyeProvider(sources, 'tidal-web', proxy);
      expect(
        provider.album(
          const SourceAlbum(
            id: 'a',
            sourceId: 'mornye:tidal-web',
            title: 'Album',
            artist: 'Artist',
          ),
        ),
        throwsA(isA<SourceException>()),
      );
    },
  );
  test(
    'Spotify matching passes ISRC and duration and links the playback report',
    () async {
      await sources.choose(audio: 'tidal-web');
      operation = (r) async {
        if (r['method'] == 'getTrack') {
          return {
            'id': 'private-spotify-recording',
            'name': 'Song',
            'artists': 'Artist',
            'isrc': 'SYNTHETICISRC',
            'duration_ms': 120000,
          };
        }
        expect(r['id'], 'tidal-web');
        if (r['method'] == 'hyperstreamResolve') {
          expect(r['args'][0], 'private-tidal-recording');
          return {'url': 'https://private-media.example/audio?token=secret'};
        }
        expect(r['args'][0], 'SYNTHETICISRC');
        expect(r['args'][3]['duration_ms'], 120000);
        return {'available': true, 'track_id': 'private-tidal-recording'};
      };
      final acquisition = MornyeAcquisition(sources);
      final abort = Completer<void>().future;
      final resolved = await acquisition.resolve(
        const SourceReference(
          sourceId: 'mornye:spotify-web',
          trackId: 'private-spotify-recording',
        ),
        abort,
      );
      expect(resolved['sourceId'], 'mornye:tidal-web');
      final report = sources.diagnostics.report();
      final events = (jsonDecode(report) as Map)['events'] as List;
      final match = events.singleWhere((event) => event['stage'] == 'match');
      final resolve = events.last;
      final catalog = events.firstWhere(
        (event) => event['method'] == 'getTrack',
      );
      expect(catalog['recording'], match['recording']);
      expect(match['matched_recording'], resolve['recording']);
      expect(match['recording'], isNot(match['matched_recording']));
      expect(resolve['method'], 'hyperstreamResolve');
      expect(resolve['outcome'], 'ready');
      expect(report, isNot(contains('private-')));
      expect(report, isNot(contains('token=secret')));
    },
  );

  for (final outcome in ['lossless', 'miss', 'version', 'unknown', 'failure']) {
    test(
      'SoundCloud 160 preferred 320 resolves exact upgrade or original: $outcome',
      () async {
        await sources.choose(quality: StreamingQuality.veryHigh);
        final restored = makeSources();
        await restored.restore();
        expect(restored.streamingQuality, StreamingQuality.veryHigh);
        restored.dispose();
        const sc = SourceReference(
          sourceId: 'mornye:soundcloud',
          trackId: 'selected',
          isrc: 'USABC2200123',
          catalogMetadata: (
            title: 'Song',
            artist: 'Artist',
            durationMs: 120000,
          ),
        );
        var probes = 0;
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          if (request['method'] == 'checkAvailability') {
            probes++;
            return {'available': outcome != 'miss', 'track_id': 'match'};
          }
          if (request['method'] == 'getTrack') {
            return {
              'isrc': sc.isrc,
              'name': outcome == 'version' ? 'Song (Live)' : 'Song',
              'artists': 'Artist',
              'duration_ms': 120000,
            };
          }
          if (request['id'] == 'soundcloud') {
            return {
              'url': 'https://media.example.test/original',
              'format': 'aac',
              'bitrate_kbps': 160,
            };
          }
          if (outcome == 'failure') throw MornyeHostException('HTTP 429');
          return {
            'url': 'https://media.example.test/match',
            'format': outcome == 'unknown' ? 'm4a' : 'flac',
          };
        };
        final result = await MornyeAcquisition(sources)
            .resolve(sc, Completer<void>().future);
        expect(probes, greaterThan(0));
        expect(result['sourceId'] == sc.sourceId, outcome != 'lossless');
      },
    );
  }

  const qualityCode = 'USABC2200123';
  final groupedProviders = [
    'soundcloud',
    'amazon',
    'spotify-web',
    'ytmusic-spotiflac',
    'tidal-web',
  ];
  SourceReference groupedQualityRecording({int durationMs = 120000}) =>
      SourceReference.fromJson(
        {
          'sourceId': 'mornye:soundcloud',
          'trackId': 'private-soundcloud-recording',
          'isrc': qualityCode,
          'alternateRecordings': [
            for (final id in groupedProviders.skip(1))
              {'sourceId': 'mornye:$id', 'trackId': 'private-$id-recording'},
          ],
        },
        catalogMetadata: (
          title: 'Synthetic Song',
          artist: 'Synthetic Artist',
          durationMs: durationMs,
        ),
      );

  Map<String, Object> qualityTrackDetails(
    String id, {
    String? overrideId,
    String? title,
    String? code,
  }) => {
    'id': overrideId ?? 'private-$id-recording',
    'isrc': code ?? qualityCode,
    'name': title ?? 'Synthetic Song',
    'artists': 'Synthetic Artist',
    'duration_ms': 120000,
  };

  for (final outcome in [
    'lossless',
    'measured',
    'exact-threshold',
    'rounds-to-threshold',
    'below',
    'estimated',
    'unknown',
    'probe-error',
    'failure',
    'auto',
    'missing-duration',
    'wrong-id',
    'wrong-version',
    'wrong-isrc',
    'delayed',
    'alac-low-rate',
  ]) {
    test(
      'five-source grouped 320 playback verifies managed audio: $outcome',
      () async {
        sources.extensions = [
          for (final id in groupedProviders)
            MornyeExtension(
              extension(
                id,
                audio: !const {'amazon', 'spotify-web'}.contains(id),
              ),
            ),
        ];
        await sources.choose(
          quality: outcome == 'auto'
              ? StreamingQuality.auto
              : StreamingQuality.veryHigh,
        );
        final refillDuration = {
          'missing-duration',
          'wrong-id',
          'wrong-version',
          'wrong-isrc',
        }.contains(outcome);
        final track = groupedQualityRecording(
          durationMs: refillDuration ? 0 : 120000,
        );
        final upgrade = {
          'lossless',
          'measured',
          'exact-threshold',
          'missing-duration',
          'delayed',
          'alac-low-rate',
        }.contains(outcome);
        final rejectsIdentity = {
          'wrong-id',
          'wrong-version',
          'wrong-isrc',
        }.contains(outcome);
        var downloads = 0;
        var probes = 0;
        var originalDetails = 0;
        Directory? staged;
        operation = (request) async {
          final id = request['id'] as String?;
          switch (request['method']) {
            case 'getTrack':
              if (id == 'soundcloud') {
                originalDetails++;
                return qualityTrackDetails(
                  id!,
                  overrideId: outcome == 'wrong-id'
                      ? 'different-recording'
                      : null,
                  title: outcome == 'wrong-version'
                      ? 'Synthetic Song (Live)'
                      : null,
                  code: outcome == 'wrong-isrc' ? 'USABC2200124' : null,
                );
              }
              return qualityTrackDetails(id!);
            case 'hyperstreamResolve':
              if (id == 'ytmusic-spotiflac' && upgrade) {
                fail(
                  'The verified known Tidal recording should be staged before YouTube.',
                );
              }
              if (id == 'tidal-web') return {'prepare': true};
              return {
                'url': 'https://media.example.test/original',
                'format': 'aac',
                'bitrate_kbps': id == 'soundcloud' ? 160 : 128,
              };
            case 'hyperstreamDownload':
              expect(id, 'tidal-web');
              expect(request['args'][0], 'private-tidal-web-recording');
              downloads++;
              staged = Directory(request['directory'] as String);
              if (outcome == 'failure') {
                throw MornyeHostException('HTTP 503 private-provider-details');
              }
              final audio = await File('${staged!.path}/synthetic.flac')
                  .writeAsBytes([1, 2, 3]);
              return {'success': true, 'file_path': audio.path};
          }
          return null;
        };
        Future<SourcePlaybackInfo?> probe(File file, String id) async {
          probes++;
          expect(await file.readAsBytes(), [1, 2, 3]);
          expect(id, 'mornye:tidal-web');
          if (outcome == 'probe-error') {
            throw const FormatException('synthetic-probe-secret');
          }
          if (outcome == 'delayed') {
            await Future<void>.delayed(const Duration(milliseconds: 6500));
          }
          if (outcome == 'exact-threshold' ||
              outcome == 'rounds-to-threshold') {
            final measured = PlaybackAudioProbe.parse({
              'streams': [
                {
                  'codec_type': 'audio',
                  'codec_name': 'aac',
                  'bit_rate': outcome == 'exact-threshold'
                      ? '320000'
                      : '319999',
                },
              ],
            }, id);
            expect(measured?.bitRate, 320);
            return measured;
          }
          return switch (outcome) {
            'lossless' ||
            'missing-duration' ||
            'delayed' => SourcePlaybackInfo(sourceId: id, codec: 'flac'),
            'measured' => SourcePlaybackInfo(
              sourceId: id,
              codec: 'aac',
              bitRate: 320,
            ),
            'alac-low-rate' => SourcePlaybackInfo(
              sourceId: id,
              codec: 'alac',
              bitRate: 180,
            ),
            'below' => SourcePlaybackInfo(
              sourceId: id,
              codec: 'aac',
              bitRate: 319,
            ),
            'estimated' => SourcePlaybackInfo(
              sourceId: id,
              codec: 'aac',
              bitRate: 360,
              bitRateEstimated: true,
            ),
            _ => SourcePlaybackInfo(sourceId: id, format: 'flac'),
          };
        }

        if (upgrade) {
          final published = <SourcePlaybackInfo>[];
          final qualityProxy = SourceStreamProxy(
            sources,
            probeAudio: probe,
            onMedia: (_, info) => published.add(info),
          );
          addTearDown(qualityProxy.close);
          await qualityProxy.start();
          final url = qualityProxy.uri(track);
          expect((await http.get(url)).bodyBytes, [1, 2, 3]);
          final seek = await http.get(url, headers: {'Range': 'bytes=1-2'});
          expect(seek.statusCode, 206);
          expect(seek.bodyBytes, [2, 3]);
          expect(published.first.sourceId, 'mornye:tidal-web');
          expect(published.first.codec, switch (outcome) {
            'measured' || 'exact-threshold' => 'aac',
            'alac-low-rate' => 'alac',
            _ => 'flac',
          });
          expect(published.first.bitRate, switch (outcome) {
            'measured' || 'exact-threshold' => 320,
            'alac-low-rate' => 180,
            _ => null,
          });
          await qualityProxy.close();
        } else {
          final session = MornyeAcquisition(
            sources,
            probeAudio: probe,
          ).playback(track, Completer<void>().future);
          final selected = await session.next((result, prepare, _) async {
            expect(result['prepare'], isNot(true));
            return result;
          });
          expect(selected['sourceId'], 'mornye:soundcloud');
          expect(selected['bitrate_kbps'], 160);
        }
        expect(originalDetails, refillDuration ? 1 : 0);
        final managedAttempt = outcome != 'auto' && !rejectsIdentity;
        expect(downloads, managedAttempt ? 1 : 0);
        expect(probes, managedAttempt && outcome != 'failure' ? 1 : 0);
        if (staged != null) expect(await staged!.exists(), false);
        final report = sources.diagnostics.report();
        expect(report, isNot(contains('private-')));
        expect(report, isNot(contains('synthetic-probe-secret')));
        if (staged != null) expect(report, isNot(contains(staged!.path)));
        if (outcome == 'below' || outcome == 'rounds-to-threshold') {
          expect(report, contains('below-target'));
        }
        if (outcome == 'estimated' || outcome == 'unknown') {
          expect(report, contains('quality-unknown'));
        }
        if (rejectsIdentity) {
          expect(report, contains('insufficient-recording-metadata'));
        }
        if (upgrade) {
          final Map<String, dynamic> diagnostics = jsonDecode(report);
          expect(
            diagnostics['events'],
            contains(containsPair('stage', 'quality')),
          );
        }
      },
    );
  }

  test(
    'a sparse same-ID unavailable SoundCloud detail stops quality playback',
    () async {
      await sources.choose(quality: StreamingQuality.veryHigh);
      final track = groupedQualityRecording(durationMs: 0);
      operation = (request) async {
        expect(request['id'], 'soundcloud');
        expect(request['method'], 'getTrack');
        return {'id': track.trackId, 'available': false};
      };
      final session = MornyeAcquisition(sources)
          .playback(track, Completer<void>().future);
      await expectLater(
        session.next(
          (_, _, _) async => fail('The unavailable recording cannot play.'),
        ),
        throwsA(isA<SourceException>()),
      );
    },
  );

  test('cancelling the staged local probe discards its file and ignores a late result', () async {
    await sources.choose(quality: StreamingQuality.veryHigh);
    final started = Completer<File>();
    final probe = Completer<SourcePlaybackInfo?>();
    final abort = Completer<void>();
    final track = groupedQualityRecording();
    operation = (request) async {
      if (request['method'] == 'getTrack') {
        return qualityTrackDetails(request['id'] as String);
      }
      if (request['method'] == 'hyperstreamResolve') return {'prepare': true};
      if (request['method'] == 'hyperstreamDownload') {
        final file = await File('${request['directory']}/audio.flac')
            .writeAsBytes([4, 5]);
        return {'success': true, 'file_path': file.path};
      }
      return null;
    };
    final session = MornyeAcquisition(
      sources,
      probeAudio: (file, _) {
        started.complete(file);
        return probe.future;
      },
    ).playback(track, abort.future);
    final assertion = expectLater(
      session.next((_, prepare, _) => prepare()),
      throwsA(isA<SourceException>()),
    );
    final file = await started.future;
    abort.complete();
    await assertion;
    for (var i = 0; i < 20 && await file.parent.exists(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await file.parent.exists(), false);
    probe.complete(
      const SourcePlaybackInfo(sourceId: 'mornye:tidal-web', codec: 'flac'),
    );
    expect(sources.diagnostics.report(), isNot(contains('"stage": "quality"')));
  });

  test(
    'a short staged playback timeout keeps time for the original source',
    () async {
      await sources.choose(quality: StreamingQuality.veryHigh);
      final track = groupedQualityRecording();
      final probe = Completer<SourcePlaybackInfo?>();
      Directory? staged;
      operation = (request) async {
        if (request['method'] == 'getTrack') {
          return qualityTrackDetails(request['id'] as String);
        }
        if (request['method'] == 'hyperstreamResolve') {
          return request['id'] == 'tidal-web'
              ? {'prepare': true}
              : {
                  'url': 'https://media.example.test/original',
                  'bitrate_kbps': 160,
                };
        }
        if (request['method'] == 'hyperstreamDownload') {
          staged = Directory(request['directory'] as String);
          final file = await File('${staged!.path}/audio.flac')
              .writeAsBytes([4, 5]);
          return {'success': true, 'file_path': file.path};
        }
        return null;
      };
      final session = MornyeAcquisition(
        sources,
        playbackBudget: const Duration(milliseconds: 900),
        probeAudio: (_, _) => probe.future,
      ).playback(track, Completer<void>().future);
      final result = await session.next((result, _, _) async => result);
      expect(result['sourceId'], track.sourceId);
      expect(
        session.remainingBudget,
        greaterThan(const Duration(milliseconds: 250)),
      );
      expect(staged, isNotNull);
      for (var i = 0; i < 20 && await staged!.exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await staged!.exists(), false);
      probe.complete(null);
      expect(sources.diagnostics.report(), contains('"timeout"'));
    },
  );

  for (final (provider, prefix) in [
    ('tidal-web', 'tidal'),
    ('qobuz-web', 'qobuz'),
  ]) {
    for (final outcome in [
      'grouped',
      'discovered',
      'wrong-prefix',
      'wrong-number',
    ]) {
      test(
        'quality playback compares and stages $provider numeric media IDs: $outcome',
        () async {
          const number = '12345';
          final catalogId = '$prefix:$number';
          final wrongPrefix = prefix == 'tidal' ? 'qobuz' : 'tidal';
          sources.extensions = [
            MornyeExtension(extension('soundcloud')),
            MornyeExtension(extension(provider)),
          ];
          await sources.choose(
            audio: provider,
            quality: StreamingQuality.veryHigh,
          );
          final original = groupedQualityRecording();
          final alternate = SourceReference(
            sourceId: 'mornye:$provider',
            trackId: catalogId,
            isrc: original.isrc,
            catalogMetadata: original.catalogMetadata,
          );
          final track = original.withAlternates(
            outcome == 'grouped' ? [alternate] : [],
          );
          final matches = outcome == 'grouped' || outcome == 'discovered';
          var resolveCalls = 0;
          var downloadCalls = 0;
          operation = (request) async {
            if (request['id'] == 'soundcloud') {
              expect(request['method'], 'hyperstreamResolve');
              return {
                'url': 'https://media.example.test/original',
                'bitrate_kbps': 160,
              };
            }
            switch (request['method']) {
              case 'checkAvailability':
                expect(outcome, isNot('grouped'));
                return {'available': true, 'track_id': 12345};
              case 'getTrack':
                expect(request['args'], [
                  outcome == 'grouped' ? catalogId : number,
                ]);
                return qualityTrackDetails(
                  provider,
                  overrideId: switch (outcome) {
                    'wrong-prefix' => '$wrongPrefix:$number',
                    'wrong-number' => '$prefix:12346',
                    _ => catalogId,
                  },
                );
              case 'hyperstreamResolve':
                resolveCalls++;
                expect(request['args'].first, number);
                return {'prepare': true};
              case 'hyperstreamDownload':
                downloadCalls++;
                expect(request['args'].first, number);
                final file = await File('${request['directory']}/media.flac')
                    .writeAsBytes([7, 8, 9]);
                return {'success': true, 'file_path': file.path};
            }
            return null;
          };
          final session = MornyeAcquisition(
            sources,
            probeAudio: (_, sourceId) async =>
                SourcePlaybackInfo(sourceId: sourceId, codec: 'flac'),
          ).playback(track, Completer<void>().future);
          final sourceId = await session.next((result, prepare, _) async {
            if (result['prepare'] == true) {
              final file = await prepare();
              try {
                expect(await file.file.readAsBytes(), [7, 8, 9]);
                expect(identical(await prepare(), file), true);
              } finally {
                await file.dispose();
              }
            }
            return result['sourceId'];
          });
          expect(sourceId, matches ? alternate.sourceId : original.sourceId);
          expect(resolveCalls, matches ? 1 : 0);
          expect(downloadCalls, matches ? 1 : 0);
          expect(alternate.identity, 'mornye:$provider/$catalogId');
          final diagnostics = sources.diagnostics;
          expect(
            diagnostics.recording(alternate.sourceId, catalogId),
            diagnostics.recording(alternate.sourceId, number),
          );
          expect(
            diagnostics.recording(alternate.sourceId, '$wrongPrefix:$number'),
            isNot(diagnostics.recording(alternate.sourceId, number)),
          );
          expect(diagnostics.report(), isNot(contains(catalogId)));
        },
      );
    }
  }

  for (final status in [404, 429]) {
    test(
      'grouped Auto playback restores stable IDs and falls back after $status',
      () async {
        const metadata = (title: 'Song', artist: 'Artist', durationMs: 120000);
        const ref = SourceReference(
          sourceId: 'mornye:qobuz-web',
          trackId: 'primary',
          isrc: 'USABC2200123',
          catalogMetadata: metadata,
          alternates: [
            SourceReference(
              sourceId: 'mornye:soundcloud',
              trackId: 'alternate',
              isrc: 'USABC2200123',
              catalogMetadata: metadata,
            ),
          ],
        );
        final saved = SourceReference.fromJson(
          jsonDecode(jsonEncode(ref.toJson())),
          catalogMetadata: metadata,
        );
        expect(saved.identity, ref.identity);
        expect(saved.alternates.single.identity, 'mornye:soundcloud/alternate');
        final calls = <String>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          calls.add('${request['id']}/${request['args'][0]}');
          if (request['id'] == 'qobuz-web') {
            throw MornyeHostException('HTTP $status');
          }
          return {'url': 'https://media.example.test/audio'};
        };
        await sources.choose(audio: 'soundcloud');
        final player = MornyeAcquisition(sources);
        final result = await player.resolve(saved, Completer<void>().future);
        expect(result['sourceId'], 'mornye:soundcloud');
        expect(calls, ['qobuz-web/primary', 'soundcloud/alternate']);
        if (status == 429) {
          calls.clear();
          await player.resolve(saved, Completer<void>().future);
          expect(calls, ['soundcloud/alternate']);
        }
      },
    );
  }

  for (final notFound in [false, true]) {
    test(
      'Spotify playback falls back after Qobuz ${notFound ? '404' : 'no match'}',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final calls = <(String, String)>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          final id = request['id'] as String;
          final method = request['method'] as String;
          calls.add((id, method));
          if (method == 'getTrack') {
            expect(request['args'], [_spotifyRecording.trackId]);
            return _spotifyMetadata;
          }
          if (method == 'checkAvailability') {
            final args = request['args'] as List;
            expect(args.take(3), ['SYNTHETICISRC', 'Song', 'Artist']);
            expect(args[3]['spotify_id'], _spotifyRecording.trackId);
            expect(args[3]['duration_ms'], 120000);
            return id == 'qobuz-web' && !notFound
                ? {'available': false}
                : {'available': true, 'track_id': '$id-match'};
          }
          expect(request['args'][0], '$id-match');
          if (id == 'qobuz-web') {
            return {'success': false, 'error_message': 'HTTP 404'};
          }
          return {'url': 'https://media.example.test/audio'};
        };

        final resolved = await MornyeAcquisition(sources)
            .resolve(_spotifyRecording, Completer<void>().future);
        expect(resolved['sourceId'], 'mornye:tidal-web');
        expect(calls, [
          ('spotify-web', 'getTrack'),
          ('qobuz-web', 'checkAvailability'),
          if (notFound) ('qobuz-web', 'hyperstreamResolve'),
          ('tidal-web', 'checkAvailability'),
          ('tidal-web', 'hyperstreamResolve'),
        ]);
        expect(sources.audioProvider, 'qobuz-web');
      },
    );
  }

  for (final remembered in [false, true]) {
    test(
      'Spotify routes around a rate-limited ${remembered ? 'remembered match' : 'preferred source'}',
      () async {
        await sources.choose(audio: 'qobuz-web');
        sources.extensions = [
          MornyeExtension(extension('amazon')),
          MornyeExtension(extension('deezer')),
          ...sources.extensions,
        ];
        if (remembered) {
          await sources.rememberSpotifyMatch(
            _spotifyRecording.trackId,
            const SourceReference(
              sourceId: 'mornye:qobuz-web',
              trackId: 'saved',
            ),
          );
        }
        final audioCalls = <(String, String)>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          final id = request['id'] as String;
          final method = request['method'] as String;
          if (id == 'spotify-web') return _spotifyMetadata;
          audioCalls.add((id, method));
          if (id == 'qobuz-web') {
            if (!remembered) throw MornyeHostException('HTTP 429');
            expect(request['args'][0], 'saved');
            return {'success': false, 'error_message': 'HTTP 429'};
          }
          if (method == 'checkAvailability') {
            return {'available': true, 'track_id': '$id-match'};
          }
          return {'url': 'https://media.example.test/audio'};
        };
        final result = await MornyeAcquisition(sources)
            .resolve(_spotifyRecording, Completer<void>().future);
        expect(result['sourceId'], 'mornye:ytmusic-spotiflac');
        expect(audioCalls, [
          (
            'qobuz-web',
            remembered ? 'hyperstreamResolve' : 'checkAvailability',
          ),
          ('ytmusic-spotiflac', 'checkAvailability'),
          ('ytmusic-spotiflac', 'hyperstreamResolve'),
        ]);

        audioCalls.clear();
        const nextTrack = SourceReference(
          sourceId: 'mornye:spotify-web',
          trackId: 'next-song',
        );
        await MornyeAcquisition(sources)
            .resolve(nextTrack, Completer<void>().future);
        await MornyeAcquisition(sources)
            .resolve(_spotifyRecording, Completer<void>().future);
        expect(audioCalls, [
          for (final _ in [nextTrack, _spotifyRecording]) ...[
            ('ytmusic-spotiflac', 'checkAvailability'),
            ('ytmusic-spotiflac', 'hyperstreamResolve'),
          ],
        ]);
        expect(sources.audioProvider, 'qobuz-web');
      },
    );
  }

  test(
    'Spotify exhaustion leaves rate-limited sources cooling without duplicates',
    () async {
      await sources.choose(audio: 'qobuz-web');
      sources.extensions = sources.extensions
          .where(
            (item) =>
                !item.audio || ['qobuz-web', 'tidal-web'].contains(item.id),
          )
          .toList();
      final attempts = <String>[];
      operation = (request) async {
        if (request['op'] == 'pending') return null;
        if (request['method'] == 'getTrack') return _spotifyMetadata;
        expect(request['method'], 'checkAvailability');
        attempts.add(request['id'] as String);
        return {'available': false, 'reason': 'HTTP 429'};
      };
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          MornyeAcquisition(sources)
              .resolve(_spotifyRecording, Completer<void>().future),
          throwsA(
            isA<SourceException>().having(
              (error) => error.retryable,
              'retryable',
              false,
            ),
          ),
        );
        expect(attempts, ['qobuz-web', 'tidal-web']);
      }
    },
  );

  for (final (isrc, failure, fallsBack) in [
    ('US-ABC-24-12345', 'HTTP 429', true),
    ('US-ABC-24-12345', 'All Qobuz download providers failed: HTTP 400', true),
    ('US-ABC-24-12345', 'HTTP 400', false),
    (
      'US-ABC-24-12345',
      'All Qobuz download providers failed: HTTP 400 request_auth_invalid',
      false,
    ),
    (
      'US-ABC-24-12345',
      'All Qobuz download providers failed: HTTP 400 HTTP 403',
      false,
    ),
    ('US-ABC-24-12345', 'HTTP 403', false),
    ('US-ABC-24-12345', 'HTTP 429 rights restricted', false),
    (null, 'HTTP 429', false),
    ('invalid-isrc', 'HTTP 429', false),
  ]) {
    test(
      'Direct Qobuz fallback enforces recording identity ($isrc, $failure)',
      () async {
        final track = SourceReference(
          sourceId: 'mornye:qobuz-web',
          trackId: 'qobuz-direct-id',
          isrc: isrc,
        );
        final calls = <(String, String)>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          final id = request['id'] as String;
          final method = request['method'] as String;
          final args = request['args'] as List;
          calls.add((id, method));
          if (id == 'qobuz-web') {
            expect(args.first, 'qobuz-direct-id');
            return {'success': false, 'error_message': failure};
          }
          if (method == 'checkAvailability') {
            expect(args.take(3), ['USABC2412345', '', '']);
            expect(args[3], isNot(contains('spotify_id')));
            expect(args[3], isNot(contains('track')));
            return {'available': true, 'track_id': '$id-match'};
          }
          expect(args.first, '$id-match');
          if (method == 'getTrack') {
            return {
              'isrc': id == 'soundcloud' ? 'usabc2412345' : 'USABC2412346',
            };
          }
          expect(id, 'soundcloud');
          return {'url': 'https://media.example.test/audio'};
        };
        final result = MornyeAcquisition(sources)
            .resolve(track, Completer<void>().future);
        if (fallsBack) {
          expect(await result, containsPair('sourceId', 'mornye:soundcloud'));
        } else {
          await expectLater(result, throwsA(isA<SourceException>()));
        }
        expect(calls, [
          ('qobuz-web', 'hyperstreamResolve'),
          if (fallsBack) ...[
            if (failure.contains('HTTP 400')) ...[
              ('tidal-web', 'checkAvailability'),
              ('tidal-web', 'getTrack'),
            ],
            ('ytmusic-spotiflac', 'checkAvailability'),
            ('ytmusic-spotiflac', 'getTrack'),
            ('soundcloud', 'checkAvailability'),
            ('soundcloud', 'getTrack'),
            ('soundcloud', 'hyperstreamResolve'),
          ],
        ]);
      },
    );
  }

  for (final (scenario, detail, alternate, recovers) in [
    (
      'matching details',
      {..._searchRecording, 'isrc': 'USABC2412345'},
      {..._searchRecording, 'id': 'tidal-match', 'isrc': 'USABC2412345'},
      true,
    ),
    (
      'sparse detail',
      {'id': 'searched-recording', 'isrc': 'USABC2412345'},
      null,
      false,
    ),
    ('missing recording code', _searchRecording, null, false),
    (
      'different original ID',
      {..._searchRecording, 'id': 'wrong-id', 'isrc': 'USABC2412345'},
      null,
      false,
    ),
    (
      'alternate with duplicate code and conflicting duration',
      {..._searchRecording, 'isrc': 'USABC2412345'},
      {
        ..._searchRecording,
        'id': 'tidal-match',
        'isrc': 'USABC2412345',
        'duration_ms': 1210000,
      },
      false,
    ),
  ]) {
    test('Direct Qobuz enriches identity once ($scenario)', () async {
      final track = MornyeProvider.parseSearch('qobuz-web', [
        {..._searchRecording, 'item_type': 'track'},
      ]).tracks.single.source!;
      final calls = <(String, String)>[];
      operation = (request) async {
        if (request['op'] == 'pending') return null;
        final id = request['id'] as String;
        final method = request['method'] as String;
        calls.add((id, method));
        switch ((id, method)) {
          case ('qobuz-web', 'hyperstreamResolve'):
            return {
              'success': false,
              'error_message': 'All Qobuz download providers failed: HTTP 400',
            };
          case ('qobuz-web', 'getTrack'):
            expect(request['args'], [track.trackId]);
            return detail;
          case ('tidal-web', 'checkAvailability'):
            expect(request['args'], [
              'USABC2412345',
              'Song',
              'Artist',
              {'duration_ms': 120000},
            ]);
            return {'available': true, 'track_id': 'tidal-match'};
          case ('tidal-web', 'getTrack'):
            return alternate;
          case ('tidal-web', 'hyperstreamResolve'):
            return {'url': 'https://media.example.test/audio'};
          case (_, 'checkAvailability'):
            return {'available': false};
        }
        fail('Unexpected provider call: $id $method');
      };
      final result = MornyeAcquisition(sources)
          .resolve(track, Completer<void>().future);
      if (recovers) {
        expect(await result, containsPair('sourceId', 'mornye:tidal-web'));
      } else {
        await expectLater(
          result,
          throwsA(
            isA<SourceException>()
                .having((error) => error.retryable, 'retryable', false)
                .having(
                  (error) => error.facts?.reasons,
                  'reasons',
                  contains(
                    alternate == null
                        ? 'insufficient-recording-metadata'
                        : 'all-audio-providers-failed',
                  ),
                ),
          ),
        );
      }
      expect(calls.where((call) => call.$1 == 'qobuz-web'), [
        ('qobuz-web', 'hyperstreamResolve'),
        ('qobuz-web', 'getTrack'),
      ]);
      if (alternate == null) expect(calls, hasLength(2));
      if (!recovers) {
        expect(
          calls.where((call) => call.$2 == 'hyperstreamResolve'),
          hasLength(1),
        );
      }
    });
  }

  test(
    'Direct Qobuz skips enrichment when the search identity is sparse',
    () async {
      final track = MornyeProvider.parseSearch('qobuz-web', [
        {'id': 'sparse', 'name': 'Song', 'item_type': 'track'},
      ]).tracks.single.source!;
      operation = (request) async {
        if (request['op'] == 'pending') return null;
        expect(
          (request['id'], request['method']),
          ('qobuz-web', 'hyperstreamResolve'),
        );
        return {
          'success': false,
          'error_message': 'All Qobuz download providers failed: HTTP 400',
        };
      };
      await expectLater(
        MornyeAcquisition(sources).resolve(track, Completer<void>().future),
        throwsA(
          isA<SourceException>()
              .having((error) => error.retryable, 'retryable', false)
              .having(
                (error) => error.message,
                'message',
                contains('same recording could not be verified'),
              ),
        ),
      );
    },
  );

  for (final (method, failure, flags, recovers)
      in <(String, String, Map<String, dynamic>, bool)>[
        ('hyperstreamResolve', 'Provider call failed', {}, true),
        ('checkAvailability', 'Provider call failed', {}, false),
        (
          'hyperstreamResolve',
          'Provider call failed',
          {'skip_fallback': true},
          false,
        ),
        (
          'hyperstreamResolve',
          'Provider call failed',
          {'session_preflight': true},
          false,
        ),
        ('hyperstreamResolve', 'HTTP 403 rights restricted', {}, false),
        ('hyperstreamResolve', 'preview url only', {}, false),
        ('hyperstreamResolve', 'HTTP 401 request_auth_invalid', {}, false),
        ('hyperstreamResolve', 'request cancelled', {}, false),
      ]) {
    test(
      'Spotify moves past Qobuz 403 and scopes Tidal $method failure ($failure $flags)',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final calls = <(String, String)>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          final id = request['id'] as String;
          final called = request['method'] as String;
          calls.add((id, called));
          switch ((id, called)) {
            case ('spotify-web', 'getTrack'):
              return _spotifyMetadata;
            case ('qobuz-web', 'checkAvailability'):
              return {'available': false, 'reason': 'HTTP 403 access denied'};
            case ('tidal-web', _) when called == method:
              return {'success': false, 'error_message': failure, ...flags};
            case ('ytmusic-spotiflac', 'checkAvailability'):
              return {
                'success': false,
                'error_message': 'provider_unavailable',
              };
            case (_, 'checkAvailability'):
              return {'available': true, 'track_id': '$id-match'};
            case ('soundcloud', 'hyperstreamResolve'):
              expect(request['args'].first, 'soundcloud-match');
              return {'url': 'https://media.example.test/audio'};
          }
          fail('Unexpected provider call: $id $called');
        };
        final result = MornyeAcquisition(sources)
            .resolve(_spotifyRecording, Completer<void>().future);
        if (recovers) {
          expect(await result, containsPair('sourceId', 'mornye:soundcloud'));
        } else {
          await expectLater(result, throwsA(isA<SourceException>()));
        }
        expect(calls, [
          ('spotify-web', 'getTrack'),
          ('qobuz-web', 'checkAvailability'),
          ('tidal-web', 'checkAvailability'),
          if (method == 'hyperstreamResolve') ('tidal-web', method),
          if (recovers) ...[
            ('ytmusic-spotiflac', 'checkAvailability'),
            ('soundcloud', 'checkAvailability'),
            ('soundcloud', 'hyperstreamResolve'),
          ],
        ]);
      },
    );
  }

  for (final (provider, downloadFailure, recovers) in [
    ('amazon', 'recording_unavailable', true),
    ('amazon', 'recording_unavailable HTTP 403 territory_restricted', false),
    ('deezer', 'provider call failed', true),
    ('deezer', 'HTTP 403 request_auth_invalid', false),
  ]) {
    test(
      '$provider preparation recovery follows verification ($downloadFailure)',
      () async {
        sources.extensions = [
          ...sources.extensions,
          MornyeExtension(extension(provider)),
        ];
        final search = {
          'id': '$provider-selection',
          'name': 'paranoia',
          'artists': 'KENTENSHI',
          'duration_ms': provider == 'amazon' ? 0 : 129000,
          'item_type': 'track',
        };
        final track = MornyeProvider.parseSearch(provider, [
          search,
        ]).tracks.single.source!;
        var verified = false;
        final calls = <(String, String)>[];
        operation = (request) async {
          final id = request['id'] as String;
          if (request['op'] == 'pending') {
            return !verified
                ? _pendingVerification(request['id'] as String)
                : null;
          }
          if (request['op'] == 'verify') {
            verified = true;
            return {'authenticated': true};
          }
          final method = request['method'] as String;
          calls.add((id, method));
          switch ((id, method)) {
            case (final source, 'hyperstreamResolve') when source == provider:
              return verified
                  ? {'prepare': true}
                  : {'needs_verification': true};
            case (final source, 'hyperstreamDownload') when source == provider:
              return {'success': false, 'error_code': downloadFailure};
            case (final source, 'getTrack') when source == provider:
              expect(request['args'], [track.trackId]);
              return {...search, 'isrc': 'USABC2412345', 'duration_ms': 129000};
            case ('tidal-web', 'checkAvailability'):
              expect(request['args'], [
                'USABC2412345',
                'paranoia',
                'KENTENSHI',
                {'duration_ms': 129000},
              ]);
              return {'available': true, 'track_id': 'tidal-match'};
            case ('tidal-web', 'getTrack'):
              return {
                ...search,
                'id': 'tidal-match',
                'isrc': 'USABC2412345',
                'duration_ms': 129000,
              };
            case ('tidal-web', 'hyperstreamResolve'):
              return {'url': 'https://media.example.test/audio'};
          }
          fail('Unexpected provider call: $id $method');
        };
        Future<String> play() =>
            MornyeAcquisition(sources)
                .playback(track, Completer<void>().future)
                .next((result, prepare, _) async {
                  if (result['prepare'] == true) await prepare();
                  return result['sourceId'] as String;
                });
        await expectLater(play(), throwsA(isA<ProviderVerificationRequired>()));
        expect(calls, [(provider, 'hyperstreamResolve')]);
        expect(await sources.verify(provider), isTrue);
        if (recovers) {
          expect(await play(), 'mornye:tidal-web');
        } else {
          await expectLater(
            play(),
            throwsA(
              isA<SourceException>().having(
                (error) => error.facts?.reasons,
                'reasons',
                contains(
                  provider == 'amazon'
                      ? 'rights-restricted'
                      : 'request-auth-invalid',
                ),
              ),
            ),
          );
        }
        expect(calls, [
          (provider, 'hyperstreamResolve'),
          (provider, 'hyperstreamResolve'),
          (provider, 'hyperstreamDownload'),
          if (recovers) ...[
            (provider, 'getTrack'),
            ('tidal-web', 'checkAvailability'),
            ('tidal-web', 'getTrack'),
            ('tidal-web', 'hyperstreamResolve'),
          ],
        ]);
      },
    );
  }

  test('Grouped Qobuz quality fallback skips the failed original and verifies its known alternate', () async {
    await sources.choose(quality: StreamingQuality.lossless);
    const metadata = (title: 'Song', artist: 'Artist', durationMs: 120000);
    const track = SourceReference(
      sourceId: 'mornye:qobuz-web',
      trackId: 'qobuz-recording',
      isrc: 'USABC2412345',
      catalogMetadata: metadata,
      alternates: [
        SourceReference(
          sourceId: 'mornye:soundcloud',
          trackId: 'soundcloud-recording',
          isrc: 'USABC2412345',
          catalogMetadata: metadata,
        ),
      ],
    );
    final calls = <(String, String)>[];
    operation = (request) async {
      if (request['op'] == 'pending') return null;
      final id = request['id'] as String;
      final method = request['method'] as String;
      calls.add((id, method));
      switch ((id, method)) {
        case ('qobuz-web', 'hyperstreamResolve'):
          return {
            'success': false,
            'error_message': 'All Qobuz download providers failed: HTTP 400',
          };
        case ('soundcloud', 'getTrack'):
          expect(request['args'], ['soundcloud-recording']);
          return {
            ..._searchRecording,
            'id': 'soundcloud-recording',
            'isrc': 'USABC2412345',
          };
        case ('soundcloud', 'hyperstreamResolve'):
          expect(request['args'].first, 'soundcloud-recording');
          return {'url': 'https://media.example.test/audio'};
      }
      fail('Unexpected provider call: $id $method');
    };
    final resolved = await MornyeAcquisition(sources)
        .resolve(track, Completer<void>().future);
    expect(resolved['sourceId'], 'mornye:soundcloud');
    expect(calls, [
      ('qobuz-web', 'hyperstreamResolve'),
      ('soundcloud', 'getTrack'),
      ('soundcloud', 'hyperstreamResolve'),
    ]);
  });

  for (final (primary, grouped, scout, recover, failure) in [
    ('tidal-web', true, false, true, 'Provider call failed'),
    ('soundcloud', true, false, true, 'Provider call failed'),
    ('soundcloud', true, true, true, 'Provider call failed'),
    ('tidal-web', false, false, false, 'Provider call failed'),
    ('soundcloud', false, false, false, 'Provider call failed'),
    ('tidal-web', true, false, false, 'HTTP 403 request_auth_invalid'),
  ]) {
    test(
      'Tidal statusless recovery respects grouped identity ($primary grouped=$grouped scout=$scout $failure)',
      () async {
        if (scout) await sources.choose(quality: StreamingQuality.lossless);
        const metadata = (title: 'Song', artist: 'Artist', durationMs: 120000);
        const code = 'USABC2412345';
        final track = SourceReference(
          sourceId: 'mornye:$primary',
          trackId: '$primary-recording',
          isrc: code,
          catalogMetadata: metadata,
          alternates: [
            if (primary != 'tidal-web')
              const SourceReference(
                sourceId: 'mornye:tidal-web',
                trackId: 'tidal-web-recording',
                isrc: code,
                catalogMetadata: metadata,
              ),
            if (grouped)
              const SourceReference(
                sourceId: 'mornye:ytmusic-spotiflac',
                trackId: 'grouped-alternate',
                isrc: code,
                catalogMetadata: metadata,
              ),
          ],
        );
        final calls = <(String, String)>[];
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          final id = request['id'] as String;
          final method = request['method'] as String;
          calls.add((id, method));
          switch ((id, method)) {
            case ('soundcloud', 'hyperstreamResolve'):
              return scout
                  ? {'url': 'https://media.example.test/original'}
                  : {'success': false, 'error_message': 'HTTP 404'};
            case ('tidal-web', 'getTrack'):
              return {
                ..._searchRecording,
                'id': 'tidal-web-recording',
                'isrc': code,
              };
            case ('tidal-web', 'hyperstreamResolve'):
              return {'success': false, 'error_message': failure};
            case ('ytmusic-spotiflac', 'getTrack'):
              expect(request['args'], ['grouped-alternate']);
              return {
                ..._searchRecording,
                'id': 'grouped-alternate',
                'isrc': code,
              };
            case ('ytmusic-spotiflac', 'hyperstreamResolve'):
              expect(request['args'].first, 'grouped-alternate');
              return {'url': 'https://media.example.test/audio'};
          }
          fail('Unexpected provider call: $id $method');
        };
        final result = MornyeAcquisition(sources)
            .resolve(track, Completer<void>().future);
        if (recover) {
          expect(
            await result,
            containsPair(
              'sourceId',
              scout ? 'mornye:soundcloud' : 'mornye:ytmusic-spotiflac',
            ),
          );
        } else {
          await expectLater(result, throwsA(isA<SourceException>()));
        }
        expect(calls, [
          if (primary == 'soundcloud' && !scout)
            ('soundcloud', 'hyperstreamResolve'),
          if (scout) ('tidal-web', 'getTrack'),
          ('tidal-web', 'hyperstreamResolve'),
          if (scout) ('soundcloud', 'hyperstreamResolve'),
          if (recover && !scout) ...[
            ('ytmusic-spotiflac', 'getTrack'),
            ('ytmusic-spotiflac', 'hyperstreamResolve'),
          ],
        ]);
      },
    );
  }

  test('A local quality timeout preserves a normal primary attempt', () async {
    await sources.choose(quality: StreamingQuality.lossless);
    const metadata = (title: 'Song', artist: 'Artist', durationMs: 120000);
    const track = SourceReference(
      sourceId: 'mornye:qobuz-web',
      trackId: 'primary',
      isrc: 'USABC2412345',
      catalogMetadata: metadata,
      alternates: [
        SourceReference(
          sourceId: 'mornye:soundcloud',
          trackId: 'different-master',
          isrc: 'USABC2412345',
          catalogMetadata: metadata,
        ),
      ],
    );
    sources.extensions = sources.extensions
        .where(
          (extension) => ['qobuz-web', 'soundcloud'].contains(extension.id),
        )
        .toList();
    final qualityProbe = Completer<Map<String, String>>();
    var primaryResolves = 0;
    operation = (request) async {
      if (request['op'] == 'cancel') {
        if (!qualityProbe.isCompleted) qualityProbe.complete({});
        return null;
      }
      switch ((request['id'], request['method'])) {
        case ('qobuz-web', 'hyperstreamResolve'):
          if (++primaryResolves == 1) return qualityProbe.future;
          return {'url': 'https://media.example.test/primary'};
        case ('soundcloud', 'getTrack'):
          return {'isrc': 'USABC2412346'};
      }
      fail('Unexpected provider call: $request');
    };
    final result = await MornyeAcquisition(
      sources,
      playbackBudget: const Duration(milliseconds: 900),
    ).resolve(track, Completer<void>().future);
    expect(result['sourceId'], track.sourceId);
    expect(primaryResolves, 2);
  });

  test('Spotify exhaustion tries enabled audio once and imports stay on the preference', () async {
    await sources.choose(audio: 'qobuz-web');
    sources.extensions = [
      ...sources.extensions,
      MornyeExtension(extension('qobuz-web')),
      MornyeExtension({...extension('disabled-audio'), 'enabled': false}),
    ];
    final matches = <String>[];
    final searches = <String>[];
    operation = (request) async {
      if (request['method'] == 'getTrack') return _spotifyMetadata;
      if (request['method'] == 'customSearch') {
        searches.add(request['id'] as String);
        return [];
      }
      expect(request['method'], 'checkAvailability');
      matches.add(request['id'] as String);
      return {'available': false};
    };
    final acquisition = MornyeAcquisition(sources);
    await expectLater(
      acquisition.resolve(_spotifyRecording, Completer<void>().future),
      throwsA(
        isA<SourceException>().having((e) => e.retryable, 'retryable', false),
      ),
    );
    expect(matches, [
      'qobuz-web',
      'tidal-web',
      'ytmusic-spotiflac',
      'soundcloud',
    ]);
    expect(searches, matches);
    matches.clear();
    searches.clear();
    await expectLater(
      acquisition.download(_spotifyRecording, Completer<void>().future),
      throwsA(isA<SourceException>()),
    );
    expect(matches, ['qobuz-web']);
    expect(searches, isEmpty);
    expect(sources.audioProvider, 'qobuz-web');
  });

  for (final cancelled in [false, true]) {
    test(
      'hung Qobuz request ${cancelled ? 'aborts without fallback' : 'times out and falls back'}',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final abort = Completer<void>();
        final started = Completer<String>();
        final cancelledRequest = Completer<String>();
        final matches = <String>[];
        operation = (request) async {
          if (request['op'] == 'cancel') {
            cancelledRequest.complete(request['request_id'] as String);
            return null;
          }
          if (request['method'] == 'getTrack') return _spotifyMetadata;
          if (request['method'] == 'hyperstreamResolve') {
            return {'url': 'https://media.example.test/audio'};
          }
          final id = request['id'] as String;
          matches.add(id);
          if (id == 'qobuz-web') {
            started.complete(request['request_id'] as String);
            await cancelledRequest.future;
            return {'available': false};
          }
          return {'available': true, 'track_id': '$id-match'};
        };
        final result = MornyeAcquisition(
          sources,
          playbackBudget: const Duration(seconds: 1),
        ).resolve(_spotifyRecording, abort.future);
        final finished = cancelled
            ? expectLater(result, throwsA(isA<SourceException>()))
            : expectLater(
                result,
                completion(containsPair('sourceId', 'mornye:tidal-web')),
              );
        final requestId = await started.future.timeout(
          const Duration(seconds: 3),
        );
        if (cancelled) abort.complete();
        await finished;
        expect(
          await cancelledRequest.future.timeout(const Duration(seconds: 3)),
          requestId,
        );
        expect(matches, cancelled ? ['qobuz-web'] : ['qobuz-web', 'tidal-web']);
      },
    );
  }

  test('Spotify search runs after exact matches fail and rejects unrelated results', () async {
    await sources.choose(audio: 'qobuz-web');
    final calls = <(String, String)>[];
    operation = (request) async {
      final id = request['id'] as String;
      final method = request['method'] as String;
      calls.add((id, method));
      switch (method) {
        case 'getTrack':
          return _spotifyMetadata;
        case 'checkAvailability':
          return id == 'qobuz-web'
              ? {'available': true, 'track_id': 'unavailable-recording'}
              : {'available': false};
        case 'customSearch':
          expect(request['args'], [
            'Song Artist',
            {'limit': 8, 'type': 'track'},
          ]);
          expect(id, 'qobuz-web');
          return [
            {..._searchRecording, 'id': 'different-artist', 'artists': 'Other'},
            {..._searchRecording, 'id': 'wrong-length', 'duration_ms': 145000},
            {..._searchRecording, 'name': ' SONG ', 'artists': 'ARTIST'},
          ];
        case 'hyperstreamResolve':
          if (request['args'][0] == 'unavailable-recording') {
            return {
              'success': false,
              'error_message': 'All Qobuz download providers failed (HTTP 404)',
            };
          }
          expect(request['args'][0], _searchRecording['id']);
          return {'url': 'https://media.example.test/audio'};
      }
    };

    final resolved = await MornyeAcquisition(sources)
        .resolve(_spotifyRecording, Completer<void>().future);
    expect(resolved['sourceId'], 'mornye:qobuz-web');
    expect(calls, [
      ('spotify-web', 'getTrack'),
      ('qobuz-web', 'checkAvailability'),
      ('qobuz-web', 'hyperstreamResolve'),
      ('tidal-web', 'checkAvailability'),
      ('ytmusic-spotiflac', 'checkAvailability'),
      ('soundcloud', 'checkAvailability'),
      ('qobuz-web', 'customSearch'),
      ('qobuz-web', 'hyperstreamResolve'),
    ]);
  });

  group('Spotify matching with sparse catalog metadata', () {
    test('uses playlist metadata for availability and exact search', () async {
      await sources.choose(audio: 'qobuz-web');
      final track = MornyeProvider.parseTrack('spotify-web', {
        ..._spotifyMetadata,
        'name': 'Earlier catalog title',
      });
      operation = (request) async {
        final args = request['args'] as List;
        switch (request['method']) {
          case 'getTrack':
            expect(args, [_spotifyRecording.trackId]);
            return {
              'id': _spotifyRecording.trackId,
              'name': 'Song',
              'artists': 'Unknown artist',
              'duration_ms': 0,
            };
          case 'checkAvailability':
            expect(args, [
              'SYNTHETICISRC',
              'Song',
              'Artist',
              {
                'spotify_id': _spotifyRecording.trackId,
                'duration_ms': 120000,
                'track': _spotifyMetadata,
              },
            ]);
            return {'available': false};
          case 'customSearch':
            expect(args.first, 'Song Artist');
            return [_searchRecording];
          case 'hyperstreamResolve':
            expect(args.first, _searchRecording['id']);
            return {'url': 'https://media.example.test/audio'};
        }
        fail('Unexpected provider method: ${request['method']}');
      };

      final resolved = await MornyeAcquisition(sources)
          .resolve(track.source!, Completer<void>().future);
      expect(resolved, containsPair('sourceId', 'mornye:qobuz-web'));
    });

    test(
      'restored title alone requires confirmation for exact titles',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final track = Track.fromJson({
          'id': 'external:mornye:spotify-web:spotify-recording',
          'title': 'Song',
          'source': _spotifyRecording.toJson(),
        }, saved: true);
        operation = (request) async {
          switch (request['method']) {
            case 'getTrack':
              return {'id': _spotifyRecording.trackId};
            case 'checkAvailability':
              return {'available': false};
            case 'customSearch':
              expect((request['args'] as List).first, 'Song');
              if (request['id'] != 'qobuz-web') return [];
              return [
                _searchRecording,
                {..._searchRecording, 'id': 'other', 'name': 'Different song'},
              ];
          }
          fail('Unexpected provider method: ${request['method']}');
        };

        await expectLater(
          MornyeAcquisition(sources)
              .resolve(track.source!, Completer<void>().future),
          throwsA(
            isA<SpotifyMatchChoiceRequired>().having(
              (error) => error.candidates.map((track) => track.source?.trackId),
              'candidate recording IDs',
              [_searchRecording['id']],
            ),
          ),
        );
      },
    );

    test('no title skips search and reports missing metadata', () async {
      await sources.choose(audio: 'qobuz-web');
      final track = MornyeProvider.parseTrack('spotify-web', {
        'id': _spotifyRecording.trackId,
      });
      operation = (request) async {
        switch (request['method']) {
          case 'getTrack':
            return {'id': _spotifyRecording.trackId};
          case 'checkAvailability':
            return {'available': false};
        }
        fail('Unexpected provider method: ${request['method']}');
      };

      await expectLater(
        MornyeAcquisition(sources)
            .resolve(track.source!, Completer<void>().future),
        throwsA(isA<SourceException>()),
      );
      final events = jsonDecode(sources.diagnostics.report())['events'] as List;
      expect(
        events
            .where((event) => event['stage'] == 'match')
            .expand((event) => event['reasons'] as List),
        contains('insufficient-recording-metadata'),
      );
    });

    test('unavailable Spotify recordings stop before audio matching', () async {
      await sources.choose(audio: 'qobuz-web');
      final track = MornyeProvider.parseTrack('spotify-web', _spotifyMetadata);
      operation = (request) async {
        expect(request['id'], 'spotify-web');
        expect(request['method'], 'getTrack');
        return {'id': _spotifyRecording.trackId, 'is_playable': false};
      };

      await expectLater(
        MornyeAcquisition(sources)
            .resolve(track.source!, Completer<void>().future),
        throwsA(
          isA<SourceException>()
              .having((error) => error.retryable, 'retryable', false)
              .having(
                (error) => error.message,
                'message',
                contains('unavailable from Spotify'),
              ),
        ),
      );
    });
  });

  for (final scenario in ['near', 'different edition', 'ambiguous']) {
    final ambiguous = scenario == 'ambiguous';
    test(
      'Spotify asks about $scenario matches and reuses the saved choice after restore',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final calls = <(String, String)>[];
        operation = (request) async {
          final id = request['id'] as String;
          final method = request['method'] as String;
          calls.add((id, method));
          switch (method) {
            case 'getTrack':
              return _spotifyMetadata;
            case 'checkAvailability':
              return {'available': false};
            case 'customSearch':
              return id == 'tidal-web'
                  ? [
                      {
                        ..._searchRecording,
                        if (scenario == 'near') 'duration_ms': 125000,
                        if (scenario == 'different edition')
                          'name': 'Song (Live)',
                      },
                      if (ambiguous)
                        {..._searchRecording, 'id': 'another-recording'},
                    ]
                  : [];
            case 'hyperstreamResolve':
              expect(id, 'tidal-web');
              expect(request['args'][0], _searchRecording['id']);
              return {'url': 'https://media.example.test/audio'};
          }
        };

        await expectLater(
          MornyeAcquisition(sources)
              .resolve(_spotifyRecording, Completer<void>().future),
          throwsA(
            isA<SpotifyMatchChoiceRequired>().having(
              (error) => error.candidates.map((track) => track.source?.trackId),
              'candidate recording IDs',
              unorderedEquals([
                _searchRecording['id'],
                if (ambiguous) 'another-recording',
              ]),
            ),
          ),
        );
        expect(
          calls.map((call) => call.$2),
          isNot(contains('hyperstreamResolve')),
        );
        const candidate = SourceReference(
          sourceId: 'mornye:tidal-web',
          trackId: 'searched-recording',
        );
        await sources.rememberSpotifyMatch(
          _spotifyRecording.trackId,
          candidate,
        );
        final restored = makeSources();
        addTearDown(restored.dispose);
        await restored.restore();
        expect(
          (await restored.rememberedSpotifyMatch(_spotifyRecording.trackId))
              ?.toJson(),
          candidate.toJson(),
        );

        calls.clear();
        final resolved = await MornyeAcquisition(restored)
            .resolve(_spotifyRecording, Completer<void>().future);
        expect(resolved['sourceId'], 'mornye:tidal-web');
        expect(calls, [
          ('spotify-web', 'getTrack'),
          ('tidal-web', 'hyperstreamResolve'),
        ]);
        expect(restored.audioProvider, 'qobuz-web');
      },
    );
  }

  test('Spotify title with an embedded artist offers a YouTube uploader match for confirmation', () async {
    await sources.choose(audio: 'qobuz-web');
    final resolvedIds = <String>[];
    operation = (request) async {
      switch (request['method']) {
        case 'getTrack':
          return {
            'id': _spotifyRecording.trackId,
            'name': 'Sewerslvt - inpeace',
            'artists': 'Unknown artist',
            'duration_ms': 0,
          };
        case 'checkAvailability':
          return {'available': false};
        case 'customSearch':
          expect((request['args'] as List).first, 'inpeace Sewerslvt');
          return request['id'] == 'ytmusic-spotiflac'
              ? [
                  {
                    'id': 'youtube-recording',
                    'name': 'inpeace',
                    'artists': 'Sewerslvt',
                    'duration_ms': 306000,
                  },
                  {
                    'id': 'youtube-slowed',
                    'name': 'Sewerslvt - inpeace (slowed to perfection)',
                    'artists': 'Cr33kc',
                    'duration_ms': 0,
                  },
                  {
                    'id': 'youtube-upload',
                    'name': 'Sewerslvt - InPeace',
                    'artists': 'Hueman Instrumentality',
                    'duration_ms': 297000,
                  },
                ]
              : [];
        case 'hyperstreamResolve':
          resolvedIds.add((request['args'] as List).first as String);
          return {'url': 'https://media.example.test/audio'};
      }
    };
    await expectLater(
      MornyeAcquisition(sources)
          .resolve(_spotifyRecording, Completer<void>().future),
      throwsA(
        isA<SpotifyMatchChoiceRequired>()
            .having(
              (error) => error.candidates.map(
                (track) => (
                  track.source?.trackId,
                  track.artist,
                  track.duration.inMilliseconds,
                ),
              ),
              'candidate recording IDs, credits and durations',
              [
                ('youtube-recording', 'Sewerslvt', 306000),
                ('youtube-slowed', 'Cr33kc', 0),
                ('youtube-upload', 'Hueman Instrumentality', 297000),
              ],
            )
            .having((error) => error.retryable, 'retryable', false)
            .having((error) => error.facts?.reasons, 'reasons', [
              'recording-choice-required',
            ]),
      ),
    );
    expect(resolvedIds, isEmpty);
    final events = jsonDecode(sources.diagnostics.report())['events'] as List;
    final matchEvent = events.lastWhere((event) => event['stage'] == 'match');
    expect(matchEvent['reasons'], ['recording-choice-required']);
  });

  for (final origin in ['hostCall', 'providerResponse', 'sessionPreflight']) {
    test(
      'Tidal availability 401 reports $origin with redacted details',
      () async {
        const privateDetail =
            'HTTP 401 access denied https://private.example.test/?token=hidden';
        operation = (request) async {
          if (request['op'] == 'pending') return null;
          if (origin == 'hostCall') {
            throw const MornyeHostException(privateDetail);
          }
          if (origin == 'sessionPreflight') {
            throw const MornyeHostException(
              'signed-session-preflight: $privateDetail',
            );
          }
          return {'available': false, 'reason': privateDetail};
        };
        await expectLater(
          sources.execute({
            'op': 'call',
            'id': 'tidal-web',
            'method': 'checkAvailability',
          }),
          throwsA(isA<SourceException>()),
        );

        final report = sources.diagnostics.report();
        expect(report, isNot(contains('private.example.test')));
        expect(report, isNot(contains('token=hidden')));
        final events = jsonDecode(report)['events'] as List;
        final event = events.singleWhere(
          (event) => event['outcome'] == 'failed',
        );
        expect(event, containsPair('source', 'Tidal'));
        expect(event, containsPair('method', 'checkAvailability'));
        expect(event, containsPair('availability_failure_origin', origin));
        expect(event, containsPair('http_status', [401]));
      },
    );
  }

  for (final status in [401, 403]) {
    for (final mode in ['fallback', 'exhausted', 'direct']) {
      test('HTTP $status preserves provider access behavior ($mode)', () async {
        await sources.choose(audio: 'qobuz-web');
        const direct = SourceReference(
          sourceId: 'mornye:qobuz-web',
          trackId: 'qobuz-recording',
        );
        final attempts = <String>[];
        final searches = <String>[];
        operation = (request) async {
          final id = request['id'] as String;
          final reason = 'HTTP $status access denied';
          switch (request['method']) {
            case 'getTrack':
              return _spotifyMetadata;
            case 'checkAvailability':
              attempts.add(id);
              return mode == 'fallback' && id == 'tidal-web'
                  ? {'available': true, 'track_id': 'tidal-match'}
                  : {'available': false, 'reason': reason};
            case 'hyperstreamResolve':
              if (mode == 'direct') {
                attempts.add(id);
                return {'success': false, 'error': reason};
              }
              return {'prepare': true};
            case 'customSearch':
              searches.add(id);
              return [];
          }
          return null;
        };
        final result = MornyeAcquisition(sources).resolve(
          mode == 'direct' ? direct : _spotifyRecording,
          Completer<void>().future,
        );
        if (mode == 'fallback') {
          expect(await result, containsPair('sourceId', 'mornye:tidal-web'));
          expect(attempts, ['qobuz-web', 'tidal-web']);
        } else {
          await expectLater(
            result,
            throwsA(
              isA<SourceException>()
                  .having((error) => error.retryable, 'retryable', false)
                  .having(
                    (error) => error.message,
                    'message',
                    contains('Music sources'),
                  )
                  .having(
                    (error) => error.facts?.reasons,
                    'reasons',
                    contains('access-rejected'),
                  )
                  .having((error) => error.facts?.httpStatuses, 'HTTP status', [
                    status,
                  ]),
            ),
          );
          expect(
            attempts,
            mode == 'direct'
                ? ['qobuz-web']
                : [
                    'qobuz-web',
                    ...sources.enabled
                        .where((item) => item.audio && item.id != 'qobuz-web')
                        .map((item) => item.id),
                  ],
          );
        }
        expect(searches, isEmpty);
      });
    }
  }

  for (final (reason, errorCode, skipFallback) in [
    ('verification_required', null, false),
    ('HTTP 403 geo_blocked', null, false),
    ('HTTP 403 rights restricted', null, false),
    ('HTTP 429 rights restricted', null, false),
    ('HTTP 429', null, true),
    ('HTTP 403 access denied', 'REGION_RESTRICTED', false),
    ('HTTP 403 no match', 'TERRITORY_RESTRICTED', false),
    ('HTTP 403 access denied', null, true),
    ('No match', null, true),
  ]) {
    test(
      'Spotify stops on an explicit provider block (${errorCode ?? reason})',
      () async {
        await sources.choose(audio: 'qobuz-web');
        final matches = <String>[];
        final needsVerification = reason == 'verification_required';
        operation = (request) async {
          if (request['op'] == 'pending') {
            return needsVerification
                ? _pendingVerification(request['id'] as String)
                : null;
          }
          if (request['method'] == 'getTrack') return _spotifyMetadata;
          expect(request['method'], 'checkAvailability');
          matches.add(request['id'] as String);
          return {
            'available': false,
            'reason': reason,
            'error_code': ?errorCode,
            'skip_fallback': skipFallback,
          };
        };
        await expectLater(
          MornyeAcquisition(sources)
              .resolve(_spotifyRecording, Completer<void>().future),
          throwsA(
            needsVerification
                ? isA<ProviderVerificationRequired>().having(
                    (error) => error.providerId,
                    'provider',
                    'qobuz-web',
                  )
                : allOf([
                    isA<SourceException>().having(
                      (e) => e.retryable,
                      'retryable',
                      false,
                    ),
                    if (errorCode != null)
                      isA<SourceException>()
                          .having(
                            (error) => error.facts?.reasons,
                            'reasons',
                            contains('rights-restricted'),
                          )
                          .having(
                            (error) => error.facts?.httpStatuses,
                            'HTTP status',
                            [403],
                          ),
                  ]),
          ),
        );
        expect(matches, ['qobuz-web']);
      },
    );
  }

  for (final (scenario, reply, malformed) in [
    ('no match', {'available': false}, false),
    ('missing availability', <String, dynamic>{}, true),
    ('missing track ID', {'available': true}, true),
    ('blank track ID', {'available': true, 'track_id': ' '}, true),
  ]) {
    test('Spotify reports exhausted matching ($scenario)', () async {
      await sources.choose(audio: 'qobuz-web');
      final expectedProviders = sources.enabled
          .where((item) => item.audio)
          .map((item) => item.id);
      final expectedReason = malformed
          ? 'incomplete-provider-response'
          : 'no-matching-recording';
      final attempts = <String>[];
      final searches = <String>[];
      operation = (request) async {
        if (request['method'] == 'getTrack') return _spotifyMetadata;
        if (request['method'] == 'customSearch') {
          searches.add(request['id'] as String);
          return [];
        }
        expect(request['method'], 'checkAvailability');
        attempts.add(request['id'] as String);
        return reply;
      };
      await expectLater(
        MornyeAcquisition(sources)
            .resolve(_spotifyRecording, Completer<void>().future),
        throwsA(
          isA<SourceException>()
              .having((error) => error.retryable, 'retryable', false)
              .having(
                (error) => error.facts?.reasons,
                'reasons',
                contains(expectedReason),
              )
              .having(
                (error) => error.message,
                'message',
                allOf([
                  for (final provider in expectedProviders)
                    contains(sources.name(provider)),
                  if (!malformed) contains('matching recording'),
                  if (!malformed) isNot(contains('Try another source')),
                ]),
              ),
        ),
      );
      expect(attempts, unorderedEquals(expectedProviders));
      expect(
        searches,
        malformed ? isEmpty : unorderedEquals(expectedProviders),
      );
      final events = jsonDecode(sources.diagnostics.report())['events'] as List;
      final failedMatches = events.where(
        (event) => event['stage'] == 'match' && event['outcome'] == 'failed',
      );
      expect(failedMatches, hasLength(expectedProviders.length));
      for (final event in failedMatches) {
        expect(event['reasons'], contains(expectedReason));
      }
    });
  }

  for (final method in ['hyperstreamResolve', 'hyperstreamDownload']) {
    test('Spotify honors skip_fallback in a $method failure', () async {
      await sources.choose(audio: 'qobuz-web');
      final matches = <String>[];
      operation = (request) async {
        final id = request['id'] as String;
        if (request['method'] == method) {
          return {
            'success': false,
            'error': 'HTTP 403 access denied',
            'skip_fallback': true,
          };
        }
        switch (request['method']) {
          case 'getTrack':
            return _spotifyMetadata;
          case 'checkAvailability':
            matches.add(id);
            return {'available': true, 'track_id': '$id-match'};
          case 'hyperstreamResolve':
            return {'prepare': true};
        }
        return null;
      };
      final session = MornyeAcquisition(sources)
          .playback(_spotifyRecording, Completer<void>().future);
      await expectLater(
        session.next((_, prepare, _) => prepare()),
        throwsA(
          isA<SourceException>()
              .having((error) => error.retryable, 'retryable', false)
              .having((error) => error.facts?.httpStatuses, 'HTTP status', [
                403,
              ]),
        ),
      );
      expect(matches, ['qobuz-web']);
    });
  }

  test(
    'Spotify fallback prepares the winning recording for native playback',
    () async {
      await sources.choose(audio: 'qobuz-web');
      final resolved = <String>[];
      final downloaded = <(String, String)>[];
      operation = (request) async {
        final id = request['id'] as String;
        switch (request['method']) {
          case 'getTrack':
            return _spotifyMetadata;
          case 'checkAvailability':
            return id == 'qobuz-web'
                ? {'available': false}
                : {'available': true, 'track_id': '$id-match'};
          case 'hyperstreamResolve':
            resolved.add(id);
            return {'prepare': true};
          case 'hyperstreamDownload':
            downloaded.add((id, request['args'][0] as String));
            final path = request['args'][2] as String;
            await File(path).writeAsBytes([1, 2, 3]);
            return {'success': true, 'file_path': path};
        }
      };
      final published = <SourcePlaybackInfo>[];
      final playback = SourceStreamProxy(
        sources,
        onMedia: (_, info) => published.add(info),
        probeAudio: (_, _) async => null,
      );
      addTearDown(playback.close);
      await playback.start();
      await playback.preflight(_spotifyRecording, Completer<void>().future);
      final response = await http.get(playback.uri(_spotifyRecording));
      expect(response.statusCode, 200);
      expect(response.bodyBytes, [1, 2, 3]);
      expect(resolved, ['tidal-web']);
      expect(downloaded, [('tidal-web', 'tidal-web-match')]);
      expect(published.single.sourceId, 'mornye:tidal-web');
    },
  );

  test('verification failure surfaces a provider action without leaking native URLs', () async {
    operation = (r) async {
      if (r['op'] == 'pending') {
        return _pendingVerification(r['id'] as String);
      }
      throw const MornyeHostException(
        'Error at https://example.test/?secret=hidden',
      );
    };
    await expectLater(
      sources.execute({
        'op': 'call',
        'id': 'tidal-web',
        'method': 'getTrack',
        'args': ['t'],
      }),
      throwsA(isA<ProviderVerificationRequired>()),
    );
    expect(sources.verification.value, 'tidal-web');
  });
  test(
    'provider output streams into import then removes private original',
    () async {
      String? output;
      operation = (r) async {
        output = r['args'][2] as String;
        await File(output!).writeAsBytes([1, 2, 3, 4]);
        return {'success': true, 'file_path': output};
      };
      final response = await MornyeProvider(sources, 'tidal-web', proxy)
          .download(
            const SourceReference(sourceId: 'mornye:tidal-web', trackId: 't'),
            Completer<void>().future,
          );
      expect(await response.stream.toBytes(), [1, 2, 3, 4]);
      expect(await File(output!).exists(), false);
    },
  );
  test(
    'cancelled native downloads are awaited before staging cleanup',
    () async {
      final abort = Completer<void>();
      final cancelled = Completer<void>();
      final started = Completer<String>();
      operation = (r) async {
        if (r['op'] == 'cancel') {
          expect(r['id'], 'tidal-web');
          cancelled.complete();
          return null;
        }
        final path = r['args'][2] as String;
        started.complete(path);
        await cancelled.future;
        await File(path).writeAsBytes([1, 2]);
        return {'success': true, 'file_path': path};
      };
      final download = MornyeAcquisition(sources).download(
        const SourceReference(sourceId: 'mornye:tidal-web', trackId: 't'),
        abort.future,
      );
      final assertion = expectLater(download, throwsA(isA<SourceException>()));
      final path = await started.future;
      abort.complete();
      await assertion;
      expect(await File(path).exists(), false);
    },
  );
}
