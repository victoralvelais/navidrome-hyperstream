import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/navidrome_client.dart';
import 'package:hyperstream_client/services/playback_service.dart';
import 'package:hyperstream_client/services/playback_store.dart';
import 'package:hyperstream_client/services/playlist_mix.dart';
import 'package:just_audio/just_audio.dart';

import 'playback_continuity_test.dart'
    show MemoryPlaybackStore, continuityTracks;
import 'support/fake_player.dart';

class _MixPlayer extends FakePlayer {
  bool failNextInsert = false;
  bool bufferAfterSeek = false;
  final states = StreamController<PlayerState>.broadcast();

  @override
  Stream<PlayerState> get playerStateStream => states.stream;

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

  @override
  Future<void> dispose() async {
    await states.close();
    await super.dispose();
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    await super.seek(position, index: index);
    if (bufferAfterSeek) processingState = ProcessingState.buffering;
  }

  @override
  int? get nextIndex {
    final current = currentIndex;
    if (current == null || loaded.isEmpty) return null;
    final order = shuffleModeEnabled
        ? shuffleIndices
        : List.generate(loaded.last.length, (index) => index);
    final position = order.indexOf(current);
    return position + 1 < order.length ? order[position + 1] : null;
  }

  @override
  Future<void> insertAudioSources(int index, List<AudioSource> sources) async {
    loaded[loaded.length - 1] = <AudioSource>[...loaded.last]
      ..insertAll(index, sources);
    activeShuffleOrder!.insert(index, sources.length);
    shuffleIndices = List.of(activeShuffleOrder!.indices);
    if (failNextInsert) {
      failNextInsert = false;
      throw StateError('native insert did not finish');
    }
    emit();
  }
}

class _ConnectionRandom implements Random {
  final rolls = [0, 99, 24, 25, 0, 0, 0];
  int calls = 0;

