import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/features/playlists/playlist_mix_editor.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playlist_mix.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'support/collection_server.dart';

void main() {
  testWidgets('Mix editor restores a Song Transition, opt-out, and sequence', (
    tester,
  ) async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    tester.view.physicalSize = const Size(800, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = NavidromeClient(
      serverUrl: 'https://music.example.com',
      username: 'test',
      password: 'test',
    );
    addTearDown(client.close);
    final playlist = MusicPlaylist.fromJson(
      CollectionServer().playlist('owned'),
    );

    Future<void> openEditor() async {
      await tester.pumpWidget(const SizedBox.shrink());
      final store = await MixStore.load();
      await tester.pumpWidget(
        MaterialApp(
          home: PlaylistMixEditor(
            client: client,
            store: store,
            playlist: playlist,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    final linksToggle = find.widgetWithText(
      SwitchListTile,
      'Allow Song Transitions',
    );
    final strictToggle = find.widgetWithText(
      SwitchListTile,
      'Strict manual sequence',
    );
    final save = find.widgetWithText(FilledButton, 'Save');
    Finder field(String label) => find.widgetWithText(TextField, label);
    SwitchListTile switchTile(Finder finder) => tester.widget(finder);

    await openEditor();
    expect(switchTile(linksToggle).value, isTrue);
    await tap(linksToggle);
    expect(switchTile(linksToggle).value, isFalse);

    await tap(find.text('Choose source track'));
    await tap(find.text('First song').first);
    await tap(find.text('Add Song Transition'));
    await tap(find.text('Second song'));
    final chance = field('Chance (%)');
    expect(find.text('50'), findsOneWidget);
    await tester.enterText(chance, '101');
    await tap(save);
    expect(find.text('Enter a whole number from 0 to 100.'), findsOneWidget);
    await tester.enterText(chance, '37');
    await tester.enterText(field('Start Second song at'), '0:03.5');
    await tap(find.text('Crossfade'));
    await tap(save);
    final linkedSummary =
        '37% chance · At song end · In 0:03.5 · Crossfade 6 s';
    expect(find.text(linkedSummary), findsOneWidget);

    await tap(strictToggle);
    expect(switchTile(linksToggle).onChanged, isNull);
    await tap(
      find.descendant(
        of: find.widgetWithText(ListTile, '2. Second song'),
        matching: find.byTooltip('Move up'),
      ),
    );
    expect(find.text('1. Second song'), findsOneWidget);
    expect(find.text('2. First song'), findsOneWidget);
    expect(find.text('3. First song'), findsOneWidget);

    await tap(find.text('Transition to First song').first);
    await tap(find.text('Play Second song to the end'));
    final exit = field('Leave Second song at');
    final entry = field('Start First song at');
    await tester.enterText(exit, '121');
    await tap(save);
    expect(
      find.text(
        'Use times within both song durations. The exit must be after zero.',
      ),
      findsOneWidget,
    );
    await tester.enterText(exit, '22.125');
    await tester.enterText(entry, '3.5');
    await tap(save);
    final strictSummary = 'Out 0:22.125 · In 0:03.5 · Hard cut';
    expect(find.text(strictSummary), findsOneWidget);

    await openEditor();
    expect(switchTile(strictToggle).value, isTrue);
    expect(switchTile(linksToggle).onChanged, isNull);
    expect(find.text('1. Second song'), findsOneWidget);
    expect(find.text(strictSummary), findsOneWidget);
    await tap(strictToggle);
    expect(switchTile(linksToggle).onChanged, isNotNull);
    expect(switchTile(linksToggle).value, isFalse);
    await tap(find.widgetWithText(ListTile, 'First song'));
    expect(find.widgetWithText(ListTile, 'Second song'), findsOneWidget);
    expect(find.text(linkedSummary), findsOneWidget);
  });

  testWidgets('Changing transition chance preserves exact cue times', (
    tester,
  ) async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    tester.view.physicalSize = const Size(800, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = NavidromeClient(
      serverUrl: 'https://music.example.com',
      username: 'test',
      password: 'test',
    );
    addTearDown(client.close);
    final playlist = MusicPlaylist.fromJson(
      CollectionServer().playlist('owned'),
    );
    final source = playlist.tracks.first;
    final target = playlist.tracks[1];
    final sourceKey = mixTrackId(source);
    final store = await MixStore.load();
    store.forClient(client).links[sourceKey] = [
      TrackConnection(target, 37, const TransitionCue(59975, 3125)),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: PlaylistMixEditor(
          client: client,
          store: store,
          initialSource: source,
        ),
      ),
    );
    await tester.tap(find.widgetWithText(ListTile, target.title));
    await tester.pumpAndSettle();

    Finder field(String label) => find.widgetWithText(TextField, label);
    String value(Finder finder) =>
        tester.widget<TextField>(finder).controller!.text;

    expect(value(field('Leave ${source.title} at')), '0:59.975');
    expect(value(field('Start ${target.title} at')), '0:03.125');
    await tester.enterText(field('Chance (%)'), '62');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.text('62% chance · Out 0:59.975 · In 0:03.125 · Hard cut'),
      findsOneWidget,
    );

    final restored = await MixStore.load();
    final link = restored.forClient(client).links[sourceKey]!.single;
    expect(link.percent, 62);
    expect(link.cue!.exitMs, 59975);
    expect(link.cue!.entryMs, 3125);

    await tester.tap(find.widgetWithText(ListTile, target.title));
    await tester.pumpAndSettle();
    expect(value(field('Chance (%)')), '62');
    expect(value(field('Leave ${source.title} at')), '0:59.975');
    expect(value(field('Start ${target.title} at')), '0:03.125');
  });
}
