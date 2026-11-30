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
