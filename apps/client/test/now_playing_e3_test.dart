import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/features/player/e3/aurora_background.dart';
import 'package:hyperstream_client/features/player/e3/controls.dart';
import 'package:hyperstream_client/features/player/player_controls.dart';
import 'package:hyperstream_client/features/playlists/playlist_mix_editor.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/app_preferences.dart';
import 'package:hyperstream_client/services/library_collections.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';
import 'package:just_audio/just_audio.dart';

import 'support/fake_player.dart';

const _tracks = [
  Track(
    id: 'first-song',
    title: 'A long track title for a compact display',
    artist: 'The Test Quartet',
    album: 'Songs in the queue',
    duration: Duration(minutes: 3),
  ),
  Track(
    id: 'second-song',
    title: 'The next song',
    artist: 'The Test Quartet',
    album: 'Songs in the queue',
    duration: Duration(minutes: 3),
  ),
];

final _playerRoute = find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == 'Music player',
);

Finder _inside(Finder matching) =>
    find.descendant(of: _playerRoute, matching: matching);

Future<void> _transition(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Future<FakePlayer> _openPlayer(
  WidgetTester tester, {
  required Size size,
  double scale = 1,
  ValueNotifier<bool>? reducedMotion,
  bool withCollections = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final player = FakePlayer()..supportsPitchControl = true;
  final motion = reducedMotion ?? ValueNotifier(true);
  final playback = PlaybackService(
    player: player,
    preferences: AppPreferences()..reportListens = false,
    configureSession: (_) async {},
    artworkLoader: (_, _) async => null,
  );
  final client = NavidromeClient(
    serverUrl: 'https://example.test',
    username: 'test',
    password: 'test',
  );
  final collections = withCollections ? LibraryCollections(client) : null;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    motion.dispose();
    final disposing = playback.dispose();
    await tester.pump();
    await disposing;
    collections?.dispose();
    client.close();
  });
  await playback.playAlbum(client, _tracks, 0);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: motion,
        builder: (context, reduceMotion, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: reduceMotion,
            padding: const EdgeInsets.only(bottom: 24),
            viewPadding: const EdgeInsets.only(bottom: 24),
          ),
          child: child!,
        ),
        child: child,
      ),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: PlayerControls(
            playback: playback,
            client: client,
            collections: collections,
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text(_tracks.first.title));
  await _transition(tester);
  expect(_playerRoute, findsOneWidget);
  return player;
}

