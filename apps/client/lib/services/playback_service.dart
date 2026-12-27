import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/library.dart';
import '../models/source_reference.dart';
import 'external_provider.dart';
import 'external_sources.dart';
import 'music_sources.dart';
import 'music_provider.dart';
import 'app_preferences.dart';
import 'navidrome_client.dart';
import 'listen_tracker.dart';
import 'startup_stage.dart';
import 'system_artwork.dart';
import 'playback_store.dart';
import 'playlist_mix.dart';
import 'song_playback_store.dart';
import 'playback_diagnostics.dart';

class SleepTimerState {
  const SleepTimerState({this.deadline, this.endOfTrack = false});
  final DateTime? deadline;
  final bool endOfTrack;
}

/// One instance for the application, independent of navigation and widgets.
/// just_audio owns the native queue, including transitions while backgrounded.
class PlaybackService extends BaseAudioHandler {
  PlaybackService({
    AudioPlayer? player,
    AppPreferences? preferences,
    SongPlaybackStore? songPlaybackStore,
    MixStore? mixStore,
    Future<void> Function(AudioSessionConfiguration)? configureSession,
    Duration Function()? listeningClock,
    DateTime Function()? listeningTime,
    Future<Uri?> Function(NavidromeClient, String)? artworkLoader,
    DateTime Function()? timerClock,
    Random? random,
    PlaybackStore Function(NavidromeClient)? playbackStore,
    Uri Function(SourceReference)? sourceStreamUri,
    Future<bool> Function(SourceReference)? verifySource,
    Future<void> Function()? resetSourcePlayback,
    SourceException? Function(SourceReference)? sourceFailure,
    Future<void> Function(String, SourceReference)? rememberSpotifyMatch,
    ValueListenable<Map<String, SourcePlaybackInfo>>? sourcePlaybackInfo,
    PlaybackDiagnostics? diagnostics,
    AudioPlayer Function()? overlapPlayer,
    this.sourceLoadTimeout = const Duration(seconds: 90),
  }) : _player = player ?? AudioPlayer(),
       diagnostics = diagnostics ?? PlaybackDiagnostics.instance,
       preferences = preferences ?? AppPreferences(),
       songPlaybackStore = songPlaybackStore ?? SongPlaybackStore(),
       mixStore = mixStore ?? MixStore(),
       _configureSession = configureSession ?? _configureNativeSession,
       _artworkLoader = artworkLoader ?? SystemArtwork().load,
       _timerClock = timerClock ?? DateTime.now,
       _random = random ?? Random() {
    _sourceStreamUri = sourceStreamUri ?? MusicSources.instance.streamUri;
    _sourceFailure = sourceFailure ?? MusicSources.instance.playbackFailure;
    _rememberSpotifyMatch =
        rememberSpotifyMatch ?? MornyeSources.instance.rememberSpotifyMatch;
    _verifySource = verifySource ?? MusicSources.instance.verifyPlayback;
    _resetSourcePlayback =
        resetSourcePlayback ?? MusicSources.instance.resetPlayback;
    _sourcePlaybackInfo =
        sourcePlaybackInfo ?? MusicSources.instance.playbackInfo;
    _sourcePlaybackInfo.addListener(_publishSourceInfo);
    _storeFactory = playbackStore;
    // Song Transition crossfades need a second native player. The iOS
    // (AVPlayer) and Windows (MediaPlayer) backends both support independent
    // instances; elsewhere, or with an injected test player, cue points still
    // apply but transitions are hard cuts.
    _overlapFactory =
        overlapPlayer ??
        (player == null && (Platform.isIOS || Platform.isWindows)
            ? () => AudioPlayer(
                handleInterruptions: false,
                handleAudioSessionActivation: false,
              )
            : null);
    this.mixStore.crossfadeSupported = _overlapFactory != null;
    _listenTracker = ListenTracker(
      elapsed: listeningClock ?? () => _listeningClock.elapsed,
      now: listeningTime ?? DateTime.now,
      onListen: _submitListen,
    );
    this.preferences.addListener(_syncListening);
    _subscriptions.addAll([
      _player.playbackEventStream.listen((_) => _publishState()),
      _player.playerStateStream.listen((_) => _publishState()),
      _player.currentIndexStream.listen((_) => _publishItem()),
      _player.durationStream.listen((_) => _publishItem()),
      _player.errorStream.listen(_reportFailure),
    ]);
  }

  static Future<PlaybackService> initialize({
    AppPreferences? preferences,
    ValueChanged<StartupStage>? onStage,
    PlaybackStore Function(NavidromeClient)? playbackStore,
    SongPlaybackStore? songPlaybackStore,
  }) async {
    onStage?.call(StartupStage.player);
    final songSettings = songPlaybackStore ?? await SongPlaybackStore.load();
    final mixes = await MixStore.load();
    PlaybackService build() => PlaybackService(
      preferences: preferences,
      songPlaybackStore: songSettings,
      mixStore: mixes,
      playbackStore: playbackStore ?? FilePlaybackStore.new,
    );
    final handler = Platform.isIOS
        ? await AudioService.init<PlaybackService>(builder: build)
        : build();
    try {
      // Configure before the first play on every platform. just_audio also
      // consults this shared session on Windows; lazy first-play setup can race
      // with WinRT's initial paused-state notification and cancel playback.
      onStage?.call(StartupStage.audioSession);
      await handler._configureSession(
        sessionConfiguration(handler.preferences.mixWithOthers),
      );
      onStage?.call(StartupStage.volume);
      await handler._player.setVolume(handler.preferences.volume);
    } on Object {
      await handler.dispose();
      rethrow;
    }
    return handler;
  }

  final AudioPlayer _player;
  final PlaybackDiagnostics diagnostics;
  final Duration sourceLoadTimeout;
  late final SourceException? Function(SourceReference) _sourceFailure;
  late final Future<void> Function(String, SourceReference)
  _rememberSpotifyMatch;
  late final Uri Function(SourceReference) _sourceStreamUri;
  late final Future<bool> Function(SourceReference) _verifySource;
  late final Future<void> Function() _resetSourcePlayback;
  late final ValueListenable<Map<String, SourcePlaybackInfo>>
  _sourcePlaybackInfo;

  String _playbackSource(Track track) {
    final source = track.source;
    if (source == null) return 'navidrome';
    return _sourcePlaybackInfo.value[source.playbackSelectionKey]?.sourceId ??
        source.sourceId;
  }

  String _audioDetails(Track track) {
    final source = track.source;
    if (source == null) return track.audioDetails;
    return _sourcePlaybackInfo.value[source.playbackSelectionKey]?.label ??
        [
          musicSourceName(source.sourceId),
          if (track.audioDetails.isNotEmpty) track.audioDetails,
        ].join(' · ');
  }

  void _publishSourceInfo() {
    if (_disposed || queue.value.isEmpty) return;
    final items = queue.value.indexed.map((entry) {
      final track = trackAt(entry.$1);
      if (track?.source == null) return entry.$2;
      return entry.$2.copyWith(
        extras: {
          ...?entry.$2.extras,
          'audioDetails': _audioDetails(track!),
          'playbackSourceId': _playbackSource(track),
        },
      );
    }).toList();
    queue.add(items);
    _publishItem();
  }

  bool _needsPlaybackReset = false;
  (int, Object)? _reportedTerminalFailure;
  bool _resettingPlayback = false;
  Completer<Duration?>? _loadFailure;
  int? _sourceVerificationEpoch;
  int? _verificationRecoveryRevision;
  final _sourceArtwork = SystemArtwork();
  final AppPreferences preferences;
  final SongPlaybackStore songPlaybackStore;
  final MixStore mixStore;
  bool _strictMix = false;
  bool get strictMix => _strictMix;
  bool _allowConnections = true;
  Map<int, (int, int?)> _clips = const {};
  Map<int, List<String>> _linkHistory = const {};
  Map<int, (int?, int)> _transitions = const {};
  late final AudioPlayer Function()? _overlapFactory;
  AudioPlayer? _overlap;
  Timer? _transitionTimer;
  _FadeStage _fadeStage = _FadeStage.idle;
  int? _fadeIndex;
  int _fadeEpoch = 0;
  bool _mainAttenuated = false;
  Duration? _lastTransitionPosition;
  int? _lastTransitionIndex;

  /// Whether Song Transitions can overlap songs on this device.
  bool get supportsCrossfade => _overlapFactory != null;
  bool _insertingLinks = false;
  AccountMix? _accountMix;
  final songPlaybackSettings = ValueNotifier(const SongPlaybackSettings());
  String? _activeSongKey;
  int _songSettingsEpoch = 0;
  Future<void> _songSettingsPending = Future.value();
  final Future<void> Function(AudioSessionConfiguration) _configureSession;
  final ValueNotifier<String?> settingsError = ValueNotifier(null);
  final ValueNotifier<String?> listeningNotice = ValueNotifier(null);
  final _listeningClock = Stopwatch()..start();
  late final ListenTracker _listenTracker;
  Timer? _listenTimer;
  NavidromeClient? _listeningClient;
  List<Track> _listeningTracks = const [];
  int? _listeningIndex;
  int _listeningGeneration = 0;
  int _seekDepth = 0;
  bool get _seeking => _seekDepth > 0;
  int _pauseDepth = 0;
  bool _disposed = false;
  Future<void> _settingsPending = Future.value();
  bool get supportsMixing => Platform.isIOS;
  bool get supportsPitchControl => _player.supportsPitchControl;
  bool get canEditSongSettings =>
      !_disposed && !_loading && error.value == null && _activeSongKey != null;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  final ValueNotifier<String?> error = ValueNotifier(null);
  Future<void> _pending = Future.value();
  int _revision = 0;
  bool _loading = false;
  bool _playWhenReady = false;
  final Future<Uri?> Function(NavidromeClient, String) _artworkLoader;
  final DateTime Function() _timerClock;
  final Random _random;
  final Set<int> _requestedArtwork = {};
  final ValueNotifier<SleepTimerState?> sleepTimer = ValueNotifier(null);
  Timer? _sleepTick;
  int? _sleepIndex;
  Duration _sleepPosition = Duration.zero;
  PlaybackStore Function(NavidromeClient)? _storeFactory;
  PlaybackStore? _continuityStore;
  NavidromeClient? _continuityClient;
  int _accountEpoch = 0;
  Timer? _checkpointTimer;
  Future<void> _saving = Future.value();
  bool _checkpointQueued = false;
  String? _checkpointState;
  List<String?> _queueCovers = const [];
  _RestoredShuffleOrder? _restoredOrder;
  NavidromeClient? _queueClient;
  PlaybackSnapshot? _retrySnapshot;

