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
  testWidgets('Mix editor restores a link, opt-out, and timed sequence', (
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
      'Allow linked tracks',
    );
    final strictToggle = find.widgetWithText(
      SwitchListTile,
      'Strict manual sequence',
    );
    final save = find.widgetWithText(FilledButton, 'Save');
    SwitchListTile switchTile(Finder finder) => tester.widget(finder);

    await openEditor();
    expect(switchTile(linksToggle).value, isTrue);
    await tap(linksToggle);
    expect(switchTile(linksToggle).value, isFalse);

    await tap(find.text('Choose source track'));
    await tap(find.text('First song').first);
    await tap(find.text('Add linked track'));
    await tap(find.text('Second song'));
    final chance = find.byType(TextFormField);
    expect(find.text('50'), findsOneWidget);
    await tester.enterText(chance, '101');
    await tap(save);
    expect(find.text('Enter a whole number from 0 to 100.'), findsOneWidget);
    await tester.enterText(chance, '37');
    await tap(save);
    expect(find.text('37% chance'), findsOneWidget);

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
    final cueFields = find.byType(TextFormField);
    await tester.enterText(cueFields.at(0), '121');
    await tap(save);
    expect(
      find.text(
        'Use times within both track durations. The exit must be after zero.',
      ),
      findsOneWidget,
    );
    await tester.enterText(cueFields.at(0), '22.125');
    await tester.enterText(cueFields.at(1), '3.5');
    await tap(save);
    expect(find.text('Exit 22.125 s · Enter 3.500 s'), findsOneWidget);

    await openEditor();
    expect(switchTile(strictToggle).value, isTrue);
    expect(switchTile(linksToggle).onChanged, isNull);
    expect(find.text('1. Second song'), findsOneWidget);
    expect(find.text('Exit 22.125 s · Enter 3.500 s'), findsOneWidget);
    await tap(strictToggle);
    expect(switchTile(linksToggle).onChanged, isNotNull);
    expect(switchTile(linksToggle).value, isFalse);
    await tap(find.widgetWithText(ListTile, 'First song'));
    expect(find.widgetWithText(ListTile, 'Second song'), findsOneWidget);
    expect(find.text('37% chance'), findsOneWidget);
  });
}
