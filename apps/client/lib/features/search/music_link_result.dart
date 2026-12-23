import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hyperstream_client/widgets/app_icon.dart';

import '../../models/library.dart';
import '../../services/external_provider.dart';
import '../../services/music_link.dart';
import '../../services/music_provider.dart';
import '../../services/music_sources.dart';
import '../../services/navidrome_client.dart';
import '../../services/playback_service.dart';
import '../../widgets/music_source_icon.dart';
import '../library/cover_art.dart';
import '../player/recording_choice_sheet.dart';
import '../settings/music_source_settings.dart';
import 'bandcamp_link_action.dart';
import 'source_import_action.dart';

/// Opens one pasted music link through its owning source. Loading, editing or
/// failing never touches playback; only Play replaces the queue.
class MusicLinkResult extends StatefulWidget {
  const MusicLinkResult({
    super.key,
    required this.link,
    required this.client,
    required this.playback,
    this.sources,
    this.sliver = false,
    this.refreshRevision = 0,
    this.delay = const Duration(milliseconds: 350),
    this.timeout = const Duration(seconds: 60),
  });
  final PastedLink link;
  final NavidromeClient client;
  final PlaybackService playback;
  final MusicSources? sources;

  /// Render as a sliver inside a CustomScrollView instead of a box.
  final bool sliver;

  /// Changes force an immediate reload (submit, pull to refresh).
  final int refreshRevision;

  /// Coalesces a link that is still being typed or edited.
  final Duration delay;
  final Duration timeout;

  @override
  State<MusicLinkResult> createState() => _MusicLinkResultState();
}

class _MusicLinkResultState extends State<MusicLinkResult> {
  late final MusicSources sources = widget.sources ?? MusicSources.instance;
  Timer? _timer;
  Completer<void>? _abort;
  int _revision = 0;
  bool _busy = true;

  /// The pending Play request; editing, reloading or leaving cancels it.
  int _playRequest = 0;
  Completer<void>? _playAbort;
  Future<void>? _nativeLoad;
  int? _startingIndex;
  String? _playError;
  Future<void> Function()? _chooseRecording;
  bool _showPlaySettings = false;
  bool _needsSource = false;
  bool _bandcampPublicPage = false;
  String? _error;
  Track? _track;
  SourceAlbum? _collection;
  List<Track> _tracks = const [];

  MusicLink? get _link =>
      widget.link is MusicLink ? widget.link as MusicLink : null;
  String get _providerName {
    final link = _link;
    if (link == null) return 'Online';
    return sources.extensions?.extensions
            .where((e) => e.id == link.providerId)
            .firstOrNull
            ?.name ??
        link.providerName;
  }

  @override
  void initState() {
    super.initState();
    sources.addListener(_sourcesChanged);
    if (widget.link case UnsupportedLink(:final message)) {
      _busy = false;
      _error = message;
    } else {
      _timer = Timer(widget.delay, _load);
    }
  }

