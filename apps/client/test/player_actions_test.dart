import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/app_theme.dart';
import 'package:hyperstream_client/features/library/collection_actions.dart';
import 'package:hyperstream_client/features/player/player_actions.dart';
import 'package:hyperstream_client/features/playlists/playlist_mix_editor.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/library_collections.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';
import 'package:hyperstream_client/services/playlist_mix.dart';
import 'package:hyperstream_client/widgets/glass_overlays.dart';
import 'package:hyperstream_client/widgets/glass_surface.dart';

import 'support/fake_player.dart';

void main() {
  testWidgets(
    'track actions navigate, rate, favorite, mix, link, and share without credentials',
    (tester) async {
      const track = Track(
        id: 'seed',
        title: 'First song',
        artist: 'Artist',
        album: 'Album',
        duration: Duration(minutes: 3),
        albumId: 'album',
        artistId: 'artist',
        userRating: 2,
      );
      final requests = <Uri>[];
      final client = NavidromeClient(
        serverUrl: 'https://music.example.com',
        username: 'test',
        password: 'secret',
        httpClient: MockClient((request) async {
          requests.add(request.url);
          return http.Response(
            jsonEncode({
              'subsonic-response': {
                'status': 'ok',
                if (request.url.path.endsWith('getSimilarSongs2.view'))
                  'similarSongs2': {
                    'song': [
                      {'id': 'next', 'title': 'Second song'},
                    ],
                  },
              },
            }),
            200,
          );
        }),
      );
      final store = LibraryCollections(client);
      final playback = PlaybackService(player: FakePlayer());
      final currentTrack = ValueNotifier(track);
      addTearDown(currentTrack.dispose);
      addTearDown(() async {
        store.dispose();
        final disposing = playback.dispose();
        await tester.pump();
        await disposing;
        client.close();
      });
      Album? selectedAlbum;
      Artist? selectedArtist;
      String? shared;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            shared = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: hyperstreamTheme(Brightness.dark),
          home: Scaffold(
            body: Center(
              child: ValueListenableBuilder(
                valueListenable: currentTrack,
                builder: (context, song, _) => NowPlayingTrackActions(
                  song: song,
                  playback: playback,
                  collections: store,
                  onAlbum: (album) => selectedAlbum = album,
                  onArtist: (artist) => selectedArtist = artist,
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> open() async {
        await tester.tap(find.byTooltip('Song actions for First song'));
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.text('Delete cache'), findsNothing);
      await tester.tap(find.text('Show album'));
      await tester.pumpAndSettle();
      expect(selectedAlbum?.id, 'album');
      await open();
      await tester.tap(find.text('Show artist'));
      await tester.pumpAndSettle();
      expect(selectedArtist?.id, 'artist');
      await open();
      await tester.tap(find.text('Rating · 2/5'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('4 stars'));
      await tester.pumpAndSettle();
      expect(store.rating(track), 4);
      expect(requests.last.queryParameters['rating'], '4');
      await open();
      await tester.tap(find.text('Add to favorites'));
      await tester.pumpAndSettle();
      expect(store.isFavorite(track.id, album: false), isTrue);
      await open();
      await tester.tap(find.text('Instant Mix'));
      await tester.pumpAndSettle();
      expect(playback.queue.value.map((item) => item.id), ['seed', 'next']);
      await open();
      final connections = find.text('Song Transitions');
      expect(
        tester.getCenter(connections).dy,
        greaterThan(tester.getCenter(find.text('Instant Mix')).dy),
      );
      expect(
        tester.getCenter(connections).dy,
        lessThan(tester.getCenter(find.text('Show album')).dy),
      );
      currentTrack.value = playback.queueTracks.last;
      await tester.pumpAndSettle();
      await tester.tap(connections);
      await tester.pumpAndSettle();
      expect(find.byType(PlaylistMixEditor), findsOneWidget);
      expect(find.text('First song · Change source'), findsOneWidget);
      expect(find.text('Add Song Transition'), findsOneWidget);
      expect(playback.queue.value.map((item) => item.id), ['seed', 'next']);
      await tester.pageBack();
      currentTrack.value = track;
      await tester.pumpAndSettle();
      await open();
      await tester.tap(find.text('Share · copy details'));
      await tester.pumpAndSettle();
      expect(shared, 'First song — Artist\nAlbum');
      expect(shared, isNot(contains('secret')));
      expect(shared, isNot(contains('http')));
      expect(tester.takeException(), isNull);
      await playback.pause();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('song actions open existing links for the menu track', (
    tester,
  ) async {
    const source = Track(
      id: 'source',
      title: 'Source song',
      artist: 'Artist',
      album: 'Album',
      duration: Duration(minutes: 3),
    );
    const target = Track(
      id: 'target',
      title: 'Target song',
      artist: 'Artist',
      album: 'Album',
      duration: Duration(minutes: 3),
    );
    final client = NavidromeClient(
      serverUrl: 'https://music.example.com',
      username: 'test',
      password: 'test',
    );
    final collections = LibraryCollections(client);
    addTearDown(client.close);
    addTearDown(collections.dispose);
    final mixStore = MixStore();
    mixStore.forClient(client).links[mixTrackId(source)] = [
      TrackConnection(target, 37),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SongActions(
            collections: collections,
            song: source,
            mixStore: mixStore,
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Song actions for Source song'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Song Transitions'));
    await tester.pumpAndSettle();
    expect(find.byType(PlaylistMixEditor), findsOneWidget);
    expect(find.text('Source song · Change source'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Target song'), findsOneWidget);
    expect(find.text('37% chance · At song end · Hard cut'), findsOneWidget);
  });

  testWidgets('an open glass sheet responds to Reduce Transparency', (
    tester,
  ) async {
    final enabled = ValueNotifier(true);
    addTearDown(enabled.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => ValueListenableBuilder<bool>(
          valueListenable: enabled,
          builder: (context, value, _) =>
              GlassScope(enabled: value, child: child!),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showGlassSheet<void>(
                context: context,
                builder: (_) => const Text('Sheet'),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsOneWidget);
    enabled.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
    enabled.value = true;
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsOneWidget);
  });
}