  @override
  int nextInt(int max) {
    expect(max, 100);
    return rolls[calls++];
  }

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

void main() {
  late _MixPlayer player;
  late PlaybackService playback;
  late NavidromeClient client;
  late MemoryPlaybackStore store;
  late AccountMix account;
  late _ConnectionRandom random;

  final [first, second, duplicate] = continuityTracks;
  const other = Track(
    id: 'other',
    title: 'Other',
    artist: 'Artist',
    album: 'Album',
    duration: Duration(minutes: 3),
  );

  setUp(() {
    player = _MixPlayer();
    store = MemoryPlaybackStore();
    random = _ConnectionRandom();
    final mixes = MixStore();
    client = NavidromeClient(
      serverUrl: 'https://example.test',
      username: 'owner',
      password: 'secret',
    );
    account = mixes.forClient(client);
    playback = PlaybackService(
      player: player,
      playbackStore: (_) => store,
      artworkLoader: (_, _) async => null,
      mixStore: mixes,
      random: random,
    );
  });

  tearDown(() async {
    await playback.dispose();
    client.close();
  });

  test(
    'rolls each connection once per occurrence and rejects cycles',
    () async {
      account.links[mixTrackId(first)] = [
        TrackConnection(other, 0),
        TrackConnection(second, 100),
        TrackConnection(other, 25),
        TrackConnection(duplicate, 100),
      ];
      account.links[mixTrackId(second)] = [TrackConnection(first, 100)];
      account.links[mixTrackId(other)] = [TrackConnection(second, 25)];
      await playback.playAlbum(client, [first, duplicate], 0);
      await playback.skipToNext();
      expect(playback.queue.value.map((item) => item.id), [
        first.id,
        second.id,
        other.id,
        duplicate.id,
      ]);
      expect(playback.mediaItem.value?.id, second.id);
      await playback.skipToNext();
      expect(playback.mediaItem.value?.id, other.id);
      expect(random.calls, 4);
      await playback.skipToPrevious();
      await playback.skipToPrevious();
      expect(random.calls, 4);
      await playback.skipToQueueItem(3);
      await playback.skipToPrevious();
      expect(random.calls, 7);
      expect(playback.queue.value.map((item) => item.id), [
        first.id,
        second.id,
        other.id,
        duplicate.id,
        second.id,
        other.id,
      ]);
    },
  );

  test(
    'strict playlist uses occurrence order and clips across manual skips',
    () async {
      const playlist = MusicPlaylist(
        id: 'mix',
        name: 'Mix',
        owner: 'owner',
        tracks: continuityTracks,
      );
      final mix = account.playlist('playlist/mix')..strict = true;
      final entries = mix.entries(playlist.tracks).keys.toList();
      mix.order = [entries[2], entries[0], entries[1]];
      mix.cues[mix.pair(entries[2], entries[0])] = const TransitionCue(
        2000,
        1000,
      );
      mix.cues[mix.pair(entries[0], entries[1])] = const TransitionCue(
        5000,
        3000,
      );
      account.links[mixTrackId(first)] = [TrackConnection(other, 100)];

      await playback.playPlaylist(
        client,
        playlist,
        2,
        shuffle: true,
        fromRow: true,
      );
      expect(playback.strictMix, isTrue);
      expect(playback.queue.value.map((item) => item.title), [
        duplicate.title,
        first.title,
        second.title,
      ]);
      expect(player.currentIndex, 0);
      final sources = player.loaded.single.cast<ClippingAudioSource>();
      expect(sources.map((source) => source.start?.inMilliseconds), [
        0,
        1000,
        3000,
      ]);
      expect(sources.map((source) => source.end?.inMilliseconds), [
        2000,
        5000,
        null,
      ]);

      await playback.setShuffleMode(AudioServiceShuffleMode.all);
      await playback.setRepeatMode(AudioServiceRepeatMode.one);
      expect(player.shuffleModeEnabled, isFalse);
      expect(player.loopMode, LoopMode.off);
      await playback.skipToNext();
      expect(player.currentIndex, 1);
      expect(player.position, Duration.zero);
      await playback.seek(const Duration(seconds: 10));
      expect(player.position, const Duration(seconds: 4));
      await playback.skipToQueueItem(2);
      expect(player.currentIndex, 2);
      expect(player.position, Duration.zero);
      expect(random.calls, 0);
    },
  );

  test(
    'restores a strict duplicate occurrence with its saved clipping',
    () async {
      store.value = const PlaybackSnapshot(
        tracks: continuityTracks,
        coverArtIds: [null, null, null],
        index: 2,
        position: Duration(seconds: 2),
        strictMix: true,
        allowConnections: false,
        clips: {2: (1000, null)},
      );
      await playback.attachAccount(client, remember: true);
      expect(playback.strictMix, isTrue);
      expect(playback.mediaItem.value?.title, duplicate.title);
      expect(player.currentIndex, 2);
      expect(player.position, const Duration(seconds: 2));
      expect(player.preloads, [false]);
      expect(player.playCalls, 0);
      expect(
        (player.loaded.single.last as ClippingAudioSource).start,
        const Duration(seconds: 1),
      );
    },
  );

  test(
    'restores connection history and inserts next in shuffled order',
    () async {
      account.links[mixTrackId(first)] = [TrackConnection(other, 100)];
      account.links[mixTrackId(second)] = [TrackConnection(other, 100)];
      store.value = PlaybackSnapshot(
        tracks: continuityTracks,
        coverArtIds: const [null, null, null],
        index: 2,
        position: Duration.zero,
        shuffleOrder: const [2, 1, 0],
        linkHistory: {
          2: [mixTrackId(duplicate)],
        },
      );

      await playback.attachAccount(client, remember: true);
      await playback.play();
      expect(random.calls, 0);
      expect(player.shuffleIndices, [2, 1, 0]);

      final insertion = playback.queue
          .firstWhere((items) => items.length == 4)
          .timeout(const Duration(seconds: 5));
      await playback.skipToQueueItem(1);
      await insertion;
      await playback.pause();
      expect(random.calls, 1);
      expect(playback.queue.value.map((item) => item.title), [
        first.title,
        second.title,
        other.title,
        duplicate.title,
      ]);
      expect(player.shuffleIndices, [3, 1, 2, 0]);
      expect(player.shuffleModeEnabled, isTrue);
      await playback.savePlayback();
      expect(store.value?.linkHistory, {
        1: [mixTrackId(second)],
        2: [mixTrackId(second)],
        3: [mixTrackId(duplicate)],
      });
    },
  );

  test('linked cue applies to the first winner in shuffled playback', () async {
    account.links[mixTrackId(first)] = [
      TrackConnection(second, 100, const TransitionCue(8000, 1200, 2000)),
      const TrackConnection(other, 100, TransitionCue(9000, 2400, 3000)),
    ];
    store.value = const PlaybackSnapshot(
      tracks: continuityTracks,
      coverArtIds: [null, null, null],
      index: 0,
      position: Duration.zero,
      shuffleOrder: [0, 2, 1],
    );
    await playback.attachAccount(client, remember: true);
    final inserted = playback.queue.firstWhere((items) => items.length == 5);
    await playback.play();
    await inserted.timeout(const Duration(seconds: 5));

    expect(player.shuffleIndices, [0, 1, 2, 4, 3]);
    final incoming = player.loaded.last[1] as ClippingAudioSource;
    expect(incoming.start, const Duration(milliseconds: 1200));
    expect(player.loaded.last[2], isNot(isA<ClippingAudioSource>()));

    player.position = const Duration(milliseconds: 7900);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final advanced = playback.mediaItem.firstWhere(
      (item) => item?.id == second.id,
    );
    player.position = const Duration(milliseconds: 8100);
    await advanced.timeout(const Duration(seconds: 2));
    expect(player.currentIndex, 1);
    expect(player.position, Duration.zero);

    await playback.pause();
    await playback.savePlayback();
    expect(store.value?.transitions, {0: (8000, 2000)});
    expect(store.value?.clips, {1: (1200, null)});
  });

  test('seeking past a linked exit does not advance the queue', () async {
    account.links[mixTrackId(first)] = [
      const TrackConnection(other, 100, TransitionCue(8000, 1200)),
    ];
    final inserted = playback.queue.firstWhere((items) => items.length == 2);
    await playback.playAlbum(client, [first], 0);
    await inserted.timeout(const Duration(seconds: 5));
    player.position = const Duration(seconds: 7);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    await playback.seek(const Duration(seconds: 9));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(player.currentIndex, 0);
    expect(player.position, const Duration(seconds: 9));
  });

  test(
    'pausing while the main player buffers a handoff pauses the overlap',
    () async {
      await playback.dispose();
      final mixes = MixStore();
      player = _MixPlayer();
      final overlap = _MixPlayer();
      playback = PlaybackService(
        player: player,
        overlapPlayer: () => overlap,
        mixStore: mixes,
        random: random,
        artworkLoader: (_, _) async => null,
      );
      mixes.forClient(client).links[mixTrackId(first)] = [
        const TrackConnection(other, 100, TransitionCue(8000, 1200, 2000)),
      ];
      final inserted = playback.queue.firstWhere((items) => items.length == 2);
      await playback.playAlbum(client, [first], 0);
      await inserted.timeout(const Duration(seconds: 5));

      player.position = const Duration(seconds: 7);
      await overlap.events.stream
          .firstWhere((_) => overlap.playing)
          .timeout(const Duration(seconds: 2));
      expect(
        (overlap.loaded.single.single as ClippingAudioSource).start,
        const Duration(milliseconds: 1200),
      );
      overlap.position = const Duration(milliseconds: 1700);
      final advanced = playback.mediaItem.firstWhere(
        (item) => item?.id == other.id,
      );
      player.bufferAfterSeek = true;
      player.position = const Duration(milliseconds: 8100);
      await advanced.timeout(const Duration(seconds: 2));
      expect(player.position, const Duration(milliseconds: 1850));

      await playback.pause();
      final incomingPlaying = overlap.playing;
      player.processingState = ProcessingState.ready;
      player.states.add(PlayerState(false, ProcessingState.ready));
      expect(incomingPlaying, isFalse);
    },
  );

  test(
    'failed insert retries from the same duplicate and saved position',
    () async {
      account.links[mixTrackId(first)] = [TrackConnection(other, 100)];
      store.value = const PlaybackSnapshot(
        tracks: continuityTracks,
        coverArtIds: [null, null, null],
        index: 2,
        position: Duration(seconds: 17),
        shuffleOrder: [2, 0, 1],
      );
      player.failNextInsert = true;

      await playback.attachAccount(client, remember: true);
      final failure = playback.playbackState
          .firstWhere((state) => state.errorCode != null)
          .timeout(const Duration(seconds: 5));
      await playback.play();
      await failure;
      expect(random.calls, 1);
      expect(player.loaded.last.length, 4);
      expect(playback.queue.value.length, 3);

      await playback.play();
      expect(playback.error.value, isNull);
      expect(player.loaded.last.length, 3);
      expect(player.currentIndex, 2);
      expect(playback.mediaItem.value?.title, duplicate.title);
      expect(player.position, const Duration(seconds: 17));
      expect(player.shuffleIndices, [2, 0, 1]);
      expect(random.calls, 1);

      final insertion = playback.queue
          .firstWhere((items) => items.length == 4)
          .timeout(const Duration(seconds: 5));
      await playback.skipToQueueItem(0);
      await insertion;
      expect(playback.mediaItem.value?.title, first.title);
      expect(random.calls, 2);
      expect(player.shuffleIndices, [3, 0, 1, 2]);
    },
  );
}
