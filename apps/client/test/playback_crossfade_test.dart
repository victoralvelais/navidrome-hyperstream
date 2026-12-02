import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';
import 'package:hyperstream_client/services/playlist_mix.dart';
import 'package:hyperstream_client/services/song_playback_store.dart';
import 'package:just_audio/just_audio.dart';

import 'playback_continuity_test.dart'
    show MemoryPlaybackStore, continuityTracks;
import 'support/fake_player.dart';

class _FadePlayer extends FakePlayer {
  _FadePlayer() {
    supportsPitchControl = true;
  }

  @override
  int? get nextIndex => hasNext ? currentIndex! + 1 : null;

  @override
  Stream<PlayerState> get playerStateStream =>
      Stream.value(PlayerState(playing, processingState));

  @override
  Duration? get duration {
    final row = currentIndex;
    if (row == null || loaded.isEmpty) return super.duration;
    final source = loaded.last[row];
    if (source is! ClippingAudioSource) return super.duration;
    return (source.end ?? super.duration!) - (source.start ?? Duration.zero);
  }

  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) => setAudioSources(
    [source],
    preload: preload,
    initialIndex: initialIndex,
    initialPosition: initialPosition,
  );
}

Future<void> _until(bool Function() condition, String description) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(condition(), isTrue, reason: description);
}

void main() {
  late _FadePlayer outgoing;
  late _FadePlayer overlap;
  late PlaybackService playback;
  late NavidromeClient client;
  late SongPlaybackStore songSettings;

  final playlist = MusicPlaylist(
    id: 'fade',
    name: 'Fade',
    owner: 'listener',
    tracks: continuityTracks.take(2).toList(),
  );

  setUp(() {
    outgoing = _FadePlayer();
    overlap = _FadePlayer();
    client = NavidromeClient(
      serverUrl: 'https://example.test',
      username: 'listener',
      password: 'test',
    );
    final mixes = MixStore();
    final mix = mixes.forClient(client).playlist('playlist/fade')
      ..strict = true;
    final rows = mix.entries(playlist.tracks).keys.toList();
    mix.cues[mix.pair(rows.first, rows.last)] = const TransitionCue(
      20000,
      3000,
      4000,
    );
    songSettings = SongPlaybackStore();
    playback = PlaybackService(
      player: outgoing,
      overlapPlayer: () => overlap,
      mixStore: mixes,
      songPlaybackStore: songSettings,
      artworkLoader: (_, _) async => null,
      playbackStore: (_) => MemoryPlaybackStore(),
    );
  });

  tearDown(() async {
    await playback.dispose();
    client.close();
  });

  Future<void> beginFade() async {
    await playback.playPlaylist(client, playlist, 0);
    outgoing.position = const Duration(seconds: 16);
    await _until(
      () => overlap.playing,
      'incoming player starts in fade window',
    );
    outgoing.position = const Duration(seconds: 18);
    await _until(() => overlap.volume > 0, 'incoming player gains volume');
  }

  test(
    'overlaps clipped tracks and hands off at the incoming position',
    () async {
      await beginFade();
      final incoming = overlap.loaded.single.single as ClippingAudioSource;
      expect(incoming.start, const Duration(seconds: 3));
      expect(playback.mediaItem.value?.id, playlist.tracks.first.id);
      expect(outgoing.volume, closeTo(sqrt(.5), .001));
      expect(overlap.volume, closeTo(sqrt(.5), .001));

      await playback.pause();
      expect(overlap.playing, isFalse);
      await playback.play();
      await _until(
        () => overlap.playing,
        'overlap resumes with outgoing track',
      );

      overlap.position = const Duration(seconds: 4);
      await outgoing.seek(Duration.zero, index: 1);
      await _until(
        () => !overlap.playing,
        'overlap stops after native advance',
      );
      expect(playback.mediaItem.value?.id, playlist.tracks.last.id);
      expect(outgoing.position, const Duration(milliseconds: 4150));
      expect(outgoing.volume, 1);
      expect(overlap.volume, 0);
    },
  );

  test('manual skip during a fade starts at the incoming cue', () async {
    await beginFade();
    overlap.position = const Duration(seconds: 2);

    await playback.skipToNext();
    await _until(() => !overlap.playing, 'manual skip stops the overlap');
    expect(playback.mediaItem.value?.id, playlist.tracks.last.id);
    expect(outgoing.position, Duration.zero);
    expect(outgoing.volume, 1);
  });

  test('seeking out of a fade restores the outgoing track', () async {
    await beginFade();

    await playback.seek(const Duration(seconds: 2));
    await _until(() => !overlap.playing, 'seek stops the overlap');

    expect(playback.mediaItem.value?.id, playlist.tracks.first.id);
    expect(outgoing.position, const Duration(seconds: 2));
    expect(outgoing.volume, 1);
    expect(overlap.volume, 0);
  });

  test(
    'overlap error falls back to the incoming cue without retrying',
    () async {
      await beginFade();
      overlap.position = const Duration(seconds: 2);
      final playCalls = overlap.playCalls;

      overlap.errors.add(PlayerException(1, 'overlap failed', 0));
      await _until(() => !overlap.playing, 'failure stops the overlap');
      expect(outgoing.volume, 1);
      expect(overlap.volume, 0);
      expect(playback.error.value, isNull);

      outgoing.position = const Duration(seconds: 19);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(overlap.playCalls, playCalls);

      await outgoing.seek(Duration.zero, index: 1);
      expect(playback.mediaItem.value?.id, playlist.tracks.last.id);
      expect(outgoing.position, Duration.zero);
      expect(outgoing.volume, 1);
    },
  );

  test('incoming effects apply while the incoming clip is audible', () async {
    await songSettings.set(
      SongPlaybackStore.keyFor(client, playlist.tracks.last),
      const SongPlaybackSettings(speed: 1.5, keepPitch: false),
    );

    await beginFade();
    expect(outgoing.speed, 1);
    expect(outgoing.preservesPitch, isTrue);
    expect(overlap.speed, 1.5);
    expect(overlap.preservesPitch, isFalse);
  });
}