  SpotifyMatchChoiceRequired? get recordingChoice {
    final snapshot = _retrySnapshot;
    if (_disposed || error.value == null || snapshot == null) return null;
    final source = snapshot.tracks[snapshot.index].source;
    if (source == null) return null;
    final failure = _sourceFailure(source);
    return failure is SpotifyMatchChoiceRequired &&
            failure.track.identity == source.identity &&
            error.value == failure.message
        ? failure
        : null;
  }

  Future<void> playRecordingChoice(
    SpotifyMatchChoiceRequired choice,
    SourceReference selected,
  ) async {
    if (!identical(recordingChoice, choice)) return;
    final epoch = _reconnectEpoch;
    await _rememberSpotifyMatch(choice.track.trackId, selected);
    if (epoch == _reconnectEpoch && identical(recordingChoice, choice)) {
      await play();
    }
  }

  Timer? _reconnectTimer;
  int _reconnectEpoch = 0;
  int? _probeEpoch;
  int _reconnectAttempt = 0;
  int _healthyReloads = 0;
  DateTime? _healthyPlaybackSince;
  bool _reconnectWanted = false;
  bool _loadingRecovery = false;
  bool get reconnecting => _reconnectWanted;
  bool get canRetryPlayback =>
      _retrySnapshot != null && _queueClient?.isClosed == false;
  final ValueNotifier<String?> continuityNotice = ValueNotifier(null);

