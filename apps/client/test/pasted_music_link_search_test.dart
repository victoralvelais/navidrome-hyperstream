import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/features/player/player_controls.dart';
import 'package:hyperstream_client/features/search/external_music_page.dart';
import 'package:hyperstream_client/features/search/library_search.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/models/source_reference.dart';
import 'package:hyperstream_client/services/external_provider.dart';
import 'package:hyperstream_client/services/external_sources.dart';
import 'package:hyperstream_client/services/music_provider.dart';
import 'package:hyperstream_client/services/music_sources.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';

import 'support/fake_player.dart';

const _songUrl = 'https://tidal.com/browse/track/123';
const _nextUrl = 'https://tidal.com/browse/track/456';
const _playlistUrl =
    'https://tidal.com/browse/playlist/211f25df-dcd1-4e82-bc31-79407d04f8dd';
const _spotifyUrl = 'https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC';
const _spotifyPlaylistUrl =
    'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M';
final _play = find.byKey(const ValueKey('music-link-play'));

const _recordings = [
  Track(
    id: 'tidal-studio',
    title: 'Studio recording',
    artist: 'Artist',
    album: 'Studio album',
    duration: Duration(minutes: 3),
    source: SourceReference(sourceId: 'mornye:tidal-web', trackId: '101'),
  ),
  Track(
    id: 'tidal-live',
    title: 'Live recording',
    artist: 'Artist',
    album: 'Live album',
    duration: Duration(minutes: 4),
    source: SourceReference(sourceId: 'mornye:tidal-web', trackId: '102'),
  ),
];

Map<String, Object> _song(String id, String name, {bool available = true}) => {
  'id': id,
  'name': name,
  'artists': 'Artist',
  'available': available,
};