void main() {
  for (final (size, scale) in [
    (const Size(320, 568), 1.0),
    (const Size(390, 844), 1.0),
    (const Size(1024, 700), 1.0),
    (const Size(844, 390), 1.0),
    (const Size(568, 320), 2.0),
    (const Size(320, 568), 2.0),
  ]) {
    testWidgets(
      'now playing and More fit ${size.width} × ${size.height} at $scale×',
      (tester) async {
        await _openPlayer(tester, size: size, scale: scale);
        final title = _inside(find.text(_tracks.first.title));
        final collapse = _inside(find.byTooltip('Close player'));
        final queue = _inside(find.byTooltip('Show queue'));
        final source = _inside(find.textContaining('Navidrome'));
        final pause = _inside(find.byTooltip('Pause'));
        expect(title, findsOneWidget);
        expect(source, findsOneWidget);
        if (size == const Size(844, 390)) {
          final artist = _inside(find.text(_tracks.first.artist));
          final viewport = tester.getRect(
            _inside(find.byKey(const ValueKey('now-playing-scroll'))),
          );
          for (final element in [title, artist, source, pause]) {
            final bounds = tester.getRect(element);
            expect(bounds.top, greaterThanOrEqualTo(viewport.top));
            expect(bounds.bottom, lessThanOrEqualTo(viewport.bottom));
          }
        }
        final rowY = tester.getCenter(collapse).dy;
        final more = _inside(find.byTooltip('More playback options'));
        final output = _inside(find.byType(UiKitView));
        for (final action in [output, queue, more]) {
          expect(tester.getCenter(action).dy, rowY);
        }
        expect(
          tester.getCenter(output).dx,
          greaterThan(tester.getCenter(collapse).dx),
        );
        expect(
          tester.getCenter(queue).dx,
          greaterThan(tester.getCenter(output).dx),
        );
        expect(
          tester.getCenter(more).dx,
          greaterThan(tester.getCenter(queue).dx),
        );
        expect(rowY, greaterThan(tester.getCenter(pause).dy));
        expect(
          tester.getTopLeft(source).dy,
          greaterThan(tester.getTopLeft(title).dy),
        );
        await tester.ensureVisible(collapse);
        await _transition(tester);
        expect(collapse.hitTestable(), findsOneWidget);
        expect(queue.hitTestable(), findsOneWidget);
        await tester.ensureVisible(pause);
        await _transition(tester);
        expect(pause.hitTestable(), findsOneWidget);
        expect(
          tester
              .widget<AuroraBackground>(find.byType(AuroraBackground))
              .running,
          isFalse,
        );

        await tester.ensureVisible(more);
        await _transition(tester);
        expect(more.hitTestable(), findsOneWidget);
        await tester.tap(more);
        await _transition(tester);
        final audio = find.byKey(const ValueKey('share-audio-file'));
        final cover = find.byKey(const ValueKey('share-cover-image'));
        expect(tester.widget<ListTile>(audio).onTap, isNotNull);
        expect(tester.widget<ListTile>(cover).onTap, isNotNull);
        expect(
          tester.getTopLeft(audio).dy,
          lessThan(tester.getTopLeft(cover).dy),
        );
        expect(find.text('Original file from your library'), findsOneWidget);
        expect(find.textContaining('no audio'), findsOneWidget);
        for (final action in [
          audio,
          cover,
          find.text('Song Transitions'),
          find.text('Playback details'),
        ]) {
          expect(action, findsOneWidget);
          await tester.ensureVisible(action);
          await _transition(tester);
          expect(action.hitTestable(), findsOneWidget);
        }
      },
      variant: TargetPlatformVariant({TargetPlatform.iOS}),
    );
  }

  testWidgets('playback controls reach the player and pause album motion', (
    tester,
  ) async {
    final motion = ValueNotifier(false);
    final player = await _openPlayer(
      tester,
      size: const Size(390, 844),
      reducedMotion: motion,
    );

    Future<void> press(String tooltip) async {
      final button = _inside(find.byTooltip(tooltip));
      await tester.ensureVisible(button);
      await _transition(tester);
      await tester.tap(button);
      await _transition(tester);
    }

    PulsePlayButton playButton() => tester.widget(find.byType(PulsePlayButton));
    expect(playButton().running, isTrue);
    motion.value = true;
    await tester.pump();
    expect(playButton().running, isFalse);
    expect(player.playing, isTrue);
    motion.value = false;
    await tester.pump();
    expect(playButton().running, isTrue);
    await press('Pause');
    expect(player.playing, isFalse);
    expect(playButton().running, isFalse);
    await press('Play');
    expect(player.playing, isTrue);
    await press('Next track');
    expect(player.currentIndex, 1);
    expect(_inside(find.text(_tracks.last.title)), findsOneWidget);
    await press('Previous track');
    expect(player.currentIndex, 0);
    await press('Mute music');
    expect(player.volume, 0);
    await press('Unmute music');
    expect(player.volume, 1);
    await press('Shuffle queue');
    expect(player.shuffleModeEnabled, isTrue);
    await press('Turn shuffle off');
    expect(player.shuffleModeEnabled, isFalse);
    await press('Repeat off');
    expect(player.loopMode, LoopMode.all);
    await press('Repeat all');
    expect(player.loopMode, LoopMode.one);
    await press('Repeat one');
    expect(player.loopMode, LoopMode.off);
    expect(tester.takeException(), isNull);
  });

  testWidgets('More edits settings for only the current song', (tester) async {
    final player = await _openPlayer(tester, size: const Size(390, 844));
    expect(_inside(find.byTooltip('Choose audio output')), findsOneWidget);
    final more = _inside(find.byTooltip('More playback options'));
    await tester.ensureVisible(more);
    await tester.tap(more);
    await _transition(tester);

    final close = find.byTooltip('Close more');
    ModalRoute<dynamic>? panel() => ModalRoute.of(tester.element(close));
    final rootPanel = panel();
    expect(rootPanel, isNotNull);
    final tempoEntry = find.byKey(const ValueKey('more-tempo'));
    await tester.tap(tempoEntry);
    await _transition(tester);
    expect(panel(), same(rootPanel));
    expect(tempoEntry, findsNothing);
    expect(find.text('Share audio file'), findsNothing);
    final pitch = find.byKey(const ValueKey('keep-pitch-toggle'));
    final tempo = find.widgetWithText(ChoiceChip, '1.25×');
    await tester.ensureVisible(tempo);
    await tester.tap(tempo);
    await _transition(tester);
    expect(player.speed, 1.25);
    await tester.ensureVisible(pitch);
    await tester.tap(pitch);
    await _transition(tester);
    expect(player.preservesPitch, isFalse);
    await tester.tap(find.byTooltip('Back to more options'));
    await _transition(tester);
    expect(pitch, findsNothing);
    expect(tempoEntry, findsOneWidget);
    for (final label in [
      'Sleep timer',
      'Save to remote folder',
      'Share audio file',
      'Share cover image',
      'Playback details',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    final audio = find.byKey(const ValueKey('share-audio-file'));
    expect(tester.widget<ListTile>(audio).onTap, isNull);
    expect(find.text('Available on iPhone and iPad'), findsOneWidget);
    final sleep = find.text('Sleep timer');
    await tester.ensureVisible(sleep);
    await tester.tap(sleep);
    await _transition(tester);
    expect(panel(), same(rootPanel));
    expect(tempoEntry, findsNothing);
    await tester.ensureVisible(find.text('End of current track'));
    await tester.tap(find.text('End of current track'));
    await _transition(tester);
    expect(find.text('Sleep at the end of this track'), findsOneWidget);
    expect(tempoEntry, findsOneWidget);

    await tester.ensureVisible(close);
    await tester.tap(close);
    await _transition(tester);
    await tester.tap(_inside(find.byTooltip('Next track')));
    await _transition(tester);
    expect(player.speed, 1);
    expect(player.preservesPitch, isTrue);
    await tester.tap(_inside(find.byTooltip('Previous track')));
    await _transition(tester);
    expect(player.speed, 1.25);
    expect(player.preservesPitch, isFalse);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('More opens rating in place and hands off Song Transitions', (
    tester,
  ) async {
    await _openPlayer(
      tester,
      size: const Size(390, 844),
      withCollections: true,
    );
    expect(
      _inside(find.byTooltip('Song actions for ${_tracks.first.title}')),
      findsNothing,
    );
    final more = _inside(find.byTooltip('More playback options'));
    await tester.ensureVisible(more);
    await tester.tap(more);
    await _transition(tester);

    final close = find.byTooltip('Close more');
    ModalRoute<dynamic>? panel() => ModalRoute.of(tester.element(close));
    final rootPanel = panel();
    expect(rootPanel, isNotNull);
    final rating = find.text('Rating');
    expect(rating, findsOneWidget);
    await tester.ensureVisible(rating);
    await tester.tap(rating);
    await _transition(tester);
    expect(panel(), same(rootPanel));
    expect(find.text('No rating'), findsOneWidget);
    expect(find.text('Song Transitions'), findsNothing);
    final noRating = find.text('No rating');
    await tester.ensureVisible(noRating);
    await tester.tap(noRating);
    await _transition(tester);
    expect(panel(), same(rootPanel));

    final transitions = find.text('Song Transitions');
    expect(transitions, findsOneWidget);
    await tester.ensureVisible(transitions);
    await tester.tap(transitions);
    await _transition(tester);
    expect(find.byType(PlaylistMixEditor), findsOneWidget);
    expect(find.textContaining(_tracks.first.title), findsOneWidget);
    await tester.pageBack();
    await _transition(tester);
    expect(close, findsNothing);
    expect(more.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant({TargetPlatform.windows}));
}