  /// Called only after AccountSession has successfully verified this account.
  /// Temporary sign-ins never read or write a saved queue.
  Future<void> attachAccount(
    NavidromeClient client, {
    required bool remember,
  }) async {
    if (_disposed || identical(client, _continuityClient)) return;
    final epoch = ++_accountEpoch;
    final revision = _revision;
    _continuityClient = client;
    _continuityStore = null;
    _checkpointTimer?.cancel();
    continuityNotice.value = null;
    if (!remember || _storeFactory == null) return;
    final store = _storeFactory!(client);
    try {
      final saved = await store.read().timeout(const Duration(seconds: 3));
      if (_disposed || epoch != _accountEpoch || client.isClosed) return;
      _continuityStore = store;
      _checkpointTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (_player.playing) unawaited(savePlayback());
      });
      if (revision != _revision) {
        // A user selection/clear made while disk was loading takes precedence.
        if (_listeningTracks.isEmpty) {
          await store.clear();
        } else {
          await savePlayback();
        }
        return;
      }
      if (saved != null) {
        saved.validate();
        await _loadQueue(
          client,
          saved.tracks,
          saved.index,
          restored: saved,
          autoplay: false,
        );
      }
    } on Object {
      if (!_disposed && epoch == _accountEpoch) {
        _continuityStore = null; // Preserve unread or newer saved data.
        continuityNotice.value = 'Your saved queue could not be restored. You can still select music; reopen the app to try again.';
      }
    }
  }

  PlaybackSnapshot? _snapshot() {
    final index = _player.currentIndex;
    if (_loading ||
        _insertingLinks ||
        _listeningTracks.isEmpty ||
        index == null ||
        index < 0 ||
        index >= _listeningTracks.length) {
      return null;
    }
    return PlaybackSnapshot(
      strictMix: _strictMix,
      allowConnections: _allowConnections,
      clips: _clips,
      linkHistory: _linkHistory,
      transitions: _transitions,
      tracks: _listeningTracks,
      coverArtIds: _queueCovers,
      index: index,
      position: _player.position,
      shuffleOrder: _player.shuffleModeEnabled
          ? List.unmodifiable(_player.shuffleIndices)
          : const [],
      repeat: _player.loopMode.name,
      speed: _player.speed,
    );
  }

  Future<void> savePlayback() {
    final store = _continuityStore;
    final snapshot = _snapshot();
    if (_disposed ||
        store == null ||
        snapshot == null ||
        error.value != null ||
        !identical(_continuityClient, _listeningClient)) {
      return _saving;
    }
    final epoch = _accountEpoch;
    _saving = _saving.then((_) async {
      try {
        await store.write(snapshot);
        if (!_disposed && epoch == _accountEpoch) continuityNotice.value = null;
      } on Object {
        if (!_disposed && epoch == _accountEpoch) {
          continuityNotice.value = 'Playback continues, but your queue or position could not be saved.';
        }
      }
    });
    return _saving;
  }

  void _scheduleCheckpoint() {
    if (_checkpointQueued ||
        _disposed ||
        _loading ||
        _continuityStore == null) {
      return;
    }
    _checkpointQueued = true;
    scheduleMicrotask(() {
      _checkpointQueued = false;
      if (!_disposed) unawaited(savePlayback());
    });
  }

  Future<void> suspendForAccountSwitch() async {
    final saving = savePlayback();
    ++_accountEpoch;
    _continuityClient = null;
    _continuityStore = null;
    _checkpointTimer?.cancel();
    await reset(clearSaved: false);
    await saving;
  }

  PlaybackSnapshot? get _failedQueue =>
      (error.value != null || _loadingRecovery) && canRetryPlayback
      ? _retrySnapshot
      : null;

  List<Track> get _visibleTracks => _failedQueue?.tracks ?? _listeningTracks;

  Iterable<Track> get queueTracks => UnmodifiableListView(_visibleTracks);

  Track? trackAt(int index) => index >= 0 && index < _visibleTracks.length
      ? _visibleTracks[index]
      : null;

  /// Entries before/after the selected occurrence in playback order, including
  /// duplicate songs. Earlier entries are not necessarily listening history.
  List<int> get earlierIndices => _queueIndices(beforeCurrent: true);
  List<int> get upcomingIndices => _queueIndices(beforeCurrent: false);

  List<int> _queueIndices({required bool beforeCurrent}) {
    final saved = _failedQueue;
    final current = saved?.index ?? _player.currentIndex;
    if (current == null) return const [];
    final shuffled =
        saved?.shuffleOrder ??
        (_player.shuffleModeEnabled ? _player.shuffleIndices : const <int>[]);
    final order = shuffled.isNotEmpty
        ? shuffled
        : List.generate(saved?.tracks.length ?? queue.value.length, (i) => i);
    final at = order.indexOf(current);
    if (at < 0) return const [];
    return (beforeCurrent ? order.take(at) : order.skip(at + 1)).toList();
  }

  void setSleepTimer({Duration? duration, bool endOfTrack = false}) {
    cancelSleepTimer();
    if (mediaItem.value == null || (duration == null && !endOfTrack)) return;
    if (duration != null && duration <= Duration.zero) return;
    _sleepIndex = _player.currentIndex;
    _sleepPosition = _player.position;
    sleepTimer.value = SleepTimerState(
      deadline: duration == null ? null : _timerClock().add(duration),
      endOfTrack: endOfTrack,
    );
    _sleepTick = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _checkSleepTimer(),
    );
  }

  void cancelSleepTimer() {
    _sleepTick?.cancel();
    _sleepTick = null;
    sleepTimer.value = null;
    _sleepIndex = null;
  }

  void _checkSleepTimer() {
    final timer = sleepTimer.value;
    if (timer == null || _disposed || _loading) return;
    final expired =
        timer.deadline != null && !_timerClock().isBefore(timer.deadline!);
    final ended =
        timer.endOfTrack &&
        (_player.processingState == ProcessingState.completed ||
            _player.currentIndex != _sleepIndex ||
            (!_seeking &&
                _sleepPosition > const Duration(seconds: 2) &&
                _player.position < const Duration(seconds: 1)));
    _sleepPosition = _player.position;
    if (expired || ended) {
      cancelSleepTimer();
      final revision = _revision;
      // Native events may be synchronous. Defer commands until the stream
      // callback returns so a nested event cannot put playback into error.
      scheduleMicrotask(() {
        if (!_disposed && revision == _revision) unawaited(pause());
      });
    }
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) =>
      _changeSetting(() async {
        await _player.setLoopMode(switch (repeatMode) {
          AudioServiceRepeatMode.one =>
            _strictMix ? LoopMode.off : LoopMode.one,
          AudioServiceRepeatMode.all ||
          AudioServiceRepeatMode.group => LoopMode.all,
          _ => LoopMode.off,
        });
        _publishState();
      });

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) =>
      _changeSetting(() async {
        final enabled = shuffleMode != AudioServiceShuffleMode.none;
        if (enabled && _strictMix) return;
        if (enabled) {
          _restoredOrder?.reshuffle = true;
          try {
            await _player.shuffle();
          } finally {
            _restoredOrder?.reshuffle = false;
          }
        }
        await _player.setShuffleModeEnabled(enabled);
        _publishState();
      });

  @override
  Future<void> setSpeed(double speed) {
    if (!speed.isFinite || speed < .5 || speed > 2 || !canEditSongSettings) {
      return Future.value();
    }
    return _queueSongSettings(
      (value) => SongPlaybackSettings(speed: speed, keepPitch: value.keepPitch),
    );
  }

  Future<void> adjustSpeed(double delta) {
    if (!delta.isFinite || !canEditSongSettings) return Future.value();
    return _queueSongSettings(
      (value) => SongPlaybackSettings(
        speed: (((value.speed + delta).clamp(.5, 2)) * 100).round() / 100,
        keepPitch: value.keepPitch,
      ),
    );
  }

  Future<void> setKeepPitch(bool enabled) {
    if (!canEditSongSettings) return Future.value();
    if (!supportsPitchControl) {
      settingsError.value = 'Pitch control is unavailable on this device.';
      return Future.value();
    }
    return _queueSongSettings(
      (value) => SongPlaybackSettings(speed: value.speed, keepPitch: enabled),
    );
  }

  void _selectSongSettings(String? key) {
    _activeSongKey = key;
    ++_songSettingsEpoch;
    // A stalled command for an abandoned song must not hold up another song.
    _songSettingsPending = Future.value();
    songPlaybackSettings.value = key == null
        ? const SongPlaybackSettings()
        : songPlaybackStore.get(key);
  }

  bool _songIsCurrent(String key, int epoch) =>
      !_disposed && _activeSongKey == key && _songSettingsEpoch == epoch;

  Future<bool> _applySongSettings(
    SongPlaybackSettings value,
    bool Function() current,
  ) async {
    if (!current()) return false;
    if (supportsPitchControl && _player.preservesPitch != value.keepPitch) {
      await _player.setPreservesPitch(value.keepPitch);
    }
    if (!current()) return false;
    if (_player.speed != value.speed) await _player.setSpeed(value.speed);
    return current();
  }

  Future<void> _queueSongSettings([
    SongPlaybackSettings Function(SongPlaybackSettings)? change,
  ]) {
    final key = _activeSongKey;
    final epoch = _songSettingsEpoch;
    if (key == null) return Future.value();
    bool current() => _songIsCurrent(key, epoch) && !_loading;
    _songSettingsPending = _songSettingsPending.then((_) async {
      if (!current()) return;
      final saved = songPlaybackStore.get(key);
      final value = change == null ? saved : change(saved);
      try {
        if (!await _applySongSettings(value, current)) {
          _repairCurrentSongSettings();
          return;
        }
        if (change != null) unawaited(songPlaybackStore.set(key, value));
        songPlaybackSettings.value = value;
        settingsError.value = null;
        _publishState();
        _scheduleCheckpoint();
      } on Object {
        if (current()) {
          settingsError.value =
              'Could not change this song\'s audio settings. Try again.';
        } else {
          _repairCurrentSongSettings();
        }
      }
    });
    return _songSettingsPending;
  }

  Future<bool> _restoreSongSettings(
    SongPlaybackSettings value,
    bool Function() current,
  ) async {
    try {
      final applied = await _applySongSettings(value, current);
      if (applied) settingsError.value = null;
      return applied;
    } on Object {
      if (!current()) return false;
      // A rejected setting is not a failed stream. Keep the saved choice for
      // another attempt, and let the song play with the available settings.
      settingsError.value = 'Could not apply this song\'s saved audio settings. Adjust the tempo or pitch to try again.';
      return true;
    }
  }

  void _repairCurrentSongSettings() {
    // Native events can be synchronous; don't issue nested commands from them.
    scheduleMicrotask(() {
      if (canEditSongSettings) unawaited(_queueSongSettings());
    });
  }

  void _syncSongSettings() {
    if (_disposed || _loading || error.value != null) return;
    final client = _listeningClient;
    final track = trackAt(_player.currentIndex ?? -1);
    if (client == null || track == null) return;
    final key = SongPlaybackStore.keyFor(client, track);
    if (key == _activeSongKey) return;
    _selectSongSettings(key);
    _repairCurrentSongSettings();
  }

  Stream<Duration> get positionStream => _player.positionStream;
  Duration get position => _player.position;

  static AudioSessionConfiguration sessionConfiguration(bool mix) =>
      const AudioSessionConfiguration.music().copyWith(
        // Explicit zero also clears an earlier mixWithOthers choice.
        avAudioSessionCategoryOptions: mix
            ? AVAudioSessionCategoryOptions.mixWithOthers
            : AVAudioSessionCategoryOptions.none,
      );

  static Future<void> _configureNativeSession(
    AudioSessionConfiguration configuration,
  ) async => (await AudioSession.instance).configure(configuration);

  Future<void> _changeSetting(Future<void> Function() apply) {
    _settingsPending = _settingsPending.then((_) async {
      try {
        await apply();
        settingsError.value = null;
        _scheduleCheckpoint();
      } on Object {
        // A setting failure must not put the playing queue into an error state.
        settingsError.value = 'Could not change the audio setting. Try again.';
      }
    });
    return _settingsPending;
  }

  Future<void> setAppVolume(double value) {
    if (!value.isFinite) return Future.value();
    final level = value.clamp(0.0, 1.0);
    return _changeSetting(() async {
      await _player.setVolume(level);
      // Disk writes are serialized by preferences; keep slider input responsive.
      unawaited(preferences.setVolume(level));
    });
  }

  Future<void> toggleMute() => _changeSetting(() async {
    final level = preferences.volume == 0 ? preferences.audibleVolume : 0.0;
    await _player.setVolume(level);
    unawaited(preferences.setVolume(level));
  });

  Future<void> setMixWithOthers(bool value) => _changeSetting(() async {
    await _configureSession(sessionConfiguration(value));
    await preferences.setMixWithOthers(value);
  });

  // Serializing replacement and reset prevents an older selection from taking
  // over a newer one. Revisions let queued, superseded selections be skipped.
  Future<void> playAlbum(
    NavidromeClient client,
    List<Track> tracks,
    int index, {
    String? coverArtId,
    bool shuffle = false,
  }) => _loadQueue(
    client,
    tracks,
    index,
    coverArtId: coverArtId,
    shuffle: shuffle,
  );

  Future<void> playPlaylist(
    NavidromeClient client,
    MusicPlaylist playlist,
    int index, {
    bool shuffle = false,
    bool fromRow = false,
  }) {
    final mix = mixStore.forClient(client).playlist('playlist/${playlist.id}');
    if (!mix.strict || playlist.owner != client.username || playlist.readOnly) {
      if (mix.connections) {
        return playAlbum(client, playlist.tracks, index, shuffle: shuffle);
      }
      return _loadQueue(
        client,
        playlist.tracks,
        index,
        shuffle: shuffle,
        allowConnections: false,
      );
    }
    final entries = mix.entries(playlist.tracks);
    final sequence = mix.sequence(entries);
    if (index < 0 || index >= sequence.length) return Future.value();
    final tracks = [for (final key in sequence) entries[key]!];
    final clips = <int, (int, int?)>{};
    final transitions = <int, (int?, int)>{};
    for (var i = 0; i + 1 < tracks.length; i++) {
      final cue = mix.cues[mix.pair(sequence[i], sequence[i + 1])];
      final start = clips[i]?.$1 ?? 0;
      if (cue == null ||
          !cue.fits(tracks[i], tracks[i + 1]) ||
          (cue.exitMs != null && cue.exitMs! <= start)) {
        continue;
      }
      // Strict exits are built into the native clip; only the overlap is
      // left to the transition engine.
      if (cue.exitMs != null) clips[i] = (start, cue.exitMs);
      if (cue.entryMs > 0) clips[i + 1] = (cue.entryMs, null);
      if (cue.fadeMs > 0) transitions[i] = (null, cue.fadeMs);
    }
    final first = fromRow ? sequence.indexOf(entries.keys.elementAt(index)) : 0;
    return _loadQueue(
      client,
      tracks,
      first,
      strictMix: true,
      allowConnections: false,
      clips: clips,
      transitions: transitions,
    );
  }

  Future<void> playGeneratedPlaylist(
    NavidromeClient client,
    String? key,
    List<Track> tracks,
    int index, {
    bool shuffle = false,
  }) {
    if (key == null || mixStore.forClient(client).playlist(key).connections) {
      return playAlbum(client, tracks, index, shuffle: shuffle);
    }
    return _loadQueue(
      client,
      tracks,
      index,
      shuffle: shuffle,
      allowConnections: false,
    );
  }

  Future<void> _loadQueue(
    NavidromeClient client,
    List<Track> tracks,
    int index, {
    String? coverArtId,
    bool shuffle = false,
    PlaybackSnapshot? restored,
    bool autoplay = true,
    bool preserveSleepTimer = false,
    bool automaticRecovery = false,
    bool verificationRecovery = false,
    bool strictMix = false,
    bool allowConnections = true,
    Map<int, (int, int?)> clips = const {},
    Map<int, (int?, int)> transitions = const {},
  }) {
    if (tracks.isEmpty || index < 0 || index >= tracks.length) {
      return Future.value();
    }
    _cancelFade();
    _strictMix = restored?.strictMix ?? strictMix;
    _accountMix = mixStore.forClient(client);
    _allowConnections = restored?.allowConnections ?? allowConnections;
    _clips = restored?.clips ?? clips;
    _linkHistory = restored?.linkHistory ?? const {};
    _transitions = restored?.transitions ?? transitions;
    final initialOrder = <int>[];
    if (shuffle) {
      index = _random.nextInt(tracks.length);
      initialOrder.addAll(Iterable<int>.generate(tracks.length));
      initialOrder.removeAt(index);
      initialOrder.shuffle();
      initialOrder.insert(0, index);
    }
    final watch = Stopwatch()..start();
    diagnostics.record(
      stage: PlaybackStage.player,
      outcome: PlaybackOutcome.started,
      sourceId: tracks[index].source?.sourceId,
      recording: tracks[index].source == null
          ? null
          : diagnostics.recording(
              tracks[index].source!.sourceId,
              tracks[index].source!.trackId,
            ),
    );
    _abandonLoad();
    _cancelReconnect(resetBudget: !automaticRecovery);
    _healthyPlaybackSince = null;
    final revision = ++_revision;
    _verificationRecoveryRevision = verificationRecovery ? revision : null;
    _queueClient = client;
    _retrySnapshot =
        restored ??
        PlaybackSnapshot(
          strictMix: _strictMix,
          allowConnections: _allowConnections,
          clips: _clips,
          transitions: _transitions,
          tracks: List.unmodifiable(tracks),
          coverArtIds: List.unmodifiable(
            tracks.map((track) => track.coverArt ?? coverArtId),
          ),
          index: index,
          position: Duration.zero,
          shuffleOrder: initialOrder,
          repeat: _player.loopMode.name,
          speed: _player.speed,
        );
    if (!preserveSleepTimer) cancelSleepTimer();
    _requestedArtwork.clear();
    _clearListening();
    _loading = true;
    _loadingRecovery = automaticRecovery || verificationRecovery;
    _queueCovers = _retrySnapshot!.coverArtIds;
    final items = tracks.indexed
        .map((entry) => _mediaItem(entry.$2, _queueCovers[entry.$1]))
        .toList();
    queue.add(items);
    mediaItem.add(items[index]);
    _selectSongSettings(SongPlaybackStore.keyFor(client, tracks[index]));
    _playWhenReady = autoplay;
    _checkpointState = null;
    error.value = null;
    _publishState();
    _pending = _pending.then((_) async {
      if (revision != _revision) return;
      _loading = true;
      try {
        if (_needsPlaybackReset) {
          // Reloading items can retain a failed AVPlayer/decoder. Stop releases
          // the native instance; the next load reactivates it with our saved
          // queue, position, rate, repeat, shuffle and volume.
          _resettingPlayback = true;
          try {
            await _player.stop();
            await _resetSourcePlayback();
            _needsPlaybackReset = false;
          } finally {
            _resettingPlayback = false;
          }
        } else {
          await _player.pause();
        }
        if (revision != _revision) return;
        // Read the selected song's choice before loading/playing, independently
        // of older controls that may be waiting on a failed native load.
        final value = songPlaybackStore.get(
          SongPlaybackStore.keyFor(client, tracks[index]),
        );
        if (!await _restoreSongSettings(
          value,
          () => !_disposed && revision == _revision,
        )) {
          return;
        }
        if (revision != _revision) return;
        await _player.setShuffleModeEnabled(false);
        if (revision != _revision) return;
        if (_strictMix && _player.loopMode == LoopMode.one) {
          await _player.setLoopMode(LoopMode.off);
          if (revision != _revision) return;
        }
        _restoredOrder = _RestoredShuffleOrder(
          restored?.shuffleOrder ?? initialOrder,
        );
        final loadFailure = Completer<Duration?>();
        _loadFailure = loadFailure;
        final loadTimeout =
            tracks[index].source != null && (restored == null || autoplay)
            ? Timer(sourceLoadTimeout, () {
                if (!loadFailure.isCompleted) {
                  loadFailure.completeError(
                    TimeoutException('Source load timed out'),
                  );
                }
              })
            : null;
        try {
          await Future.any<Duration?>([
            loadFailure.future,
            Future<Duration?>.sync(
              () => _player.setAudioSources(
                tracks.indexed
                    .map(
                      (entry) => _audioSource(
                        client,
                        entry.$2,
                        items[entry.$1],
                        _clips[entry.$1],
                        deferUnavailable: entry.$1 != index,
                      ),
                    )
                    .toList(),
                initialIndex: index,
                initialPosition: restored?.safePosition ?? Duration.zero,
                // Show a restored queue immediately without fetching audio until Play.
                preload: restored == null || autoplay,
                shuffleOrder: _restoredOrder,
              ),
            ),
          ]);
        } finally {
          loadTimeout?.cancel();
          if (identical(_loadFailure, loadFailure)) _loadFailure = null;
        }
        if (revision != _revision) return;
        if (restored != null) {
          // With preload:false, just_audio defers initial seek values until
          // activation. Seek its idle player too so the paused UI and next
          // checkpoint use the saved song/position before the user presses Play.
          if (!autoplay) {
            await _player.seek(restored.safePosition, index: index);
            if (revision != _revision) return;
          }
          await _player.setLoopMode(
            _strictMix && restored.repeat == 'one'
                ? LoopMode.off
                : LoopMode.values.byName(restored.repeat),
          );
          if (revision != _revision) return;
          await _player.setShuffleModeEnabled(restored.shuffleOrder.isNotEmpty);
          if (revision != _revision) return;
        }
        if (shuffle) {
          await _player.setShuffleModeEnabled(true);
          if (revision != _revision) return;
        }
        // A late command from the previous song can settle during this load.
        // Reconcile once more before allowing audio to start.
        if (!await _restoreSongSettings(
          value,
          () => !_disposed && revision == _revision,
        )) {
          return;
        }
        _loading = false;
        _listeningClient = client;
        _listeningTracks = List.unmodifiable(tracks);
        _retrySnapshot = null;
        // The resolver can finish while the native queue is still loading and
        // trackAt is not yet available. Reconcile its cached facts now as well
        // as on later resolver notifications.
        if (tracks.any((track) => track.source != null)) {
          _publishSourceInfo();
        } else {
          _publishItem();
        }
        _publishState();
        _scheduleCheckpoint();
        diagnostics.record(
          stage: PlaybackStage.player,
          outcome: PlaybackOutcome.ready,
          sourceId: _playbackSource(tracks[index]),
          recording: tracks[index].source == null
              ? null
              : diagnostics.recording(
                  tracks[index].source!.sourceId,
                  tracks[index].source!.trackId,
                ),
          elapsedMs: watch.elapsedMilliseconds,
        );
        if (_playWhenReady) {
          unawaited(_play(automaticRecovery: automaticRecovery));
        }
      } on Object catch (failure) {
        if (revision == _revision) {
          _loading = false;
          _reportFailure(failure);
          if (failure is TimeoutException && tracks[index].source != null) {
            // A native load can remain pending without emitting an error. End
            // this attempt so Play/new selections can reach stop and reset.
            _cancelReconnect();
            error.value =
                '${musicSourceName(tracks[index].source!.sourceId)} took too long to start playing. Press Play to retry or choose another source.';
            _publishState();
          }
          if (failure is SourceException) {
            _cancelReconnect();
            error.value = failure.message;
            _publishState();
          }
        }
      } finally {
        if (revision == _revision) _loadingRecovery = false;
      }
    });
    return _pending;
  }

  MediaItem _mediaItem(Track track, String? cover) => MediaItem(
    id: track.id,
    title: track.title,
    artist: track.artist,
    album: track.album,
    duration: track.duration,
    extras: {
      'coverArtId': ?cover,
      'starred': track.starred,
      'audioDetails': _audioDetails(track),
      'sourceArtwork': ?track.source?.artwork?.toString(),
      'sourceId': ?track.source?.sourceId,
      'playbackSourceId': _playbackSource(track),
      'external': track.source != null,
    },
  );

  IndexedAudioSource _audioSource(
    NavidromeClient client,
    Track track,
    MediaItem item,
    (int, int?)? clip, {
    bool deferUnavailable = false,
  }) {
    final Uri uri;
    try {
      uri = track.source == null
          ? client.streamUri(track.id)
          : _sourceStreamUri(track.source!);
    } on SourceException catch (failure) {
      if (!deferUnavailable) rethrow;
      // Keep this occurrence in the native queue. A disabled provider must
      // only fail when the player actually requests that recording.
      return _UnavailableRecording(failure, tag: item);
    }
    final source = AudioSource.uri(uri, tag: item);
    if (clip == null) return source;
    return ClippingAudioSource(
      child: source,
      tag: item,
      start: Duration(milliseconds: clip.$1),
      end: clip.$2 == null ? null : Duration(milliseconds: clip.$2!),
    );
  }

  void _checkConnections() {
    final index = _player.currentIndex;
    final client = _listeningClient;
    final links = _accountMix?.links;
    if (_disposed ||
        _loading ||
        _insertingLinks ||
        _seeking ||
        _strictMix ||
        !_allowConnections ||
        error.value != null ||
        !_player.playing ||
        _player.processingState != ProcessingState.ready ||
        links == null ||
        links.isEmpty ||
        client == null ||
        index == null) {
      return;
    }
    final source = trackAt(index);
    if (source == null) return;
    final key = mixTrackId(source);
    final connections = links[key];
    if (connections == null || connections.isEmpty) return;
    final ancestors = _linkHistory[index] ?? const <String>[];
    if (ancestors.contains(key)) return;
    final chain = [...ancestors, key];
    _linkHistory = {..._linkHistory, index: chain};
    final chosen = [
      for (final link in connections)
        if (!chain.contains(mixTrackId(link.target)) &&
            _random.nextInt(100) < link.percent)
          link,
    ];
    final targets = [for (final link in chosen) link.target];
    // The first chosen song plays next, so its Song Transition cue applies.
    final saved = chosen.isEmpty ? null : chosen.first.cue;
    final cue = saved != null && saved.fits(source, chosen.first.target)
        ? saved
        : null;
    final entry = cue != null && cue.entryMs > 0 ? cue.entryMs : null;
    final ownClip = _clips[index];
    final exitMs = cue?.exitMs;
    final exit =
        exitMs != null && exitMs > (ownClip?.$1 ?? 0) && ownClip?.$2 == null
        ? exitMs
        : null;
    final fade = cue?.fadeMs ?? 0;
    if (targets.length + _listeningTracks.length > 100000) return;
    if (targets.isEmpty) {
      _scheduleCheckpoint();
      return;
    }
    final revision = _revision;
    // Native errors can arrive on the stream before the insert future settles.
    // Keep the original traversal and the already-evaluated source occurrence.
    _retrySnapshot = _snapshot();
    _insertingLinks = true;
    _pending = _pending.then((_) async {
      try {
        if (revision != _revision || _disposed || error.value != null) return;
        final items = [for (final t in targets) _mediaItem(t, t.coverArt)];
        _restoredOrder?.insertAfter = index;
        await _player.insertAudioSources(index + 1, [
          for (final (i, t) in targets.indexed)
            _audioSource(
              client,
              t,
              items[i],
              i == 0 && entry != null ? (entry, null) : null,
              deferUnavailable: true,
            ),
        ]);
        if (revision != _revision || _disposed || error.value != null) return;
        _requestedArtwork.removeWhere((i) => i > index);
        _linkHistory = {
          for (final e in _linkHistory.entries)
            (e.key > index ? e.key + targets.length : e.key): e.value,
          for (var i = 0; i < targets.length; i++) index + 1 + i: chain,
        };
        int shift(int i) => i > index ? i + targets.length : i;
        _clips = {
          for (final e in _clips.entries) shift(e.key): e.value,
          if (entry != null) index + 1: (entry, null),
        };
        _transitions = {
          for (final e in _transitions.entries)
            if (e.key != index) shift(e.key): e.value,
          if (exit != null || fade > 0) index: (exit, fade),
        };
        _listeningTracks = List.of(_listeningTracks)
          ..insertAll(index + 1, targets);
        _queueCovers = List.of(_queueCovers)
          ..insertAll(index + 1, targets.map((t) => t.coverArt));
        queue.add(List.of(queue.value)..insertAll(index + 1, items));
        _retrySnapshot = null;
      } on Object catch (failure) {
        if (revision == _revision) {
          _insertingLinks = false;
          _reportFailure(failure);
        }
      } finally {
        _insertingLinks = false;
        _restoredOrder?.insertAfter = null;
        if (revision == _revision && !_disposed) {
          _publishState();
          _scheduleCheckpoint();
        }
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Song Transitions.
  //
  // The main player owns the queue, the system session and listen credit.
  // During an overlap the incoming song (from its entry cue) plays on a second
  // native player while the outgoing song fades out on the main player. When
  // the outgoing song reaches its exit the main player moves to the incoming
  // row at the overlap player's position and the overlap player stops. Any
  // failure, skip, seek out of the window, edit or reload falls back to the
  // existing hard cut at the cue points.

  static const _transitionTick = Duration(milliseconds: 40);

  void _quiet(Future<void> future) =>
      unawaited(future.then((_) {}, onError: (Object _) {}));

  void _syncTransitionTimer() {
    final wanted =
        !_disposed &&
        (_transitions.isNotEmpty || _fadeStage != _FadeStage.idle);
    if (wanted) {
      _transitionTimer ??= Timer.periodic(
        _transitionTick,
        (_) => _checkTransition(),
      );
    } else {
      _transitionTimer?.cancel();
      _transitionTimer = null;
    }
  }

  int _segmentLength(int index) {
    final clip = _clips[index];
    final total = _listeningTracks[index].duration.inMilliseconds;
    return (clip?.$2 ?? total) - (clip?.$1 ?? 0);
  }

  /// The outgoing row's end in the player's timeline, whether the service must
  /// advance there itself (an exit cue that is not built into the clip), and
  /// the usable overlap length.
  (Duration, bool, Duration)? _transitionPlan(int index) {
    final transition = _transitions[index];
    if (transition == null ||
        index + 1 >= _listeningTracks.length ||
        _player.nextIndex != index + 1) {
      return null;
    }
    final duration = _player.duration;
    if (duration == null || duration <= Duration.zero) return null;
    var end = duration;
    var enforce = false;
    if (transition.$1 case final exit?) {
      final relative = Duration(milliseconds: exit - (_clips[index]?.$1 ?? 0));
      if (relative > Duration.zero && relative < duration) {
        end = relative;
        enforce = true;
      }
    }
    // Never overlap more than half of either song's audible segment.
    final limit = min(end.inMilliseconds, _segmentLength(index + 1)) ~/ 2;
    var fade = Duration(milliseconds: min(transition.$2, limit));
    if (fade < const Duration(milliseconds: 500)) fade = Duration.zero;
    return (end, enforce, fade);
  }

  /// Overlaps play Navidrome library streams only. Other sources resolve
  /// through a single provider session, so they keep the cue-point hard cut.
  bool _canOverlap(int incoming) =>
      _overlapFactory != null && _listeningTracks[incoming].source == null;

  void _checkTransition() {
    // A pending seek can still report the old position or already the new row.
    if (_disposed || _seeking || _fadeStage == _FadeStage.handoff) return;
    final index = _player.currentIndex;
    final fading = _fadeIndex;
    if (_fadeStage == _FadeStage.playing &&
        fading != null &&
        index == fading + 1 &&
        !_loading &&
        error.value == null) {
      // The main player reached the outgoing song's end by itself.
      unawaited(_handoff(index!));
      return;
    }
    if (_fadeStage != _FadeStage.idle && index != fading) _cancelFade();
    if (_loading ||
        _insertingLinks ||
        error.value != null ||
        index == null ||
        index >= _listeningTracks.length) {
      if (error.value != null || _loading) _cancelFade();
      _lastTransitionPosition = null;
      return;
    }
    final position = _player.position;
    final previous = index == _lastTransitionIndex
        ? _lastTransitionPosition
        : null;
    _lastTransitionIndex = index;
    _lastTransitionPosition = position;
    final plan = _transitionPlan(index);
    if (plan == null) {
      _cancelFade();
      return;
    }
    final (end, enforce, fade) = plan;
    final remaining = end - position;
    _syncOverlapPlaying();
    if (fade > Duration.zero && _canOverlap(index + 1)) {
      switch (_fadeStage) {
        case _FadeStage.idle
            when remaining > Duration.zero &&
                remaining <= fade + const Duration(seconds: 12):
          _prepareOverlap(index);
        case _FadeStage.ready
            when _player.playing &&
                remaining <= fade &&
                remaining > const Duration(milliseconds: 300):
          _startOverlap();
        case _FadeStage.playing:
          if (remaining > fade + const Duration(milliseconds: 750)) {
            _cancelFade(); // Seeked back out of the overlap.
          } else {
            _applyFade(1 - remaining.inMilliseconds / fade.inMilliseconds);
          }
        default:
          break;
      }
    }
    // Only a crossing advances: seeking past an exit leaves the song playing.
    if (enforce &&
        _player.playing &&
        previous != null &&
        previous < end &&
        position >= end) {
      if (_fadeStage == _FadeStage.playing) {
        unawaited(_handoff(index + 1, advance: true));
      } else {
        _cancelFade();
        unawaited(
          _seekCommand(() => _player.seek(Duration.zero, index: index + 1)),
        );
      }
    }
  }

  void _prepareOverlap(int index) {
    final client = _listeningClient;
    final incoming = index + 1;
    if (client == null || incoming >= queue.value.length) return;
    final epoch = ++_fadeEpoch;
    _fadeIndex = index;
    _fadeStage = _FadeStage.loading;
    bool current() => epoch == _fadeEpoch && _fadeStage == _FadeStage.loading;
    unawaited(() async {
      try {
        final overlap = _overlap ?? _createOverlap();
        final source = _audioSource(
          client,
          _listeningTracks[incoming],
          queue.value[incoming],
          _clips[incoming],
        );
        final settings = _incomingSettings(incoming)!;
        await overlap.setVolume(0);
        if (!current()) return;
        await _applyOverlapSettings(overlap, settings, current);
        if (!current()) return;
        await overlap.setAudioSource(source);
        if (current()) _fadeStage = _FadeStage.ready;
      } on Object {
        if (epoch == _fadeEpoch) _failOverlap();
      }
    }());
  }

  AudioPlayer _createOverlap() {
    final overlap = _overlap = _overlapFactory!();
    _subscriptions.add(overlap.errorStream.listen((_) => _failOverlap()));
    return overlap;
  }

  SongPlaybackSettings? _incomingSettings(int incoming) {
    final client = _listeningClient;
    final track = trackAt(incoming);
    if (client == null || track == null) return null;
    return songPlaybackStore.get(SongPlaybackStore.keyFor(client, track));
  }

  Future<void> _applyOverlapSettings(
    AudioPlayer overlap,
    SongPlaybackSettings value,
    bool Function() current,
  ) async {
    if (overlap.supportsPitchControl &&
        overlap.preservesPitch != value.keepPitch) {
      await overlap.setPreservesPitch(value.keepPitch);
    }
    if (current() && overlap.speed != value.speed) {
      await overlap.setSpeed(value.speed);
    }
  }

  void _startOverlap() {
    final overlap = _overlap;
    final fading = _fadeIndex;
    if (overlap == null || fading == null || _pauseDepth > 0) return;
    final epoch = _fadeEpoch;
    _fadeStage = _FadeStage.playing;
    _mainAttenuated = true;
    // The saved choice can change after preparation (a repeated song).
    final settings = _incomingSettings(fading + 1);
    if (settings != null) {
      unawaited(
        _applyOverlapSettings(
          overlap,
          settings,
          () => epoch == _fadeEpoch,
        ).then(
          (_) {},
          onError: (Object _) {
            if (epoch == _fadeEpoch) _failOverlap();
          },
        ),
      );
    }
    _playOverlap(overlap);
  }

  void _playOverlap(AudioPlayer overlap) {
    final epoch = _fadeEpoch;
    unawaited(
      overlap.play().then(
        (_) {},
        onError: (Object _) {
          if (epoch == _fadeEpoch) _failOverlap();
        },
      ),
    );
  }

  /// Gives up on this occurrence's overlap, keeping the hard cut. The stage
  /// stays unavailable until the row changes or the user seeks, so a broken
  /// helper is not retried on every tick.
  void _failOverlap() {
    if (_fadeStage == _FadeStage.idle || _fadeStage == _FadeStage.unavailable) {
      return;
    }
    final handingOff = _fadeStage == _FadeStage.handoff;
    final index = _fadeIndex;
    _cancelFade();
    if (!handingOff) {
      _fadeStage = _FadeStage.unavailable;
      _fadeIndex = index;
    }
  }

  /// Immediately quiets the helper when the main player is paused or
  /// interrupted. A handoff in progress is abandoned to the main player.
  void _silenceOverlap() {
    if (_fadeStage == _FadeStage.handoff) {
      _cancelFade();
      return;
    }
    final overlap = _overlap;
    if (_fadeStage == _FadeStage.playing &&
        overlap != null &&
        overlap.playing) {
      _quiet(overlap.pause());
    }
  }

  /// Equal-power curve so the overlap keeps a steady perceived loudness.
  void _applyFade(double progress) {
    final overlap = _overlap;
    if (overlap == null) return;
    final p = progress.clamp(0.0, 1.0) * pi / 2;
    final level = preferences.volume;
    _quiet(_player.setVolume(level * cos(p)));
    _quiet(overlap.setVolume(level * sin(p)));
  }

  void _syncOverlapPlaying() {
    final overlap = _overlap;
    if (overlap == null || _fadeStage != _FadeStage.playing) return;
    if (!_player.playing || _pauseDepth > 0) {
      _silenceOverlap();
    } else if (!overlap.playing) {
      _playOverlap(overlap);
    }
  }

  Future<void> _handoff(int incoming, {bool advance = false}) async {
    final overlap = _overlap;
    if (overlap == null) return;
    final epoch = _fadeEpoch;
    _fadeStage = _FadeStage.handoff;
    try {
      // Not awaited: the seek must be issued before any user command can run,
      // so cancelling a handoff never leaves a stale seek still to be sent.
      _quiet(_player.setVolume(0));
      // The incoming song is already audible on the overlap player. Bring the
      // queue to the same point, allowing a little time for the seek.
      final limit = Duration(milliseconds: max(0, _segmentLength(incoming)));
      var target = overlap.position + const Duration(milliseconds: 150);
      if (target > limit) target = limit;
      await _seekCommand(
        () => _player.seek(target, index: advance ? incoming : null),
      );
      if (epoch != _fadeEpoch) return;
      await _player.playerStateStream
          .firstWhere((s) => s.processingState == ProcessingState.ready)
          .timeout(const Duration(seconds: 4));
      if (epoch != _fadeEpoch) return;
      // A short equal-power swap hides the small offset left by the seek.
      final level = preferences.volume;
      for (var step = 1; step <= 4; step++) {
        final p = step / 4 * pi / 2;
        _quiet(_player.setVolume(level * sin(p)));
        _quiet(overlap.setVolume(level * cos(p)));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (epoch != _fadeEpoch) return;
      }
    } on Object {
      // Fall through: restore the main player at full level.
    } finally {
      if (epoch == _fadeEpoch) _cancelFade();
    }
  }

  void _cancelFade() {
    final stage = _fadeStage;
    _fadeEpoch++;
    _fadeStage = _FadeStage.idle;
    _fadeIndex = null;
    final overlap = _overlap;
    if (stage != _FadeStage.idle && overlap != null) {
      _quiet(overlap.setVolume(0));
      _quiet(overlap.stop());
    }
    if (_mainAttenuated) {
      _mainAttenuated = false;
      if (!_disposed) _quiet(_player.setVolume(preferences.volume));
    }
  }

  void _publishItem() {
    if (_loading || _insertingLinks) return;
    _syncSongSettings();
    final failed = _failedQueue;
    if (failed != null) {
      if (failed.index < queue.value.length) {
        mediaItem.add(queue.value[failed.index]);
      }
      return;
    }
    final index = _player.currentIndex;
    if (index != null && index >= 0 && index < queue.value.length) {
      final item = queue.value[index];
      mediaItem.add(item.copyWith(duration: _player.duration ?? item.duration));
      _loadArtwork(index);
    }
    _syncListening();
    _checkConnections();
  }

  void _publishState() {
    // Interruptions pause the main player without going through pause().
    if (!_player.playing) _silenceOverlap();
    if (_insertingLinks) return;
    _syncTransitionTimer();
    _checkSleepTimer();
    _publishItem();
    _syncListening();
    final processing = error.value != null
        ? AudioProcessingState.error
        : _loading
        ? AudioProcessingState.loading
        : switch (_player.processingState) {
            ProcessingState.idle => AudioProcessingState.idle,
            ProcessingState.loading => AudioProcessingState.loading,
            ProcessingState.buffering => AudioProcessingState.buffering,
            ProcessingState.ready => AudioProcessingState.ready,
            ProcessingState.completed => AudioProcessingState.completed,
          };
    final playing =
        error.value == null &&
        (_loading ? _playWhenReady : _player.playing) &&
        processing != AudioProcessingState.completed;
    if (playing && processing == AudioProcessingState.ready) {
      _healthyPlaybackSince ??= _timerClock();
    } else {
      _healthyPlaybackSince = null;
    }
    final failed = _failedQueue;
    playbackState.add(
      PlaybackState(
        controls: [
          if (failed != null
              ? _adjacentFailedIndex(failed, -1) != null
              : !_loading && error.value == null && mediaItem.value != null)
            MediaControl.skipToPrevious,
          playing ? MediaControl.pause : MediaControl.play,
          if (failed != null
              ? _adjacentFailedIndex(failed, 1) != null
              : !_loading && error.value == null && _player.hasNext)
            MediaControl.skipToNext,
          MediaControl.stop,
        ],
        systemActions: const {MediaAction.seek},
        processingState: processing,
        playing: playing,
        updatePosition: _loading ? Duration.zero : _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: failed?.index ?? _player.currentIndex,
        shuffleMode:
            (failed?.shuffleOrder.isNotEmpty ?? _player.shuffleModeEnabled)
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        repeatMode: switch (failed?.repeat ?? _player.loopMode.name) {
          'one' => AudioServiceRepeatMode.one,
          'all' => AudioServiceRepeatMode.all,
          _ => AudioServiceRepeatMode.none,
        },
        errorCode: error.value == null ? null : 1,
        errorMessage: error.value,
      ),
    );
    final checkpointState =
        '${_player.currentIndex}:${_player.playing}:${_player.loopMode}:${_player.shuffleModeEnabled}:${_player.speed}';
    if (!_loading && checkpointState != _checkpointState) {
      _checkpointState = checkpointState;
      _scheduleCheckpoint();
    }
  }

  void _loadArtwork(int index) {
    final client = _listeningClient;
    final item = queue.value[index];
    final id = item.extras?['coverArtId'] as String?;
    final external = publicArtwork(item.extras?['sourceArtwork']);
    if (client == null ||
        (id == null && external == null) ||
        item.artUri != null ||
        !_requestedArtwork.add(index)) {
      return;
    }
    final revision = _revision;
    unawaited(() async {
      Uri? uri;
      try {
        uri = external == null
            ? await _artworkLoader(client, id!)
            : await _sourceArtwork.loadExternal(external);
      } on Object {
        return;
      }
      if (_disposed ||
          revision != _revision ||
          index >= queue.value.length ||
          queue.value[index].id != item.id ||
          uri == null ||
          uri.scheme != 'file') {
        return;
      }
      final items = List<MediaItem>.of(queue.value);
      items[index] = items[index].copyWith(artUri: uri);
      queue.add(items);
      if (_player.currentIndex == index) _publishItem();
    }());
  }

  void _clearListening() {
    _listeningGeneration++;
    _listenTimer?.cancel();
    _listenTimer = null;
    _listenTracker.clear();
    _listeningClient = null;
    _listeningTracks = const [];
    _listeningIndex = null;
    if (!_disposed) listeningNotice.value = null;
  }

  void _syncListening() {
    if (_disposed || _insertingLinks) return;
    final index = _player.currentIndex;
    if (!preferences.reportListens) {
      _listenTracker.clear();
      _listeningIndex = null;
    }
    if (_loading ||
        _listeningClient == null ||
        !preferences.reportListens ||
        index == null ||
        index < 0 ||
        index >= _listeningTracks.length) {
      _listenTimer?.cancel();
      _listenTimer = null;
      return;
    }
    if (_listeningIndex != index) {
      if (_listeningIndex case final int previous) {
        _listenTracker.update(
          active: false,
          duration: _listeningTracks[previous].duration,
        );
      }
      _listeningIndex = index;
      _listenTracker.begin(_listeningTracks[index].id, _listenDuration(index));
    }
    final active =
        !_seeking &&
        error.value == null &&
        _player.playing &&
        _player.processingState == ProcessingState.ready;
    _listenTracker.update(active: active, duration: _listenDuration(index));
    if (active && _listenTracker.pending) {
      _listenTimer ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => _syncListening(),
      );
    } else {
      _listenTimer?.cancel();
      _listenTimer = null;
    }
  }

  Duration _listenDuration(int index) => _clips.containsKey(index)
      ? _listeningTracks[index].duration
      : _player.duration ?? _listeningTracks[index].duration;

  void _submitListen(String trackId, DateTime startedAt) {
    final client = _listeningClient;
    final generation = _listeningGeneration;
    if (client == null || _disposed || !preferences.reportListens) return;
    // The tracker can finish the previous item during a native transition.
    // Look up its ID instead of using the player's already advanced index.
    final track = _listeningTracks.firstWhere((track) => track.id == trackId);
    client.recordLocalListen(track, startedAt);
    // Online IDs belong to their provider, never to Navidrome's scrobble API.
    if (track.source != null) return;
    unawaited(() async {
      try {
        await client.scrobble(trackId, startedAt);
      } on Object {
        if (!_disposed && generation == _listeningGeneration) {
          listeningNotice.value = 'A listen could not be confirmed. It was not retried to avoid counting it twice.';
        }
      }
    }());
  }

  Future<void> _seekCommand(Future<void> Function() command) async {
    final previousSongKey = _activeSongKey;
    _seekDepth++;
    // A jump is not a crossing of the exit cue.
    _lastTransitionPosition = null;
    _syncListening();
    try {
      await _command(command);
    } finally {
      _seekDepth--;
      _publishItem();
      if (canEditSongSettings && _activeSongKey != previousSongKey) {
        await _queueSongSettings();
      }
      _publishState();
      _scheduleCheckpoint();
    }
  }

  /// A user's seek or skip supersedes any prepared, fading or handoff work.
  Future<void> _userSeek(Future<void> Function() command) {
    _cancelFade();
    return _seekCommand(command);
  }

  void _abandonLoad() {
    final loading = _loadFailure;
    if (loading != null && !loading.isCompleted) {
      _needsPlaybackReset = true;
      loading.completeError(StateError('Playback load superseded'));
    }
  }

  void _reportFailure([Object? failure]) {
    if (_disposed || _resettingPlayback) return;
    _retrySnapshot ??= _snapshot();
    // A failed initial load has no listening tracks or native current index.
    // The intended queue still identifies the source whose resolver failed.
    final snapshot = _retrySnapshot;
    final failedTrack = snapshot == null
        ? trackAt(_player.currentIndex ?? -1)
        : snapshot.tracks[snapshot.index];
    // A queue can preload another provider while this track is playing. Read
    // only this recording's failure, never the last global provider message.
    final sourceFailure = failedTrack?.source == null
        ? null
        : _sourceFailure(failedTrack!.source!);
    final needsVerification = sourceFailure is ProviderVerificationRequired;
    final terminal =
        needsVerification ||
        sourceFailure?.retryable == false ||
        sourceFailure?.facts?.retryable == false;
    if (terminal && sourceFailure != null) {
      final report = (
        _revision,
        sourceFailure is ProviderVerificationRequired
            ? sourceFailure.providerId
            : sourceFailure,
      );
      if (_reportedTerminalFailure == report) return;
      _reportedTerminalFailure = report;
    }
    _cancelFade();
    _needsPlaybackReset = true;
    // Both the error stream and the load future can report the same failure.
    // Release any stuck native load so the next attempt can stop and reset it.
    final loadFailure = _loadFailure;
    if (loadFailure != null && !loadFailure.isCompleted) {
      loadFailure.completeError(StateError('Playback load failed'));
    }
    diagnostics.record(
      stage: PlaybackStage.player,
      outcome: PlaybackOutcome.failed,
      sourceId: failedTrack == null ? 'unknown' : _playbackSource(failedTrack),
      nativeCode: failure is PlayerException ? failure.code : null,
      privateError: failure?.toString(),
      facts: sourceFailure?.facts,
      recording: failedTrack?.source == null
          ? null
          : diagnostics.recording(
              failedTrack!.source!.sourceId,
              failedTrack.source!.trackId,
            ),
    );
    final sourceIssue = sourceFailure?.message;
    final wantedPlayback = _playWhenReady || _reconnectWanted;
    final now = _timerClock();
    if (_healthyPlaybackSince != null &&
        now.difference(_healthyPlaybackSince!) > const Duration(minutes: 1)) {
      _healthyReloads = 0;
    }
    // Slow failed resolutions are not healthy playback. Counting their elapsed
    // time used to renew the retry budget indefinitely for minute-long errors.
    _healthyPlaybackSince = null;
    _reconnectWanted =
        (_reconnectWanted || _playWhenReady) && canRetryPlayback && !terminal;
    if (terminal) _cancelReconnect(resetBudget: false);
    _playWhenReady = false;
    error.value =
        sourceIssue ??
        (_reconnectWanted
            ? 'Playback interrupted. Reconnecting automatically. Press Play to retry now.'
            : canRetryPlayback
            ? 'Playback failed. Press Play to retry or select another track.'
            : 'Playback failed. Select a track to start a new queue.');
    _scheduleReconnect();
    _publishState();
    if (needsVerification &&
        wantedPlayback &&
        snapshot != null &&
        _verificationRecoveryRevision != _revision) {
      unawaited(_verifyAndResume(snapshot, _reconnectEpoch));
    }
  }

  Future<void> _verifyAndResume(PlaybackSnapshot snapshot, int epoch) async {
    if (_sourceVerificationEpoch == epoch) return;
    _sourceVerificationEpoch = epoch;
    try {
      final verified = await _verifySource(
        snapshot.tracks[snapshot.index].source!,
      );
      // Pause, a different queue, an account change and disposal win over a
      // browser callback. Verification must never restart abandoned playback.
      if (_disposed || epoch != _reconnectEpoch) return;
      if (!verified) {
        error.value =
            'Verification was not completed. Press Play to try again.';
        _publishState();
        return;
      }
      final client = _queueClient;
      if (client == null || client.isClosed) return;
      await _loadQueue(
        client,
        snapshot.tracks,
        snapshot.index,
        restored: snapshot,
        preserveSleepTimer: true,
        verificationRecovery: true,
      );
    } on Object catch (failure) {
      if (!_disposed && epoch == _reconnectEpoch) {
        error.value = failure is SourceException
            ? failure.message
            : 'Verification could not finish. Press Play to try again.';
        _publishState();
      }
    } finally {
      if (_sourceVerificationEpoch == epoch) _sourceVerificationEpoch = null;
    }
  }

  /// An explicit selection may still be resolving while the previous queue
  /// has a scheduled or in-flight recovery. Keep healthy playback running.
  void cancelPendingRecovery({Future<void>? supersededLoad}) {
    // A widget leaving during its native handoff may only retire its own load.
    if (supersededLoad != null && !identical(supersededLoad, _pending)) return;
    _cancelReconnect();
    if (!_loading || (supersededLoad == null && !_loadingRecovery)) return;
    ++_revision;
    _abandonLoad();
    _loadingRecovery = false;
    _loading = false;
    _playWhenReady = false;
    _publishState();
  }

  void _cancelReconnect({bool resetBudget = true}) {
    _reconnectEpoch++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _probeEpoch = null;
    _reconnectWanted = false;
    if (resetBudget) {
      _reconnectAttempt = 0;
      _healthyReloads = 0;
      _healthyPlaybackSince = null;
    }
  }

  void _scheduleReconnect() {
    if (_disposed ||
        !_reconnectWanted ||
        _reconnectTimer != null ||
        _probeEpoch != null) {
      return;
    }
    final seconds = [2, 5, 10, 20, 30][_reconnectAttempt.clamp(0, 4)];
    _reconnectAttempt++;
    _reconnectTimer = Timer(Duration(seconds: seconds), retryConnectionNow);
  }

  /// A foreground return can retry immediately rather than waiting for a timer
  /// that iOS suspended. Play always remains available as a manual retry.
  void retryConnectionNow() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (_disposed || !_reconnectWanted || _probeEpoch != null) return;
    unawaited(_tryReconnect(_reconnectEpoch));
  }

  Future<void> _tryReconnect(int epoch) async {
    final client = _queueClient;
    final snapshot = _retrySnapshot;
    if (client == null || client.isClosed || snapshot == null) {
      _cancelReconnect();
      return;
    }
    _probeEpoch = epoch;
    var reachable = false;
    var rejected = false;
    String? sourceError;
    try {
      final external = snapshot.tracks[snapshot.index].source;
      if (external == null) {
        await client.ping();
      } else {
        _sourceStreamUri(external);
      }
      reachable = true;
    } on NavidromeException catch (failure) {
      rejected = failure.authenticationRejected;
    } on SourceException catch (failure) {
      sourceError = failure.message;
    } on Object {
      // Native/request details can contain authenticated URLs. Never expose them.
    } finally {
      if (_probeEpoch == epoch) _probeEpoch = null;
    }
    if (_disposed || epoch != _reconnectEpoch || !_reconnectWanted) return;
    if (sourceError != null) {
      _cancelReconnect();
      error.value = sourceError;
      _publishState();
      return;
    }
    if (rejected) {
      _cancelReconnect();
      error.value = 'Your server sign-in was rejected. Check your account in Home > Servers, then press Play to retry.';
      _publishState();
      return;
    }
    if (!reachable) {
      _healthyReloads = 0;
      _scheduleReconnect();
      return;
    }
    // A healthy server plus a repeatedly failing stream can mean a removed or
    // unsupported file. Do not endlessly reload the queue in that case.
    if (_healthyReloads >= 2) {
      _cancelReconnect();
      error.value = snapshot.tracks[snapshot.index].source != null
          ? '${error.value ?? 'This music source could not play the song.'} Automatic retries stopped. Press Play to retry or select another audio source.'
          : 'The server is reachable, but this song could not play. Press Play to retry or select another track.';
      _publishState();
      return;
    }
    _healthyReloads++;
    await _loadQueue(
      client,
      snapshot.tracks,
      snapshot.index,
      restored: snapshot,
      preserveSleepTimer: true,
      automaticRecovery: true,
    );
  }

  Future<void> _command(Future<void> Function() command) async {
    final revision = _revision;
    try {
      await command();
    } on Object catch (failure) {
      if (!_disposed && revision == _revision) _reportFailure(failure);
    }
  }

  @override
  Future<void> play() => _play();

  Future<void> _play({bool automaticRecovery = false}) async {
    if (_disposed) return;
    if (!automaticRecovery) _cancelReconnect();
    _playWhenReady = true;
    if (_loading) {
      _publishState();
      return;
    }
    if (mediaItem.value == null && !canRetryPlayback) return;
    if (error.value != null ||
        _player.processingState == ProcessingState.idle) {
      // Seeking the idle just_audio player updates its visible state but clears
      // its deferred initial seek. Native activation would then load index 0.
      // Capture the live paused state (including edits) and preload explicitly
      // before Play. Use the same serialization/revision guards as queue loads.
      final retrying = error.value != null;
      final snapshot = retrying ? _retrySnapshot ?? _snapshot() : _snapshot();
      final client = _queueClient;
      if (snapshot != null && client != null && !client.isClosed) {
        await _loadQueue(
          client,
          snapshot.tracks,
          snapshot.index,
          restored: snapshot,
          preserveSleepTimer: true,
          automaticRecovery: automaticRecovery,
        );
      }
      return;
    }
    await _command(() async {
      if (_player.processingState == ProcessingState.completed) {
        _listenTracker.clear();
        _listeningIndex = null;
        await _seekCommand(() => _player.seek(Duration.zero, index: 0));
      }
      // The play future completes only when playback ends or pauses.
      unawaited(_command(_player.play));
    });
  }

  @override
  Future<void> pause() async {
    _cancelReconnect();
    _playWhenReady = false;
    if (error.value != null) {
      error.value = 'Playback paused. Press Play to retry.';
    }
    _pauseDepth++;
    try {
      final paused = _command(_player.pause);
      _silenceOverlap();
      await paused;
    } finally {
      _pauseDepth--;
    }
    _publishState();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_loading) return;
    final i = _player.currentIndex;
    final clip = _clips[i];
    if (clip != null && i != null && i < _listeningTracks.length) {
      final duration =
          (clip.$2 ?? _listeningTracks[i].duration.inMilliseconds) - clip.$1;
      position = Duration(
        milliseconds: position.inMilliseconds.clamp(0, duration),
      );
    }
    await _userSeek(() => _player.seek(position));
  }

  int? _adjacentFailedIndex(PlaybackSnapshot saved, int direction) {
    final count = saved.tracks.length;
    if (count < 2) return null;
    final order = saved.shuffleOrder;
    final current = order.isEmpty ? saved.index : order.indexOf(saved.index);
    if (current < 0) return null;
    var next = current + direction;
    if (saved.repeat == 'all') next %= count;
    if (next < 0 || next >= count) return null;
    return order.isEmpty ? next : order[next];
  }

  @override
  Future<void> skipToNext() async {
    if (_player.hasNext) _cancelFade();
    if (_insertingLinks) {
      final revision = _revision;
      await _pending;
      if (revision != _revision) return;
    }
    final failed = _failedQueue;
    if (failed != null) {
      final index = _adjacentFailedIndex(failed, 1);
      if (index != null) await skipToQueueItem(index);
      return;
    }
    if (!_loading && error.value == null && _player.hasNext) {
      await _userSeek(_player.seekToNext);
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_insertingLinks) {
      final revision = _revision;
      await _pending;
      if (revision != _revision) return;
    }
    final failed = _failedQueue;
    if (failed != null) {
      final index = _adjacentFailedIndex(failed, -1);
      if (index != null) await skipToQueueItem(index);
      return;
    }
    if (_loading || mediaItem.value == null || error.value != null) return;
    await _userSeek(() async {
      final index = _player.currentIndex ?? 0;
      final previous =
          _player.position < const Duration(seconds: 3) && _player.hasPrevious;
      if (previous) {
        await _player.seekToPrevious();
      } else {
        await _player.seek(Duration.zero, index: index);
      }
      _publishItem();
      _publishState();
    });
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (_insertingLinks) {
      final revision = _revision;
      final length = queue.value.length;
      final current = _player.currentIndex;
      await _pending;
      if (revision != _revision) return;
      if (current != null && index > current) {
        index += queue.value.length - length;
      }
    }
    final saved = _failedQueue;
    if (saved != null) {
      if (index < 0 || index >= saved.tracks.length) return;
      await _loadQueue(
        _queueClient!,
        saved.tracks,
        index,
        restored: PlaybackSnapshot(
          tracks: saved.tracks,
          strictMix: saved.strictMix,
          allowConnections: saved.allowConnections,
          clips: saved.clips,
          linkHistory: saved.linkHistory,
          transitions: saved.transitions,
          coverArtIds: saved.coverArtIds,
          index: index,
          position: Duration.zero,
          shuffleOrder: saved.shuffleOrder,
          repeat: saved.repeat,
          speed: saved.speed,
        ),
        preserveSleepTimer: true,
      );
      return;
    }
    if (!_loading && index >= 0 && index < queue.value.length) {
      await _userSeek(() => _player.seek(Duration.zero, index: index));
    }
  }

  Future<void> moveUpcoming(int from, int to) => _editQueue(from, to);
  Future<void> removeUpcoming(int index) => _editQueue(index, null);

  Future<void> _editQueue(int from, int? to) {
    if (_strictMix || _insertingLinks || error.value != null) {
      return Future.value();
    }
    final upcoming = upcomingIndices;
    if (_loading ||
        !upcoming.contains(from) ||
        (to != null &&
            (!upcoming.contains(to) ||
                from == to ||
                _player.shuffleModeEnabled))) {
      return Future.value();
    }
    final revision = ++_revision;
    _cancelFade();
    _lastTransitionPosition = null;
    _requestedArtwork.clear();
    _syncListening();
    _playWhenReady = _player.playing;
    _loading = true;
    _publishState();
    _pending = _pending.then((_) async {
      if (revision != _revision) return;
      final items = List<MediaItem>.of(queue.value);
      final tracks = List<Track>.of(_listeningTracks);
      final covers = List<String?>.of(_queueCovers);
      final histories = List.generate(tracks.length, (i) => _linkHistory[i]);
      final rows = List.generate(tracks.length, (i) => i);
      _cancelFade();
      try {
        if (to == null) {
          await _player.removeAudioSourceAt(from);
          items.removeAt(from);
          tracks.removeAt(from);
          covers.removeAt(from);
          histories.removeAt(from);
          rows.removeAt(from);
        } else {
          await _player.moveAudioSource(from, to);
          items.insert(to, items.removeAt(from));
          tracks.insert(to, tracks.removeAt(from));
          covers.insert(to, covers.removeAt(from));
          histories.insert(to, histories.removeAt(from));
          rows.insert(to, rows.removeAt(from));
        }
        if (revision != _revision) return;
        _listeningTracks = tracks;
        _queueCovers = covers;
        _linkHistory = {
          for (final (i, history) in histories.indexed) i: ?history,
        };
        // Entry clips stay with their song. A transition survives only while
        // the same song still follows it.
        final clips = _clips, transitions = _transitions;
        _clips = {for (final (i, row) in rows.indexed) i: ?clips[row]};
        _transitions = {
          for (final (i, row) in rows.indexed)
            if (transitions[row] case final value?
                when i + 1 < rows.length && rows[i + 1] == row + 1)
              i: value,
        };
        // The current song has not changed; preserve its listen progress.
        _listeningIndex = _player.currentIndex;
        if (sleepTimer.value?.endOfTrack == true) {
          _sleepIndex = _player.currentIndex;
        }
        queue.add(items);
      } on Object {
        // A native edit may have partially applied. Clear rather than play a
        // queue whose native indexes no longer match our metadata.
        if (revision == _revision) {
          await _command(_player.stop);
          await _command(_player.clearAudioSources);
          if (revision != _revision) return;
          cancelSleepTimer();
          _clearListening();
          queue.add([]);
          mediaItem.add(null);
          _reportFailure();
        }
      } finally {
        if (revision == _revision) {
          _loading = false;
          _publishItem();
          _publishState();
          _scheduleCheckpoint();
        }
      }
    });
    return _pending;
  }

  @override
  Future<void> stop() => reset();

  Future<void> reset({bool clearSaved = true}) {
    _cancelFade();
    _abandonLoad();
    _selectSongSettings(null);
    _cancelReconnect();
    _retrySnapshot = null;
    _queueClient = null;
    final store = clearSaved ? _continuityStore : null;
    final epoch = _accountEpoch;
    if (store != null) {
      _saving = _saving.then((_) async {
        try {
          await store.clear();
          if (!_disposed && epoch == _accountEpoch) {
            continuityNotice.value = null;
          }
        } on Object {
          if (!_disposed && epoch == _accountEpoch) {
            continuityNotice.value = 'The queue was cleared here, but its saved copy could not be removed.';
          }
        }
      });
    }
    ++_revision;
    cancelSleepTimer();
    _requestedArtwork.clear();
    _clearListening();
    _playWhenReady = false;
    _pending = _pending.then((_) async {
      await _command(() async {
        await _player.stop();
        await _player.clearAudioSources();
      });
      _loading = false;
      queue.add([]);
      mediaItem.add(null);
      error.value = null;
      _publishState();
    });
    return Future.wait([_pending, _saving]);
  }

  Future<void> dispose() async {
    _cancelReconnect();
    final saving = savePlayback();
    _checkpointTimer?.cancel();
    _disposed = true;
    _sourcePlaybackInfo.removeListener(_publishSourceInfo);
    ++_revision; // A late native load must not autoplay while storage drains.
    await saving;
    _clearListening();
    preferences.removeListener(_syncListening);
    await _settingsPending;
    await preferences.flush();
    await reset(clearSaved: false);
    await songPlaybackStore.flush();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _transitionTimer?.cancel();
    _transitionTimer = null;
    _cancelFade();
    await _overlap?.dispose();
    _overlap = null;
    await _player.dispose();
    error.dispose();
    settingsError.dispose();
    listeningNotice.dispose();
    sleepTimer.dispose();
    continuityNotice.dispose();
    songPlaybackSettings.dispose();
    songPlaybackStore.dispose();
    preferences.dispose();
  }
}

