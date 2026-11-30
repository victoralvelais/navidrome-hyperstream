import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:hyperstream_client/widgets/floating_chrome.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:hyperstream_client/app_theme.dart';
import 'package:hyperstream_client/features/library/album_tracks.dart';
import 'package:hyperstream_client/features/library/library_screen.dart';
import 'package:hyperstream_client/features/favorites/favorites_screen.dart';
import 'package:hyperstream_client/features/playlists/playlist_tracks.dart';
import 'package:hyperstream_client/features/playlists/playlists_screen.dart';
import 'package:hyperstream_client/services/library_collections.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';
import 'package:hyperstream_client/widgets/collection_play_controls.dart';

import 'support/collection_server.dart';
import 'support/fake_player.dart';

Future<void> main() async {
  setUp(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });
  const previewFont = String.fromEnvironment('PREVIEW_FONT');
  if (previewFont.isNotEmpty) {
    TestWidgetsFlutterBinding.ensureInitialized();
    await (FontLoader('Roboto')
          ..addFont(File(previewFont).readAsBytes().then(ByteData.sublistView)))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  }
  testWidgets('Favorites transport uses the displayed songs', (tester) async {
    final server = CollectionServer();
    var favoritesGate = Completer<void>();
    final client = NavidromeClient(
      serverUrl: 'https://music.example.com',
      username: 'test',
      password: 'test',
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('getStarred2.view')) {
          await favoritesGate.future;
        }
        return server.handle(request);
      }),
    );
    final collections = LibraryCollections(client);
    final player = FakePlayer();
    final playback = PlaybackService(
      player: player,
      configureSession: (_) async {},
    );
    addTearDown(client.close);
    addTearDown(collections.dispose);
    addTearDown(() async {
      final disposing = playback.dispose();
      await tester.pump();
      await disposing;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FavoritesScreen(
            collections: collections,
            playback: playback,
            onAlbumSelected: (_) {},
          ),
        ),
      ),
    );
    final controls = find.byType(CollectionPlayControls);
    final play = find.descendant(of: controls, matching: find.text('Play'));
    final shuffle = find.descendant(
      of: controls,
      matching: find.byTooltip('Shuffle'),
    );
    expect(tester.widget<CollectionPlayControls>(controls).onPlay, isNull);
    expect(tester.widget<CollectionPlayControls>(controls).onShuffle, isNull);

    final loading = collections.refreshFavorites();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.widget<CollectionPlayControls>(controls).onPlay, isNull);
    expect(tester.widget<CollectionPlayControls>(controls).onShuffle, isNull);
    favoritesGate.complete();
    await loading;
    await tester.pumpAndSettle();
    expect(tester.widget<CollectionPlayControls>(controls).onPlay, isNull);
    expect(tester.widget<CollectionPlayControls>(controls).onShuffle, isNull);

    server.favoriteSongs.addAll(['two', 'one']);
    await collections.refreshFavorites();
    await tester.pumpAndSettle();

    favoritesGate = Completer<void>();
    final reloading = collections.refreshFavorites();
    await tester.pump();
    expect(find.text('Second song'), findsOneWidget);
    expect(tester.widget<CollectionPlayControls>(controls).onPlay, isNull);
    expect(tester.widget<CollectionPlayControls>(controls).onShuffle, isNull);
    favoritesGate.complete();
    await reloading;
    await tester.pumpAndSettle();

    await tester.tap(play);
    await tester.pumpAndSettle();
    expect(playback.mediaItem.value!.id, 'two');
    expect(playback.queue.value.map((item) => item.id), ['two', 'one']);
    expect(player.shuffleModeEnabled, isFalse);

    await tester.tap(shuffle);
    await tester.pumpAndSettle();
    expect(playback.queue.value.map((item) => item.id), ['two', 'one']);
    expect(player.shuffleModeEnabled, isTrue);
    expect(player.shuffleIndices, unorderedEquals([0, 1]));
    await playback.pause();
  });

  for (final viewport in [
    (
      name: 'phone',
      size: const Size(393, 852),
      scale: 1.0,
      brightness: Brightness.dark,
    ),
    (
      name: 'small-phone',
      size: const Size(320, 640),
      scale: 1.4,
      brightness: Brightness.light,
    ),
    (
      name: 'desktop',
      size: const Size(1280, 800),
      scale: 1.0,
      brightness: Brightness.dark,
    ),
  ]) {
    testWidgets(
      'favorites, playlist editing, and hidden disconnect at ${viewport.name}',
      (tester) async {
        tester.view.physicalSize = viewport.size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);
        final server = CollectionServer();
        final player = FakePlayer();
        final playback = PlaybackService(player: player);
        final client = NavidromeClient(
          serverUrl: 'https://music.example.com',
          username: 'test',
          password: 'test',
          httpClient: MockClient(server.handle),
        );
        var disconnected = false;
        addTearDown(() async {
          final disposing = playback.dispose();
          await tester.pump();
          await disposing;
          client.close();
        });
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: hyperstreamTheme(viewport.brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(viewport.scale)),
              child: child!,
            ),
            home: LibraryScreen(
              client: client,
              playback: playback,
              onDisconnect: () async {
                await playback.reset();
                disconnected = true;
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('Disconnect'), findsNothing);
        expect(find.byIcon(Icons.logout), findsNothing);

        Future<void> tap(Finder finder) async {
          await Scrollable.ensureVisible(
            tester.element(finder),
            alignment: .35,
          );
          await tester.pumpAndSettle();
          await tester.tap(finder);
          await tester.pumpAndSettle();
        }

        Future<void> menuIn(Type pane, Finder menu) async {
          await tester.scrollUntilVisible(
            menu.hitTestable(),
            180,
            scrollable: find
                .descendant(
                  of: find.byType(pane),
                  matching: find.byType(Scrollable),
                )
                .last,
          );
          await tap(menu);
        }

        await tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is FloatingNavigation || w is NavigationRail,
            ),
            matching: find.text('Library'),
          ),
        );
        final recentAlbum = find.text('Test album');
        await tester.scrollUntilVisible(
          recentAlbum,
          150,
          scrollable: find.descendant(
            of: find.byKey(const PageStorageKey('library-hub')),
            matching: find.byType(Scrollable),
          ),
        );
        await tap(recentAlbum.first);
        await tap(find.byTooltip('Add to favorites'));
        expect(server.favoriteAlbums, {'album'});
        await menuIn(
          AlbumTracks,
          find.byTooltip('Song actions for First song'),
        );
        await tap(find.text('Add to favorites'));
        expect(server.favoriteSongs, {'one'});
        await tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is FloatingNavigation || w is NavigationRail,
            ),
            matching: find.text('Library'),
          ),
        );
        await tap(find.text('Favorites'));
        expect(find.text('Test album'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('First song').hitTestable(),
          160,
          scrollable: find
              .descendant(
                of: find.byType(FavoritesScreen),
                matching: find.byType(Scrollable),
              )
              .last,
        );
        expect(find.text('First song'), findsOneWidget);
        if (const bool.fromEnvironment('CAPTURE_PREVIEWS')) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              '../build/previews/${viewport.name}-favorites.png',
            ),
          );
        }
        await tap(
          find.descendant(
            of: find.byType(FavoritesScreen),
            matching: find.text('Play'),
          ),
        );
        expect(playback.queue.value.map((item) => item.id), ['one']);
        await tap(find.byTooltip('Remove from favorites'));
        expect(server.favoriteAlbums, isEmpty);
        expect(find.text('Test album'), findsNothing);

        await tap(find.byTooltip('Song actions for First song'));
        await tap(find.text('Add to playlist'));
        expect(find.text('Shared set'), findsNothing);
        await tap(find.text('Weekend'));
        expect(server.playlists['owned']!['songs'], [
          'one',
          'two',
          'one',
          'one',
        ]);
        await tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is FloatingNavigation || w is NavigationRail,
            ),
            matching: find.text('Library'),
          ),
        );
        await tap(find.text('Playlists'));
        await tap(find.text('Weekend'));
        await tap(find.text('Play'));
        expect(
          tester
              .widgetList<ListTile>(
                find.descendant(
                  of: find.byType(PlaylistTracks),
                  matching: find.byType(ListTile),
                ),
              )
              .where((tile) => tile.selected)
              .length,
          1,
        );
        expect(playback.queue.value.map((item) => item.id), [
          'one',
          'two',
          'one',
          'one',
        ]);
        if (const bool.fromEnvironment('CAPTURE_PREVIEWS')) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              '../build/previews/${viewport.name}-playlist.png',
            ),
          );
        }
        await menuIn(
          PlaylistTracks,
          find.descendant(
            of: find.widgetWithText(ListTile, '4'),
            matching: find.byTooltip('Song actions for First song'),
          ),
        );
        await tap(find.text('Remove from playlist'));
        expect(
          server.requests
              .lastWhere(
                (u) => u.queryParameters.containsKey('songIndexToRemove'),
              )
              .queryParameters['songIndexToRemove'],
          '3',
        );
        expect(server.playlists['owned']!['songs'], ['one', 'two', 'one']);
        // Editing the saved playlist does not unexpectedly replace the current queue.
        expect(playback.queue.value.length, 4);
        await tap(find.byTooltip('Playlist options'));
        await tap(find.text('Add songs'));
        await tester.enterText(find.byType(TextField).last, 'Second');
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pumpAndSettle();
        await tap(find.byTooltip('Add Second song to playlist'));
        expect(server.playlists['owned']!['songs'], [
          'one',
          'two',
          'one',
          'two',
        ]);
        expect(playback.queue.value.length, 4);
        await tap(find.byTooltip('Close add songs'));
        await tap(find.byTooltip('Playlist options'));
        await tap(find.text('Rename playlist'));
        await tester.enterText(find.byType(TextField).last, 'Evening mix');
        await tap(find.text('Save'));
        expect(server.playlists['owned']!['name'], 'Evening mix');
        await tap(find.byTooltip('Back to playlists'));
        expect(find.text('Evening mix'), findsOneWidget);

        tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(PlaylistsScreen),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position
            .jumpTo(0);
        await tester.pumpAndSettle();
        await tap(find.byTooltip('New playlist'));
        await tap(find.text('New playlist'));
        if (viewport.name == 'small-phone') {
          tester.view.viewInsets = const FakeViewPadding(bottom: 250);
          await tester.pumpAndSettle();
        }
        await tap(find.text('Save'));
        expect(find.text('Enter a playlist name.'), findsOneWidget);
        await tester.enterText(find.byType(TextField).last, 'Fresh playlist');
        await tap(find.text('Save'));
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Fresh playlist').hitTestable(),
          160,
          scrollable: find
              .descendant(
                of: find.byType(PlaylistsScreen),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(find.text('Fresh playlist'), findsOneWidget);
        await tap(find.text('Shared set'));
        expect(find.text('Rename playlist'), findsNothing);
        await menuIn(
          PlaylistTracks,
          find.byTooltip('Song actions for Second song'),
        );
        expect(find.text('Remove from playlist'), findsNothing);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        if (find.byTooltip('Expand navigation').evaluate().isNotEmpty) {
          await tap(find.byTooltip('Expand navigation'));
        }
        await tap(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is FloatingNavigation || w is NavigationRail,
            ),
            matching: find.text('Home'),
          ),
        );
        expect(find.text('Disconnect from server'), findsNothing);
        await tap(find.text('Servers'));
        await tester.scrollUntilVisible(
          find.text('Disconnect from server'),
          160,
          scrollable: find.byType(Scrollable).first,
        );
        await Scrollable.ensureVisible(
          tester.element(find.text('Disconnect from server')),
          alignment: .35,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Disconnect from server'));
        await tester.pumpAndSettle();
        expect(disconnected, isFalse);
        await tester.tap(find.text('Disconnect'));
        // The real app replaces this screen on disconnect. This fixture keeps
        // it mounted, so its progress indicator deliberately keeps animating.
        await tester.pump(const Duration(milliseconds: 400));
        expect(disconnected, isTrue);
        expect(playback.queue.value, isEmpty);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