  @override
  void didUpdateWidget(covariant MusicLinkResult oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refreshRevision != oldWidget.refreshRevision && _link != null) {
      _timer?.cancel();
      unawaited(_load());
    }
  }

  void _sourcesChanged() {
    final link = _link;
    if (link == null || _busy) return;
    final enabled = sources.onlineSources.any(
      (e) => e.id == sources.linkSource(link),
    );
    if ((_needsSource && enabled) || (_bandcampPublicPage && !enabled)) {
      unawaited(_load());
    }
  }

  void _cancel() {
    final abort = _abort;
    if (abort != null && !abort.isCompleted) abort.complete();
    _abort = null;
    _cancelPlay();
  }

  void _cancelPlay() {
    ++_playRequest;
    final load = _nativeLoad;
    _nativeLoad = null;
    if (load != null) {
      widget.playback.cancelPendingRecovery(supersededLoad: load);
    }
    final abort = _playAbort;
    if (abort != null && !abort.isCompleted) abort.complete();
    _playAbort = null;
    _startingIndex = null;
    _playError = null;
    _chooseRecording = null;
  }

  @override
  void dispose() {
    ++_revision;
    _timer?.cancel();
    _cancel();
    sources.removeListener(_sourcesChanged);
    super.dispose();
  }

  Future<void> _load() async {
    final link = _link;
    if (link == null || !mounted) return;
    _timer?.cancel();
    _cancel();
    final current = ++_revision;
    final abort = _abort = Completer<void>();
    bool isCurrent() => mounted && current == _revision && !abort.isCompleted;
    setState(() {
      _busy = true;
      _needsSource = false;
      _bandcampPublicPage = false;
      _error = null;
      _track = null;
      _collection = null;
      _tracks = const [];
    });
    MusicProvider? provider;
    try {
      await sources.restore();
      if (!isCurrent()) return;
      final sourceId = sources.linkSource(link);
      if (!sources.onlineSources.any((e) => e.id == sourceId)) {
        setState(() {
          _needsSource = true;
          _error = 'Enable $_providerName in Music sources to open this link.';
        });
        return;
      }
      if (link.providerId == 'bandcamp') {
        setState(() => _bandcampPublicPage = true);
        return;
      }
      final source = provider = sources.providerById(sourceId);
      Future<T> guarded<T>(Future<T> Function() request) {
        Future<T> attempt() => request().timeout(
          widget.timeout,
          onTimeout: () {
            if (!abort.isCompleted) abort.complete();
            throw TimeoutException('Link timed out');
          },
        );
        return sources.extensions == null
            ? attempt()
            : sources.extensions!.withVerification(
                attempt,
                isCurrent: isCurrent,
              );
      }

      // One provider request identifies the link and, for a collection,
      // returns its validated songs.
      final OpenedLink? opened = switch (source) {
        MornyeProvider() => await guarded(
          () => source.openLink(link, abort: abort.future),
        ),
        MonochromeProvider()
            when link.builtIn && link.kind == MusicLinkKind.album =>
          await guarded(
            () =>
                source.openRelease(link.id!, abort: abort.future, pasted: true),
          ),
        _ => null,
      };
      if (!isCurrent()) return;
      if (opened == null) {
        throw const SourceException(
          'This link can’t be opened from this source.',
          retryable: false,
        );
      }
      if (opened.track case final track?) {
        setState(() => _track = track);
        return;
      }
      final collection = opened.collection;
      final tracks = opened.tracks;
      if (collection == null || tracks.isEmpty) {
        throw const SourceException(
          'This link has no playable songs. It may be private or unavailable.',
        );
      }
      setState(() => _collection = collection);
      // Provider order and repeated entries are kept exactly as returned.
      setState(() => _tracks = List.unmodifiable(tracks));
    } on Object catch (failure) {
      if (mounted && current == _revision) {
        setState(() {
          _collection = _tracks.isEmpty ? null : _collection;
          _error = switch (failure) {
            SourceException(:final message) => message,
            TimeoutException() =>
              '$_providerName took too long to open this link. Try again.',
            _ =>
              '$_providerName couldn’t open this link. It may be private or unavailable.',
          };
        });
      }
    } finally {
      provider?.close();
      if (identical(_abort, abort)) _abort = null;
      if (!abort.isCompleted) abort.complete();
      if (mounted && current == _revision) setState(() => _busy = false);
    }
  }

  static bool _available(Track track) => track.source?.available != false;

  /// Known blockers are reported before the queue is touched.
  String? _playBlocker(List<Track> tracks) {
    final link = _link;
    if (link == null) return null;
    if (!sources.onlineSources.any((e) => e.id == sources.linkSource(link))) {
      return 'Enable $_providerName in Music sources to play this link.';
    }
    final extensions = sources.extensions;
    if (link.providerId == 'spotify-web' && extensions != null) {
      final audio = extensions.audioProvider;
      if (audio == null || !extensions.has(audio)) {
        return 'Choose an audio source in Music sources to play Spotify links.';
      }
    }
    return null;
  }

  Future<void> _play(List<Track> tracks, [int index = 0]) async {
    FocusScope.of(context).unfocus();
    if (index < 0 || index >= tracks.length || !_available(tracks[index])) {
      return;
    }
    final playable = tracks.where(_available).toList();
    final start = tracks.take(index).where(_available).length;
    _cancelPlay();
    final blocker = _playBlocker(playable);
    if (blocker != null) {
      setState(() {
        _playError = blocker;
        _showPlaySettings = true;
      });
      return;
    }
    widget.playback.cancelPendingRecovery();
    final request = _playRequest;
    final abort = _playAbort = Completer<void>();
    bool isCurrent() =>
        mounted && request == _playRequest && !abort.isCompleted;
    setState(() => _startingIndex = index);
    try {
      // Resolve the chosen song (including Spotify's audio match) before the
      // queue changes, so a failure leaves current playback untouched. The
      // resolved media stays cached for the player.
      final selected = playable[start].source!;
      Future<void> check() => sources
          .preflightPlayback(selected, abort.future)
          .timeout(widget.timeout);
      await (sources.extensions == null
          ? check()
          : sources.extensions!.withVerification(check, isCurrent: isCurrent));
      if (!isCurrent()) return;
      final load = widget.playback.playAlbum(widget.client, playable, start);
      _nativeLoad = load;
      await load;
    } on Object catch (failure) {
      if (!isCurrent()) return;
      _playError = switch (failure) {
        SourceException(:final message) => message,
        TimeoutException() =>
          '$_providerName took too long to start this song. Try again.',
        _ => 'Playback couldn’t start. Try again.',
      };
      _showPlaySettings =
          _link?.providerId == 'spotify-web' &&
          failure is! SpotifyMatchChoiceRequired;
      if (failure is SpotifyMatchChoiceRequired) {
        _chooseRecording = () async {
          final chosen = await chooseSpotifyRecording(context, failure);
          if (chosen == null || !mounted || request != _playRequest) return;
          try {
            await sources.extensions!.rememberSpotifyMatch(
              failure.track.trackId,
              chosen,
            );
          } on SourceException catch (error) {
            if (mounted && request == _playRequest) {
              setState(() => _playError = error.message);
            }
            return;
          }
          if (mounted && request == _playRequest) await _play(tracks, index);
        };
      }
      if (!abort.isCompleted) abort.complete();
    } finally {
      if (mounted && request == _playRequest) {
        _playAbort = null;
        _nativeLoad = null;
        setState(() => _startingIndex = null);
      }
    }
  }

  Future<void> _settings() => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('Music sources')),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: MusicSourceSettings(sources: sources),
        ),
      ),
    ),
  );

  bool get _isPlaylist {
    final collection = _collection;
    return _link?.kind == MusicLinkKind.playlist ||
        (collection != null &&
            (collection.id.startsWith('playlist:') ||
                collection.artist == 'Playlist'));
  }

  Widget _heading(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
    child: Row(
      children: [
        if (_link case final link?) ...[
          MusicSourceIcon(
            sourceId: sources.linkSource(link),
            name: _providerName,
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Text(
            _link == null ? 'Link' : '$_providerName link',
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    ),
  );

  Widget _identity(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final track = _track;
    final collection = _collection;
    final title = track?.title ?? collection!.title;
    final unavailable = _tracks.where((t) => !_available(t)).length;
    final details = track != null
        ? [
            track.artist,
            if (track.album.isNotEmpty) track.album,
            if (!_available(track)) 'Unavailable',
          ].join(' · ')
        : [
            _isPlaylist ? 'Playlist' : 'Album',
            if (collection!.artist != 'Playlist') collection.artist,
            if (_tracks.isNotEmpty)
              '${_tracks.length} ${_tracks.length == 1 ? 'song' : 'songs'}',
            if (unavailable > 0) '$unavailable unavailable',
          ].join(' · ');
    final playable = track != null
        ? _available(track)
        : _tracks.any(_available);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox.square(
            dimension: 104,
            child: CoverArt(
              client: widget.client,
              id: null,
              radius: 14,
              externalUri: track?.source?.artwork ?? collection?.artwork,
              sourceId: _link == null ? null : sources.linkSource(_link!),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  details,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('music-link-play'),
                      onPressed: !playable || _busy || _startingIndex != null
                          ? null
                          : track != null
                          ? () => _play([track])
                          // Start at the first playable occurrence; rows keep
                          // their own positions and repeats stay queued.
                          : () =>
                                _play(_tracks, _tracks.indexWhere(_available)),
                      icon: _startingIndex != null
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const AppIcon(Icons.play_arrow_rounded),
                      label: Text(
                        _startingIndex != null ? 'Starting…' : 'Play',
                      ),
                    ),
                    if (track != null || _tracks.isNotEmpty)
                      SourceDownloadButton(
                        client: widget.client,
                        tracks: track != null ? [track] : _tracks,
                      ),
                  ],
                ),
                if (!playable && !_busy) ...[
                  const SizedBox(height: 8),
                  Text(
                    track != null
                        ? '$_providerName can’t play this song.'
                        : '$_providerName can’t play any of these songs.',
                    style: text.bodySmall,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _song(BuildContext context, int index) {
    final song = _tracks[index];
    final available = _available(song);
    return ListTile(
      key: ValueKey('music-link-song-$index'),
      enabled: available,
      leading: SizedBox(
        width: 32,
        child: _startingIndex == index
            ? const Center(
                child: SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            : Text(
                '${index + 1}',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
      ),
      title: Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        available ? song.artist : '${song.artist} · Unavailable',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: available ? () => _play(_tracks, index) : null,
    );
  }

  List<Widget> _header(BuildContext context) => [
    _heading(context),
    if (_busy) ...[
      const LinearProgressIndicator(),
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
        child: Text(
          'Opening $_providerName link…',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ),
    ],
    if (_track != null || _collection != null) _identity(context),
    if (_bandcampPublicPage)
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            key: const ValueKey('bandcamp-public-link'),
            onPressed: () => openBandcampPage(context, _link!.uri),
            icon: const AppIcon(Icons.open_in_new_rounded),
            label: const Text('Open on Bandcamp'),
          ),
        ),
      ),
    if (_playError case final message?)
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(liveRegion: true, child: Text(message)),
            if (_chooseRecording != null)
              TextButton(
                onPressed: _chooseRecording,
                child: const Text('Choose recording'),
              ),
            if (_showPlaySettings)
              TextButton(
                onPressed: _settings,
                child: const Text('Music sources'),
              ),
          ],
        ),
      ),
    if (_error != null)
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_error!),
            if (_link != null)
              Wrap(
                spacing: 8,
                children: [
                  if (!_needsSource)
                    TextButton(
                      onPressed: _busy ? null : _load,
                      child: const Text('Retry'),
                    ),
                  TextButton(
                    onPressed: _settings,
                    child: const Text('Music sources'),
                  ),
                ],
              ),
          ],
        ),
      ),
    if (_tracks.isNotEmpty)
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
        child: Text(
          'Songs',
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
      ),
  ];

  @override
  Widget build(BuildContext context) => widget.sliver
      ? SliverMainAxisGroup(
          slivers: [
            SliverList.list(children: _header(context)),
            SliverList.builder(itemCount: _tracks.length, itemBuilder: _song),
          ],
        )
      : Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ..._header(context),
            for (var i = 0; i < _tracks.length; i++) _song(context, i),
          ],
        );
}
