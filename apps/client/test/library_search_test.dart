import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/app_theme.dart';
import 'package:hyperstream_client/features/search/library_search.dart';
import 'package:hyperstream_client/features/search/online_search_toggle.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/external_sources.dart';
import 'package:hyperstream_client/services/music_provider.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/music_sources.dart';
import 'package:hyperstream_client/services/playback_service.dart';

import 'support/fake_player.dart';

http.Response results({
  List<Map<String, dynamic>> songs = const [],
  List<Map<String, dynamic>> albums = const [],
}) => http.Response(
  jsonEncode({
    'subsonic-response': {
      'status': 'ok',
      'searchResult3': {'song': songs, 'album': albums},
    },
  }),
  200,
);

void main() {
  Future<void> mount(
    WidgetTester tester,
    Future<http.Response> Function(http.Request) handler, {
    bool discover = false,
    MusicSources? sources,
    Brightness brightness = Brightness.dark,
    double textScale = 1,
    ValueChanged<Album>? onAlbumSelected,
  }) async {
    final client = NavidromeClient(
      serverUrl: 'https://music.example.com',
      username: 'test',
      password: 'test',
      httpClient: MockClient(handler),
    );
    final playback = PlaybackService(player: FakePlayer());
    addTearDown(() async {
      final disposing = playback.dispose();
      await tester.pump();
      await disposing;
      client.close();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: hyperstreamTheme(brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: LibrarySearch(
            discover: discover,
            client: client,
            playback: playback,
            onAlbumSelected: onAlbumSelected ?? (_) {},
            sources: sources,
          ),
        ),
      ),
    );
  }

  Future<void> query(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  testWidgets(
    'mobile library search dismisses the keyboard on a tap outside the field',
    (tester) async {
      final queries = <String?>[];
      await mount(tester, (request) async {
        queries.add(request.url.queryParameters['query']);
        return results();
      });
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      final editor = tester.widget<EditableText>(find.byType(EditableText));
      expect(editor.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);

      await tester.tap(find.textContaining('No matches.'));
      await tester.pumpAndSettle();

      expect(editor.controller.text, 'remix');
      expect(queries, ['remix']);
      expect(editor.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'mobile library search opens an album on the first tap with the keyboard up',
    (tester) async {
      final selected = <String>[];
      await mount(
        tester,
        (_) async => results(
          albums: [
            {'id': 'album', 'name': 'Matching album', 'artist': 'Artist'},
          ],
        ),
        onAlbumSelected: (album) => selected.add(album.id),
      );
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      final editor = tester.widget<EditableText>(find.byType(EditableText));
      expect(editor.focusNode.hasFocus, isTrue);
      expect(tester.testTextInput.isVisible, isTrue);

      await tester.tap(find.text('Matching album'));
      await tester.pumpAndSettle();

      expect(selected, ['album']);
      expect(editor.controller.text, 'remix');
      expect(editor.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'mobile library search hides the keyboard using the search field control',
    (tester) async {
      final queries = <String?>[];
      await mount(tester, (request) async {
        queries.add(request.url.queryParameters['query']);
        return results();
      });
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      final hideKeyboard = find.byTooltip('Hide keyboard');
      expect(hideKeyboard, findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);

      await tester.tap(hideKeyboard);
      await tester.pumpAndSettle();

      final editor = tester.widget<EditableText>(find.byType(EditableText));
      expect(editor.controller.text, 'remix');
      expect(queries, ['remix']);
      expect(editor.focusNode.hasFocus, isFalse);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(hideKeyboard, findsNothing);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets('iOS search keeps the editor focused during text selection', (
    tester,
  ) async {
    await mount(tester, (_) async => results());
    await query(tester, 'remix');
    await tester.pumpAndSettle();
    final editor = tester.state<EditableTextState>(find.byType(EditableText));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.hasStrings' => {'value': true},
        'Clipboard.getData' => {'text': 'pasted query'},
        _ => null,
      },
    );
    final point = editor.renderEditable.localToGlobal(const Offset(16, 8));
    final gesture = await tester.startGesture(point);
    await tester.pump();
    expect(editor.widget.focusNode.hasFocus, isTrue);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(point);
    await tester.pumpAndSettle();
    expect(editor.widget.controller.selection.isCollapsed, isFalse);
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();
    expect(editor.widget.controller.text, 'pasted query');
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  for (final brightness in Brightness.values) {
    testWidgets(
      'online augments library results and keeps one search field in $brightness',
      (tester) async {
        tester.view.physicalSize = const Size(393, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final onlineQueries = <String?>[];
        final libraryQueries = <String?>[];
        final pending = Completer<http.Response>();
        final sources = MusicSources(
          httpClient: () => MockClient((request) async {
            onlineQueries.add(request.url.queryParameters['q']);
            if (onlineQueries.length == 2) return pending.future;
            return http.Response(
              jsonEncode({
                'releases': [],
                'tracks': [
                  {
                    'id': 'upload',
                    'title': 'Online upload',
                    'artistNames': ['Uploader'],
                    'duration': 90000,
                  },
                ],
              }),
              200,
            );
          }),
        )..enabled = true;
        addTearDown(sources.dispose);
        await mount(
          tester,
          (request) async {
            libraryQueries.add(request.url.queryParameters['query']);
            return results(
              songs: [
                {'id': 'saved', 'title': 'Library song', 'artist': 'Artist'},
              ],
            );
          },
          sources: sources,
          brightness: brightness,
          textScale: 1.6,
        );
        await query(tester, 'remix');
        await tester.pumpAndSettle();
        expect(find.text('Library song'), findsOneWidget);
        expect(onlineQueries, isEmpty);
        final field = find.byType(TextField);
        final editor = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
        await tester.pumpAndSettle();
        expect(field, findsOneWidget);
        expect(tester.widget<TextField>(field).controller!.text, 'remix');
        expect(
          tester.state<EditableTextState>(find.byType(EditableText)),
          same(editor),
        );
        expect(find.text('Online upload'), findsOneWidget);
        expect(find.text('Library song'), findsOneWidget);
        expect(find.byType(DropdownButtonFormField<String>), findsNothing);
        expect(find.byType(FilterChip), findsNothing);
        expect(
          find.byTooltip('Download song to remote folder'),
          findsOneWidget,
        );
        expect(libraryQueries, ['remix']);
        expect(onlineQueries, ['remix']);
        await query(tester, 'another');
        await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
        pending.complete(
          http.Response(
            jsonEncode({
              'releases': [],
              'tracks': [
                {'id': 'stale', 'title': 'Stale upload'},
              ],
            }),
            200,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Stale upload'), findsNothing);
        expect(find.text('Library song'), findsOneWidget);
        expect(tester.widget<TextField>(field).controller!.text, 'another');
        expect(libraryQueries, ['remix', 'another']);
        expect(onlineQueries, ['remix', 'another']);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets(
    'long press selects a source without toggling online or replacing library results',
    (tester) async {
      final catalogs = _SearchCatalogs();
      final sources = _SearchMusicSources(catalogs);
      addTearDown(() {
        sources.dispose();
        catalogs.dispose();
      });
      var libraryCalls = 0;
      await mount(tester, (_) async {
        libraryCalls++;
        return results(
          songs: [
            {'id': 'saved', 'title': 'Library song'},
          ],
        );
      }, sources: sources);
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('search-online-toggle'));
      await tester.longPress(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<OnlineSearchToggle>(toggle).enabled, false);
      await tester.tap(
        find.byKey(const ValueKey('online-source-ytmusic-spotiflac')),
      );
      await tester.pumpAndSettle();
      expect(sources.searchSource, 'mornye:ytmusic-spotiflac');
      expect(catalogs.queries, isEmpty);
      expect(find.text('Library song'), findsOneWidget);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('YouTube upload'), findsOneWidget);
      expect(find.text('Library song'), findsOneWidget);
      expect(find.text('Browse source'), findsNothing);
      await tester.longPress(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<OnlineSearchToggle>(toggle).enabled, true);
      await tester.tap(find.byKey(const ValueKey('online-source-tidal-web')));
      await tester.pumpAndSettle();
      expect(find.text('Tidal song'), findsOneWidget);
      expect(find.text('YouTube upload'), findsNothing);
      expect(find.text('Library song'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'remix',
      );
      expect(catalogs.queries, ['ytmusic-spotiflac:remix', 'tidal-web:remix']);
      expect(libraryCalls, 1);
      await tester.longPress(toggle);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('online-source-soundcloud')));
      await tester.pumpAndSettle();
      expect(find.text('SoundCloud remix'), findsOneWidget);
      expect(find.text('Library song'), findsOneWidget);
      expect(catalogs.queries.last, 'soundcloud:remix');
      expect(libraryCalls, 1);
      await tester.longPress(toggle);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('online-source-all')));
      await tester.pumpAndSettle();
      expect(sources.searchSource, isNull);
      expect(find.text('Tidal song'), findsOneWidget);
      expect(find.text('YouTube upload'), findsOneWidget);
      expect(find.text('SoundCloud remix'), findsOneWidget);
      expect(catalogs.queries, hasLength(6));
      expect(libraryCalls, 1);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('Tidal song'), findsNothing);
      expect(find.text('Library song'), findsOneWidget);
      expect(libraryCalls, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'all online sources publish independently with badges and one source retry',
    (tester) async {
      final held = Completer<dynamic>();
      final catalogs = _SearchCatalogs()
        ..held['tidal-web'] = held
        ..failures.add('ytmusic-spotiflac');
      final sources = _SearchMusicSources(catalogs, scope: null);
      addTearDown(() {
        sources.dispose();
        catalogs.dispose();
      });
      var libraryCalls = 0;
      await mount(tester, (_) async {
        libraryCalls++;
        return results(
          songs: [
            {'id': 'saved', 'title': 'Library song'},
          ],
        );
      }, sources: sources);
      await query(tester, 'remix');
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('SoundCloud remix'), findsOneWidget);
      expect(find.byTooltip('Source: SoundCloud'), findsOneWidget);
      expect(find.text('Library song'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(catalogs.queries, hasLength(3));
      catalogs.failures.clear();
      final retry = find.byKey(
        const ValueKey('retry-source-mornye:ytmusic-spotiflac'),
      );
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(catalogs.queries, hasLength(4));
      expect(catalogs.queries.last, 'ytmusic-spotiflac:remix');
      held.complete([
        {'id': 'upload', 'name': 'Tidal song'},
      ]);
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(libraryCalls, 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('online song shows its source count as exact matches arrive', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const recording = {
      'id': 'recording',
      'name': 'Shared recording',
      'artists': 'An artist with a long name',
      'duration_ms': 180000,
      'isrc': 'USABC2200123',
    };
    final tidal = Completer<dynamic>()..complete([recording]);
    final youtube = Completer<dynamic>();
    final soundcloud = Completer<dynamic>();
    final catalogs = _SearchCatalogs()
      ..held.addAll({
        'tidal-web': tidal,
        'ytmusic-spotiflac': youtube,
        'soundcloud': soundcloud,
      });
    final sources = _SearchMusicSources(catalogs, scope: null);
    addTearDown(() {
      sources.dispose();
      catalogs.dispose();
    });

    await mount(tester, (_) async => results(), sources: sources);
    await query(tester, 'Shared');
    await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Shared recording'), findsOneWidget);
    expect(find.text(recording['artists']! as String), findsOneWidget);
    expect(find.textContaining(' sources · '), findsNothing);

    youtube.complete([recording]);
    await tester.pump();
    expect(find.text('Shared recording'), findsOneWidget);
    expect(find.textContaining('2 sources · '), findsOneWidget);
    expect(find.byTooltip('2 sources: Tidal, YouTube Music'), findsOneWidget);

    soundcloud.complete([recording]);
    await tester.pumpAndSettle();
    expect(find.text('Shared recording'), findsOneWidget);
    expect(find.textContaining('3 sources · '), findsOneWidget);
    const details = '3 sources: SoundCloud, Tidal, YouTube Music';
    expect(find.byTooltip(details), findsOneWidget);
    expect(
      tester.widget<Text>(find.textContaining('3 sources · ')).semanticsLabel,
      '${recording['artists']}. $details',
    );
    for (final width in [320.0, 390.0]) {
      await tester.binding.setSurfaceSize(Size(width, 700));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.textContaining('3 sources · '));
      await tester.tap(find.textContaining('3 sources · '));
      await tester.pumpAndSettle();
      expect(find.text('Choose a source for Shared recording'), findsOneWidget);
      for (final name in ['SoundCloud', 'Tidal', 'YouTube Music']) {
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text(name),
          ),
          findsOneWidget,
        );
      }
      Navigator.of(tester.element(find.byType(BottomSheet))).pop();
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('mixed online sources distinguish catalog-only choices', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const recording = {
      'id': 'recording',
      'name': 'Shared recording',
      'artists': 'Artist',
      'duration_ms': 180000,
      'isrc': 'USABC2200123',
    };
    final catalogs = _SearchCatalogs(catalogOnly: {'tidal-web'})
      ..held.addAll({
        for (final id in ['tidal-web', 'ytmusic-spotiflac', 'soundcloud'])
          id: Completer<dynamic>()..complete([recording]),
      });
    final sources = _SearchMusicSources(catalogs, scope: null);
    addTearDown(() {
      sources.dispose();
      catalogs.dispose();
    });

    await mount(tester, (_) async => results(), sources: sources);
    await query(tester, 'Shared');
    await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
    await tester.pumpAndSettle();

    const details =
        '3 sources. Audio sources: SoundCloud, YouTube Music. Catalog only: Tidal';
    final subtitle = find.text('3 sources · Artist');
    expect(find.text('Shared recording'), findsOneWidget);
    expect(find.byTooltip(details), findsOneWidget);
    expect(tester.widget<Text>(subtitle).semanticsLabel, 'Artist. $details');

    await tester.ensureVisible(subtitle);
    await tester.tap(subtitle);
    await tester.pumpAndSettle();
    final sheet = find.byType(BottomSheet);
    for (final name in ['SoundCloud', 'Tidal', 'YouTube Music']) {
      final choice = find.descendant(of: sheet, matching: find.text(name));
      final tile = tester.widget<ListTile>(
        find.ancestor(of: choice, matching: find.byType(ListTile)),
      );
      expect(
        (tile.subtitle! as Text).data,
        name == 'Tidal' ? 'Catalog only · Artist · 3:00' : 'Artist · 3:00',
      );
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'online failure leaves library matches usable and retry only requests online',
    (tester) async {
      var libraryCalls = 0;
      final catalogs = _SearchCatalogs()..fail = true;
      final sources = _SearchMusicSources(catalogs);
      addTearDown(() {
        sources.dispose();
        catalogs.dispose();
      });
      await mount(tester, (_) async {
        libraryCalls++;
        return results(
          songs: [
            {'id': 'saved', 'title': 'Library song'},
          ],
        );
      }, sources: sources);
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      expect(find.text('Library song'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      await tester.ensureVisible(find.text('Retry'));
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(catalogs.queries, hasLength(2));
      expect(libraryCalls, 1);
      expect(find.text('Library song'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'filters apply to both result groups without repeating their searches',
    (tester) async {
      final catalogs = _SearchCatalogs()..includeAlbum = true;
      final sources = _SearchMusicSources(catalogs);
      addTearDown(() {
        sources.dispose();
        catalogs.dispose();
      });
      var libraryCalls = 0;
      await mount(tester, (_) async {
        libraryCalls++;
        return results(
          songs: [
            {'id': 'saved', 'title': 'Library song'},
          ],
          albums: [
            {'id': 'album', 'name': 'Library album'},
          ],
        );
      }, sources: sources);
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await query(tester, 'remix');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('search-filter-albums')));
      await tester.pumpAndSettle();
      expect(find.text('Library album'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Online album'),
        150,
        scrollable: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable &&
              widget.axisDirection == AxisDirection.down,
        ),
      );
      expect(find.text('Online album'), findsOneWidget);
      expect(find.text('Library song'), findsNothing);
      expect(find.text('Tidal song'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('search-filter-songs')));
      await tester.pumpAndSettle();
      expect(find.text('Library song'), findsOneWidget);
      expect(find.text('Tidal song'), findsOneWidget);
      expect(find.text('Library album'), findsNothing);
      expect(find.text('Online album'), findsNothing);
      expect(libraryCalls, 1);
      expect(catalogs.queries, hasLength(1));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'online finishes independently while the library request is pending',
    (tester) async {
      final catalogs = _SearchCatalogs();
      final sources = _SearchMusicSources(catalogs);
      addTearDown(() {
        sources.dispose();
        catalogs.dispose();
      });
      final library = Completer<http.Response>();
      await mount(tester, (_) => library.future, sources: sources);
      await query(tester, 'remix');
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Tidal song'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      library.complete(
        results(
          songs: [
            {'id': 'saved', 'title': 'Library song'},
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Library song'), findsOneWidget);
      expect(find.text('Tidal song'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'search stays pinned over discovery and results without losing focus',
    (tester) async {
      tester.view.physicalSize = const Size(393, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await mount(tester, (request) async {
        if (request.url.path.endsWith('search3.view')) {
          return results(
            songs: List.generate(
              20,
              (i) => {'id': '$i', 'title': 'Song $i', 'artist': 'Artist'},
            ),
          );
        }
        return http.Response(
          jsonEncode({
            'subsonic-response': {
              'status': 'ok',
              'genres': {
                'genre': [
                  for (var i = 0; i < 8; i++)
                    {'value': 'Genre $i', 'albumCount': 1},
                ],
              },
              'albumList2': {'album': []},
            },
          }),
          200,
        );
      }, discover: true);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('Recently added'), findsOneWidget);
      expect(find.text('Browse source'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('search-online-toggle')));
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      final fieldBounds = tester.getRect(field);
      ScrollPosition position() => tester
          .state<ScrollableState>(
            find
                .byWidgetPredicate(
                  (w) =>
                      w is Scrollable && w.axisDirection == AxisDirection.down,
                )
                .first,
          )
          .position;
      final tile = find.text('Recently added');
      position().jumpTo(tester.getRect(tile).center.dy - fieldBounds.center.dy);
      await tester.pumpAndSettle();
      expect(tester.getRect(field), fieldBounds);
      expect(tester.getRect(tile).overlaps(fieldBounds), isTrue);
      expect(
        tile.hitTestable(),
        findsNothing,
        reason:
            'The pinned search editor must receive taps over a covered tile.',
      );

      await tester.tap(field);
      await tester.pump();
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      expect(editor.widget.focusNode.hasFocus, isTrue);
      await query(tester, 'song');
      await tester.pumpAndSettle();
      expect(
        tester.state<EditableTextState>(find.byType(EditableText)),
        same(editor),
      );
      expect(editor.widget.focusNode.hasFocus, isTrue);
      final song = find.text('Song 0');
      position().jumpTo(tester.getRect(song).center.dy - fieldBounds.center.dy);
      await tester.pumpAndSettle();
      expect(tester.getRect(field), fieldBounds);
      expect(tester.getRect(song).overlaps(fieldBounds), isTrue);
      expect(song.hitTestable(), findsNothing);
      position().jumpTo(position().maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('Song 19').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Clear search'));
      await tester.pumpAndSettle();
      expect(
        tester.state<EditableTextState>(find.byType(EditableText)),
        same(editor),
      );
      expect(editor.widget.focusNode.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'debounces typing and ignores stale success or failure after query changes',
    (tester) async {
      final requests = <String>[];
      final first = Completer<http.Response>();
      final second = Completer<http.Response>();
      await mount(tester, (request) {
        final text = request.url.queryParameters['query']!;
        requests.add(text);
        return text == 'first' ? first.future : second.future;
      });
      await tester.enterText(find.byType(TextField), 'fir');
      await tester.pump(const Duration(milliseconds: 200));
      expect(requests, isEmpty);
      await query(tester, 'first');
      await query(tester, 'second');
      expect(requests, ['first', 'second']);
      second.complete(
        results(
          songs: [
            {'id': 'new', 'title': 'New result'},
          ],
        ),
      );
      await tester.pumpAndSettle();
      first.completeError(http.ClientException('private error'));
      await tester.pumpAndSettle();
      expect(find.text('New result'), findsOneWidget);
      expect(find.text('Retry search'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('clearing a pending search prevents results from reappearing', (
    tester,
  ) async {
    final pending = Completer<http.Response>();
    var calls = 0;
    await mount(tester, (_) {
      calls++;
      return pending.future;
    });
    await query(tester, 'pending');
    await tester.tap(find.byTooltip('Clear search'));
    pending.complete(
      results(
        songs: [
          {'id': 'old', 'title': 'Old result'},
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Old result'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await query(tester, '   ');
    expect(calls, 1);
    // Also dispose with a queued debounce: it must not issue a request later.
    await tester.enterText(find.byType(TextField), 'unmounted');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
  });

  testWidgets(
    'pagination retries the failed page and preserves earlier results',
    (tester) async {
      var failNextPage = true;
      final failedPage = Completer<http.Response>();
      final pages = <Map<String, String>>[];
      await mount(tester, (request) async {
        final parameters = request.url.queryParameters;
        pages.add(parameters);
        if (parameters['albumOffset'] == '20') {
          if (failNextPage) return failedPage.future;
          return results(
            albums: [
              {'id': 'last', 'name': 'Last album'},
            ],
          );
        }
        return results(
          albums: List.generate(20, (i) => {'id': '$i', 'name': 'Album $i'}),
          songs: [
            {'id': 'song', 'title': 'Matching song'},
          ],
        );
      });
      await query(tester, 'album');
      await tester.pumpAndSettle();
      final scrollable = find
          .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('More albums'),
        400,
        scrollable: scrollable,
      );
      await tester.tap(find.text('More albums'));
      // A second tap before the next frame must not request the same page twice.
      await tester.tap(find.text('More albums'));
      failedPage.complete(http.Response('unavailable', 503));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Retry search').hitTestable(),
        250,
        scrollable: scrollable,
      );
      expect(find.text('Matching song'), findsOneWidget);
      failNextPage = false;
      await tester.tap(find.text('Retry search'));
      await tester.pumpAndSettle();
      expect(pages.map((p) => p['albumOffset']), ['0', '20', '20']);
      expect(pages.last['songCount'], '0');
      expect(find.text('Last album'), findsOneWidget);
      expect(find.text('Matching song'), findsOneWidget);
      expect(find.text('More albums'), findsNothing);
      expect(find.text('Retry search'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

class _SearchCatalogs extends MornyeSources {
  _SearchCatalogs({Set<String> catalogOnly = const {}}) {
    extensions = [
      for (final entry in [
        ('tidal-web', 'Tidal'),
        ('ytmusic-spotiflac', 'YouTube Music'),
        ('soundcloud', 'SoundCloud'),
      ])
        MornyeExtension({
          'id': entry.$1,
          'display_name': entry.$2,
          'version': '1.0.0',
          'download_url': 'https://example.test/extension',
          'sha256': 'synthetic',
          'audio': !catalogOnly.contains(entry.$1),
          'installed': true,
          'enabled': true,
        }),
    ];
    selected = 'tidal-web';
  }
  final queries = <String>[];
  final held = <String, Completer<dynamic>>{};
  final failures = <String>{};
  bool fail = false;
  bool includeAlbum = false;
  @override
  Future<void> choose({
    String? catalog,
    String? audio,
    StreamingQuality? quality,
    bool legacy = false,
  }) async {
    selected = catalog;
    notifyListeners();
  }

  @override
  Future<dynamic> execute(
    Map<String, dynamic> request, {
    Future<void>? abort,
  }) async {
    queries.add('${request['id']}:${request['args'][0]}');
    if (held[request['id']] case final pending?) return pending.future;
    if (fail || failures.contains(request['id'])) {
      throw const SourceException('This source is unavailable. Try again.');
    }
    return [
      if (includeAlbum)
        {
          'id': 'album',
          'name': 'Online album',
          'item_type': 'album',
          'artists': 'Artist',
        },
      {
        'id': 'upload',
        'name': switch (request['id']) {
          'tidal-web' => 'Tidal song',
          'soundcloud' => 'SoundCloud remix',
          _ => 'YouTube upload',
        },
        'artists': 'Artist',
      },
    ];
  }
}

class _SearchMusicSources extends MusicSources {
  _SearchMusicSources(MornyeSources catalogs, {this.scope = 'mornye:tidal-web'})
    : super(extensions: catalogs);
  String? scope;
  @override
  String? get searchSource => scope;
  @override
  Future<void> chooseSearchSource(String? id) async {
    scope = id;
    notifyListeners();
  }
}