enum _FadeStage { idle, loading, ready, playing, handoff, unavailable }

// just_audio exposes deferred byte-range requests through StreamAudioSource.
// ignore: experimental_member_use
class _UnavailableRecording extends StreamAudioSource {
  _UnavailableRecording(this.failure, {required super.tag});

  final SourceException failure;

  @override
  // ignore: experimental_member_use
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    throw failure;
  }
}

/// just_audio reshuffles during native loads. Keep the saved traversal through
/// those loads; only an explicit user shuffle generates a fresh order.
class _RestoredShuffleOrder extends DefaultShuffleOrder {
  _RestoredShuffleOrder(this.saved);
  final List<int> saved;
  bool _inserted = false;
  bool reshuffle = false;
  int? insertAfter;

  @override
  void insert(int index, int count) {
    if (insertAfter case final int current) {
      final position = indices.indexOf(current);
      if (position >= 0) {
        for (var i = 0; i < indices.length; i++) {
          if (indices[i] >= index) indices[i] += count;
        }
        indices.insertAll(position + 1, List.generate(count, (i) => index + i));
        return;
      }
    }
    if (!_inserted && index == 0 && count == saved.length) {
      indices.addAll(saved);
      _inserted = true;
    } else {
      super.insert(index, count);
    }
  }

  @override
  void shuffle({int? initialIndex}) {
    if (reshuffle || saved.isEmpty) super.shuffle(initialIndex: initialIndex);
  }
}