void main() {
  for (final onlinePage in [false, true]) {
    testWidgets(
      'pasted song resolves only through its owner (online page: $onlinePage)',
      (tester) async {
        final fixture = await _Fixture.open(tester, onlinePage: onlinePage);
        fixture.catalog.respond = (_, _) async => _song('123', 'Shared song');
        await fixture.enter(_songUrl);
        expect(fixture.catalog.calls, [('tidal-web', 'getTrack', '123')]);
        expect(fixture.libraryRequests, isEmpty);
        expect(fixture.sources.searchSource, 'mornye:soundcloud');
        expect(find.text('Shared song'), findsOneWidget);
        expect(fixture.playback.queue.value.single.id, 'prior');
        expect(fixture.player.playCalls, 1);

        await tester.tap(_play);
        await tester.pumpAndSettle();
        expect(fixture.playback.queue.value.single.title, 'Shared song');
        expect(fixture.player.playCalls, 2);
        await fixture.playback.pause();
      },
    );
  }

  testWidgets(
    'whole playlist skips an unavailable opener and keeps duplicate songs',
    (tester) async {
      tester.view.physicalSize = const Size(800, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final fixture = await _Fixture.open(tester);
      fixture.catalog.respond = (_, _) async => {
        'name': 'Shared collection',
        'total_tracks': 4,
        'tracks': [
          _song('blocked', 'Unavailable opener', available: false),
          _song('repeat', 'Repeated song'),
          _song('other', 'Other song'),
          _song('repeat', 'Repeated song'),
        ],
      };
      await fixture.enter(_playlistUrl);
      expect(find.text('Shared collection'), findsOneWidget);
      expect(fixture.catalog.calls, [
        ('tidal-web', 'getPlaylist', '211f25df-dcd1-4e82-bc31-79407d04f8dd'),
      ]);
      expect(fixture.playback.queue.value.single.id, 'prior');
      await tester.tap(_play);
      await tester.pumpAndSettle();
      expect(fixture.playback.queue.value.map((song) => song.title), [
        'Repeated song',
        'Other song',
        'Repeated song',
      ]);
      expect(fixture.player.currentIndex, 0);
      await fixture.playback.pause();

      final repeatedRow = find.byKey(const ValueKey('music-link-song-3'));
      await tester.ensureVisible(repeatedRow);
      await tester.tap(repeatedRow);
      await tester.pumpAndSettle();
      expect(fixture.playback.queue.value.map((song) => song.title), [
        'Repeated song',
        'Other song',
        'Repeated song',
      ]);
      expect(fixture.player.currentIndex, 2);
      await fixture.playback.pause();
    },
  );

  testWidgets('a collection with no available songs keeps the current queue', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.respond = (_, _) async => {
      'name': 'Unavailable collection',
      'total_tracks': 1,
      'tracks': [_song('blocked', 'Unavailable song', available: false)],
    };
    await fixture.enter(_playlistUrl);
    expect(tester.widget<FilledButton>(_play).onPressed, isNull);
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(fixture.player.playCalls, 1);
  });

  testWidgets(
    'editing a link cancels its request and ignores a late response',
    (tester) async {
      final fixture = await _Fixture.open(tester);
      final first = Completer<dynamic>();
      final cancelled = Completer<void>();
      fixture.catalog.respond = (request, abort) async {
        if (request['args'][0] == '123') {
          unawaited(abort!.then((_) => cancelled.complete()));
          return first.future;
        }
        return _song('456', 'New song');
      };
      await fixture.enter(_songUrl, settle: false);
      expect(fixture.catalog.calls, [('tidal-web', 'getTrack', '123')]);
      await fixture.enter(_nextUrl);
      expect(cancelled.isCompleted, true);
      first.complete(_song('123', 'Stale song'));
      await tester.pumpAndSettle();
      expect(find.text('New song'), findsOneWidget);
      expect(find.text('Stale song'), findsNothing);
      expect(fixture.playback.queue.value.single.id, 'prior');
    },
  );

  testWidgets('Monochrome album links use the release endpoint and play', (
    tester,
  ) async {
    const albumId = '123456789012345678';
    final fixture = await _Fixture.open(tester);
    fixture.sources.enabled = true;
    fixture.sources.endpoint = 'https://catalog.example/api';
    fixture.monochromeResponse = (_) async => http.Response(
      '{"id":"$albumId","title":"Monochrome album","trackCount":3,'
      '"artistNames":["Outside artist"],"tracks":['
      '{"id":"123456789012345679","title":"First song","trackNumber":2},'
      '{"id":"123456789012345680","title":"Second song","trackNumber":1},'
      '{"id":"123456789012345679","title":"First song","trackNumber":2}]}',
      200,
    );
    await fixture.enter('https://monochrome.st/album/tracks/$albumId');
    expect(fixture.monochromeRequests.map((uri) => uri.toString()), [
      'https://catalog.example/api/releases/$albumId',
    ]);
    expect(fixture.catalog.calls, isEmpty);
    expect(fixture.libraryRequests, isEmpty);
    expect(fixture.sources.searchSource, 'mornye:soundcloud');
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(find.text('Monochrome album'), findsOneWidget);
    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(fixture.playback.queue.value.map((song) => song.title), [
      'First song',
      'Second song',
      'First song',
    ]);
    await fixture.playback.pause();
  });

  testWidgets('unsupported URLs do not run provider or library searches', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester, onlinePage: false);
    fixture.sources.enabled = true;
    await fixture.enter('https://unrelated.example/music/123');
    expect(fixture.catalog.calls, isEmpty);
    expect(fixture.monochromeRequests, isEmpty);
    expect(fixture.libraryRequests, isEmpty);
    expect(find.textContaining('No matching music source'), findsOneWidget);
    expect(_play, findsNothing);
    expect(fixture.playback.queue.value.single.id, 'prior');
  });

  testWidgets('a Monochrome playlist is never sent to another provider', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.sources.enabled = true;
    await fixture.enter(
      'https://monochrome.st/playlist/211f25df-dcd1-4e82-bc31-79407d04f8dd',
    );
    expect(fixture.catalog.calls, isEmpty);
    expect(fixture.monochromeRequests, isEmpty);
    expect(fixture.libraryRequests, isEmpty);
    expect(find.textContaining('no playlist lookup'), findsOneWidget);
    expect(_play, findsNothing);
    expect(fixture.playback.queue.value.single.id, 'prior');
  });

  testWidgets('a link whose provider is disabled keeps the queue', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.extensions.removeWhere((e) => e.id == 'tidal-web');
    await fixture.enter(_songUrl);
    expect(find.textContaining('Enable Tidal'), findsOneWidget);
    expect(fixture.catalog.calls, isEmpty);
    expect(fixture.libraryRequests, isEmpty);
    expect(_play, findsNothing);
    expect(fixture.playback.queue.value.single.id, 'prior');
  });

  testWidgets('Spotify without an alternate audio source keeps the queue', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.respond = (_, _) async => _song('spotify', 'Spotify song');
    await fixture.enter(_spotifyUrl);
    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(find.textContaining('Choose an audio source'), findsOneWidget);
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(fixture.player.playCalls, 1);
  });
  testWidgets('Spotify alternate audio is checked before replacing the queue', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.audioProvider = 'tidal-web';
    fixture.catalog.respond = (_, _) async => _song('spotify', 'Spotify song');
    fixture.sources.prepare = (_, _) async {
      throw const SourceException('No matching audio was found.');
    };

    await fixture.enter(_spotifyUrl);
    expect(fixture.sources.preflightCalls, isEmpty);
    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(fixture.sources.preflightCalls, ['spotify']);
    expect(find.text('No matching audio was found.'), findsOneWidget);
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(fixture.player.playCalls, 1);

    fixture.sources.prepare = (_, _) async {};
    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(fixture.playback.queue.value.single.title, 'Spotify song');
    await fixture.playback.pause();
  });

  testWidgets('changing the link cancels playback still being prepared', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.audioProvider = 'tidal-web';
    fixture.catalog.respond = (request, _) async =>
        request['id'] == 'spotify-web'
        ? _song('spotify', 'Spotify song')
        : _song('456', 'New song');
    final first = Completer<void>();
    final cancelled = Completer<void>();
    fixture.sources.prepare = (track, abort) {
      unawaited(abort.then((_) => cancelled.complete()));
      return first.future;
    };
    await fixture.enter(_spotifyUrl);
    await tester.tap(_play);
    await tester.pump();
    expect(fixture.sources.preflightCalls, ['spotify']);
    expect(fixture.playback.queue.value.single.id, 'prior');
    await fixture.enter(_nextUrl);
    expect(cancelled.isCompleted, true);
    first.complete();
    await tester.pumpAndSettle();
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(fixture.player.playCalls, 1);
    expect(find.text('New song'), findsOneWidget);
  });

  testWidgets(
    'choosing a Spotify recording saves it before retrying playback',
    (tester) async {
      final fixture = await _Fixture.open(tester);
      fixture.catalog.audioProvider = 'tidal-web';
      fixture.catalog.respond = (_, _) async =>
          _song('spotify', 'Spotify song');
      fixture.sources.prepare = (track, _) async {
        if (fixture.catalog.rememberedMatches.isEmpty) {
          throw SpotifyMatchChoiceRequired(track, _recordings);
        }
      };

      await fixture.enter(_spotifyUrl);
      await tester.tap(_play);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose recording'));
      await tester.pumpAndSettle();
      expect(find.text('Choose a recording'), findsOneWidget);
      expect(find.text('Studio recording'), findsOneWidget);
      expect(find.text('Live recording'), findsOneWidget);
      expect(fixture.playback.queue.value.single.id, 'prior');
      expect(fixture.catalog.rememberedMatches, isEmpty);

      await tester.tap(find.text('Live recording'));
      await tester.pumpAndSettle();
      expect(fixture.catalog.rememberedMatches, [('spotify', '102')]);
      expect(fixture.sources.preflightCalls, ['spotify', 'spotify']);
      expect(fixture.playback.queue.value.single.title, 'Spotify song');
      expect(fixture.player.playCalls, 2);
      expect(find.text('Choose recording'), findsNothing);
      await fixture.playback.pause();
    },
  );

  testWidgets('canceling the Spotify recording picker preserves playback', (
    tester,
  ) async {
    final fixture = await _Fixture.open(tester);
    fixture.catalog.audioProvider = 'tidal-web';
    fixture.catalog.respond = (_, _) async => _song('spotify', 'Spotify song');
    fixture.sources.prepare = (track, _) async {
      throw SpotifyMatchChoiceRequired(track, _recordings);
    };

    await fixture.enter(_spotifyUrl);
    await tester.tap(_play);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose recording'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a recording'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a recording'), findsNothing);
    expect(fixture.catalog.rememberedMatches, isEmpty);
    expect(fixture.sources.preflightCalls, ['spotify']);
    expect(fixture.playback.queue.value.single.id, 'prior');
    expect(fixture.player.playCalls, 1);
    expect(tester.widget<FilledButton>(_play).onPressed, isNotNull);

    await tester.tap(find.text('Choose recording'));
    await tester.pumpAndSettle();
    fixture.catalog.respond = (_, _) async => _song('456', 'New song');
    await fixture.enter(_nextUrl);
    await tester.tap(find.text('Studio recording'));
    await tester.pumpAndSettle();
    expect(find.text('New song'), findsOneWidget);
    expect(fixture.catalog.rememberedMatches, isEmpty);
    expect(fixture.sources.preflightCalls, ['spotify']);
    expect(fixture.playback.queue.value.single.id, 'prior');
  });

  testWidgets(
    'a failed native Spotify load can recover the selected queue row',
    (tester) async {
      final fixture = await _Fixture.open(tester, playerControls: true);
      const tracks = [
        Track(
          id: 'other',
          title: 'Other song',
          artist: 'Artist',
          album: '',
          duration: Duration(minutes: 3),
        ),
        Track(
          id: 'spotify',
          title: 'Spotify song',
          artist: 'Artist',
          album: '',
          duration: Duration(minutes: 3),
          source: SourceReference(
            sourceId: 'mornye:spotify-web',
            trackId: 'spotify',
          ),
        ),
      ];
      final choice = SpotifyMatchChoiceRequired(tracks[1].source!, _recordings);
      fixture.sourceFailure = (track) =>
          track.identity == choice.track.identity ? choice : null;
      fixture.player.failNextLoad = true;
      await fixture.playback.playAlbum(fixture.client, tracks, 1);
      await tester.pumpAndSettle();
      expect(fixture.playback.error.value, isNotNull);

      await tester.tap(find.text('Choose recording'));
      await tester.pumpAndSettle();
      expect(find.text('Choose a recording'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Choose a recording'), findsNothing);
      expect(fixture.catalog.rememberedMatches, isEmpty);
      expect(fixture.playback.queue.value.map((song) => song.id), [
        'other',
        'spotify',
      ]);
      expect(fixture.player.playCalls, 1);

      await tester.tap(find.text('Choose recording'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Studio recording'));
      await tester.pumpAndSettle();
      expect(fixture.catalog.rememberedMatches, [('spotify', '101')]);
      expect(fixture.playback.error.value, isNull);
      expect(fixture.playback.queue.value.map((song) => song.id), [
        'other',
        'spotify',
      ]);
      expect(fixture.player.currentIndex, 1);
      expect(fixture.player.playCalls, 2);
      await fixture.playback.pause();

      fixture.player.failNextLoad = true;
      await fixture.playback.playAlbum(fixture.client, tracks, 1);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose recording'));
      await tester.pumpAndSettle();

      await fixture.playback.playAlbum(fixture.client, [tracks.first], 0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Live recording'));
      await tester.pumpAndSettle();
      expect(fixture.catalog.rememberedMatches, [('spotify', '101')]);
      expect(fixture.playback.queue.value.single.id, 'other');
      expect(fixture.player.playCalls, 3);
      await fixture.playback.pause();
    },
  );

  testWidgets('a Spotify playlist row replaces a pending Qobuz retry', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await _Fixture.open(tester);
    fixture.catalog.audioProvider = 'qobuz-web';
    fixture.catalog.respond = (_, _) async => {
      'name': 'Spotify playlist',
      'total_tracks': 2,
      'tracks': [_song('first', 'First song'), _song('second', 'Second song')],
    };
    const failed = 'Qobuz could not provide this recording.';
    const stale = 'Late Qobuz failure for the first song.';
    final pendingRetry = Completer<void>();
    final cancelled = Completer<void>();
    var attempts = 0;
    fixture.sources.prepare = (track, abort) async {
      if (track.trackId != 'first') return;
      switch (++attempts) {
        case 1:
          throw const SourceException(failed, retryable: false);
        case 2:
          unawaited(abort.then((_) => cancelled.complete()));
          await pendingRetry.future;
      }
    };

    await fixture.enter(_spotifyPlaylistUrl);
    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(find.text(failed), findsOneWidget);
    expect(tester.widget<FilledButton>(_play).onPressed, isNotNull);
    expect(fixture.playback.queue.value.single.id, 'prior');

    await tester.tap(_play);
    await tester.pump();
    expect(find.text('Starting…'), findsOneWidget);
    final nextRow = find.byKey(const ValueKey('music-link-song-1'));
    await tester.tap(nextRow);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(cancelled.isCompleted, isTrue);
    expect(pendingRetry.isCompleted, isFalse);
    expect(fixture.sources.preflightCalls, ['first', 'first', 'second']);
    expect(fixture.playback.mediaItem.value?.title, 'Second song');
    expect(fixture.player.playCalls, 2);
    expect(find.text('Starting…'), findsNothing);
    expect(find.text(failed), findsNothing);

    pendingRetry.completeError(const SourceException(stale, retryable: false));
    await tester.pumpAndSettle();
    expect(find.text(stale), findsNothing);
    expect(fixture.playback.mediaItem.value?.title, 'Second song');

    await tester.tap(_play);
    await tester.pumpAndSettle();
    expect(fixture.sources.preflightCalls, [
      'first',
      'first',
      'second',
      'first',
    ]);
    expect(fixture.playback.mediaItem.value?.title, 'First song');
    expect(fixture.player.playCalls, 3);
    await fixture.playback.pause();
  });

  testWidgets('a new Spotify row supersedes an earlier native startup', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fixture = await _Fixture.open(tester);
    fixture.catalog.audioProvider = 'qobuz-web';
    fixture.catalog.respond = (_, _) async => {
      'name': 'Spotify playlist',
      'total_tracks': 2,
      'tracks': [_song('first', 'First song'), _song('second', 'Second song')],
    };
    final firstNativeLoad = Completer<void>();
    final secondPreflight = Completer<void>();
    fixture.player.loadGate = firstNativeLoad;
    fixture.sources.prepare = (track, _) async {
      if (track.trackId == 'second') await secondPreflight.future;
    };
    await fixture.enter(_spotifyPlaylistUrl);
    await tester.tap(_play);
    await tester.pump();
    expect(fixture.player.loaded, hasLength(2));
    expect(fixture.player.playCalls, 1);

    await tester.tap(find.byKey(const ValueKey('music-link-song-1')));
    await tester.pump();
    expect(fixture.sources.preflightCalls, ['first', 'second']);
    firstNativeLoad.complete();
    await tester.pump();
    expect(fixture.player.playCalls, 1);
    expect(fixture.player.playing, isFalse);

    fixture.player.loadGate = null;
    secondPreflight.complete();
    await tester.pumpAndSettle();
    expect(fixture.playback.mediaItem.value?.title, 'Second song');
    expect(fixture.player.playCalls, 2);
    expect(fixture.playback.error.value, isNull);
    await fixture.playback.pause();
  });
}

class _Fixture {
  _Fixture();
  final catalog = _Catalog();
  late final sources = _Sources(
    catalog,
    monochromeClient: () => MockClient((request) {
      monochromeRequests.add(request.url);
      return monochromeResponse(request);
    }),
  );
  final player = FakePlayer();
  SourceException? Function(SourceReference)? sourceFailure;
  final libraryRequests = <Uri>[];
  final monochromeRequests = <Uri>[];
  Future<http.Response> Function(http.Request) monochromeResponse = (_) async =>
      http.Response('', 404);
  late final client = NavidromeClient(
    serverUrl: 'https://library.example',
    username: 'user',
    password: 'synthetic',
    httpClient: MockClient((request) async {
      libraryRequests.add(request.url);
      return http.Response('{"subsonic-response":{"status":"ok"}}', 200);
    }),
  );
  late final playback = PlaybackService(
    player: player,
    configureSession: (_) async {},
    sourceStreamUri: (track) => Uri.https('audio.example', '/${track.trackId}'),
    sourceFailure: (track) => sourceFailure?.call(track),
    resetSourcePlayback: () async {},
    rememberSpotifyMatch: catalog.rememberSpotifyMatch,
  );
  late WidgetTester tester;

  static Future<_Fixture> open(
    WidgetTester tester, {
    bool onlinePage = true,
    bool playerControls = false,
  }) async {
    final fixture = _Fixture()..tester = tester;
    final client = fixture.client;
    final playback = fixture.playback;
    final sources = fixture.sources;
    addTearDown(() async {
      final disposing = playback.dispose();
      await tester.pump();
      await disposing;
      client.close();
      sources.dispose();
      fixture.catalog.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: playerControls
            ? Scaffold(
                body: PlayerControls(client: client, playback: playback),
              )
            : onlinePage
            ? ExternalMusicPage(
                client: client,
                playback: playback,
                sources: sources,
              )
            : Scaffold(
                body: LibrarySearch(
                  client: client,
                  playback: playback,
                  sources: sources,
                  onAlbumSelected: (_) {},
                ),
              ),
      ),
    );
    final prior = playback.playAlbum(client, [
      const Track(
        id: 'prior',
        title: 'Current song',
        artist: 'Artist',
        album: '',
        duration: Duration(minutes: 3),
      ),
    ], 0);
    await tester.pumpAndSettle();
    await prior;
    await playback.pause();
    fixture.libraryRequests.clear();
    return fixture;
  }

  Future<void> enter(String link, {bool settle = true}) async {
    await tester.enterText(find.byType(TextField).first, link);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    if (settle) await tester.pumpAndSettle();
  }
}

class _Catalog extends MornyeSources {
  _Catalog() {
    extensions = [
      for (final id in ['tidal-web', 'soundcloud', 'spotify-web', 'qobuz-web'])
        MornyeExtension({
          'id': id,
          'display_name': id,
          'version': '1',
          'download_url': 'https://example.test/extension',
          'sha256': 'synthetic',
          'audio': id != 'spotify-web',
          'installed': true,
          'enabled': true,
        }),
    ];
  }
  final calls = <(String, String, dynamic)>[];
  final rememberedMatches = <(String, String)>[];
  Future<dynamic> Function(Map<String, dynamic>, Future<void>?) respond = (
    _,
    _,
  ) async => null;

  @override
  Future<void> restore() async {}

  @override
  Future<void> rememberSpotifyMatch(
    String spotifyTrackId,
    SourceReference candidate,
  ) async {
    rememberedMatches.add((spotifyTrackId, candidate.trackId));
  }

  @override
  Future<dynamic> execute(Map<String, dynamic> request, {Future<void>? abort}) {
    calls.add((
      request['id'] as String,
      request['method'] as String,
      request['args'][0],
    ));
    return respond(request, abort);
  }
}

class _Sources extends MusicSources {
  _Sources(
    MornyeSources catalog, {
    required http.Client Function() monochromeClient,
  }) : super(extensions: catalog, httpClient: monochromeClient);
  final preflightCalls = <String>[];
  Future<void> Function(SourceReference, Future<void>) prepare = (
    _,
    _,
  ) async {};

  @override
  String? searchSource = 'mornye:soundcloud';

  @override
  Future<void> chooseSearchSource(String? id) async {
    searchSource = id;
    notifyListeners();
  }

  @override
  Future<void> preflightPlayback(SourceReference track, Future<void> abort) {
    preflightCalls.add(track.trackId);
    return prepare(track, abort);
  }

  @override
  Future<void> restore() async {}
}
