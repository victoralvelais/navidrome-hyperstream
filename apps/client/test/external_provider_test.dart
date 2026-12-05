import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/models/source_reference.dart';
import 'package:hyperstream_client/services/external_provider.dart';
import 'package:hyperstream_client/services/external_sources.dart';
import 'package:hyperstream_client/services/music_provider.dart';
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
                ? {'auth_url': 'https://example.test/verify'}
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
        return {'auth_url': 'https://example.test/verify?secret=hidden'};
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
