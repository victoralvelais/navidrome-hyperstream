import 'dart:async';
import 'dart:io';

import '../models/source_reference.dart';
import 'external_provider.dart';
import 'external_sources.dart';
import 'music_provider.dart';
import 'playback_audio_probe.dart';
import 'playback_diagnostics.dart';

/// Lazy, range-preserving URLs for the native queue. Only the loopback listener
/// knows these per-launch tokens; resolved provider URLs never enter queue JSON.
class SourceStreamProxy {
  SourceStreamProxy(
    this.sources, {
    this.resolve,
    this.resolvePreflight,
    this.onMedia,
    this.probeAudio = PlaybackAudioProbe.read,
    HttpClient Function()? client,
  }) : _client = client ?? HttpClient.new;
  final HttpClient Function() _client;
  final Future<SourceStreamMedia> Function(SourceReference)? resolve;
  final Future<SourceStreamMedia> Function(SourceReference, Future<void>)?
  resolvePreflight;
  final MornyeSources sources;
  final void Function(SourceReference, SourcePlaybackInfo)? onMedia;
  final Future<SourcePlaybackInfo?> Function(File, String) probeAudio;
  HttpServer? _server;
  var _token = MornyeSources.nonce();
  final _selections = <String, String>{};
  final _tracks = <String, ({String selection, SourceReference track})>{};
  final _failures = <_MediaKey, SourceException>{};
  // Native clients can repeat a load with HEAD, GET or a new byte range.
  // Keep terminal results on that URL only, even when media entries are evicted.
  final _terminalFailures = <(_MediaKey, String?)>{};
  int _nextAttempt = 0;
  var _readyVersions = <_MediaKey, int>{};
  int _readySequence = 0;
  SourceException? failureFor(SourceReference track) =>
      _failures[_mediaKey(track.playbackSelectionKey)];
  var _media = <_MediaKey, Future<SourceStreamMedia>>{};
  var _cameraSelections =
      <
        String,
        ({
          _MediaKey key,
          Future<SourceStreamMedia> entry,
          SourceStreamMedia media,
        })
      >{};
  _StagedPlayback? _staged;
  // A later byte range must use the same recording and encoding, even if
  // our small media cache has since evicted this track's URL.
  var _pinned = <_MediaKey, ({MornyePlaybackSession session, bool prepared})>{};
  var _clients = <HttpClient>{};
  var _closed = Completer<void>();
  bool get started => _server != null;
  Future<void> start() async {
    if (_server != null) return;
    if (_closed.isCompleted) _closed = Completer<void>();
    _server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );
    _server!.listen((request) => unawaited(_serve(request)));
  }

  Uri uri(SourceReference track) {
    if (_server == null) {
      throw const SourceException(
        'Music playback is still starting. Try again.',
      );
    }
    // The loopback path uses an opaque ID per selection. Matching facts stay
    // in memory and repeat attempts do not need another registration.
    final selection = track.playbackSelectionKey;
    final id = _selections.putIfAbsent(selection, () {
      final id = _selections.length.toString();
      _tracks[id] = (selection: selection, track: _snapshot(track));
      return id;
    });
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server!.port,
      pathSegments: [_token, id],
      queryParameters: {'attempt': (++_nextAttempt).toString()},
    );
  }

  static SourceReference _snapshot(SourceReference track) =>
      track.alternates.isEmpty ? track : track.withAlternates(track.alternates);

  _MediaKey _mediaKey(String selection) =>
      (selection: selection, revision: sources.revision);

  // A new selection belongs to its caller until native playback consumes it.
  // In particular, stopping/resetting the previous player must not cancel it.
  Future<void> preflight(SourceReference track, Future<void> abort) async {
    _discardStaged();
    final reference = _snapshot(track);
    final selection = reference.playbackSelectionKey;
    final staged = _StagedPlayback(_mediaKey(selection));
    _staged = staged;
    staged.media = Future.sync(
      () =>
          resolvePreflight?.call(reference, staged.abort.future) ??
          _acquire(reference, staged.abort.future),
    );
    unawaited(
      abort.then((_) {
        if (identical(_staged, staged)) _discardStaged();
      }),
    );
    try {
      await Future.any<void>([
        staged.media.then<void>((_) {}),
        staged.abort.future.then<void>((_) {
          throw const SourceException('Playback cancelled.', retryable: false);
        }),
      ]);
      if (staged.id != _mediaKey(selection)) {
        throw const SourceException(
          'Your music sources changed. Try playing this song again.',
        );
      }
      staged.ready = true;
    } catch (_) {
      if (identical(_staged, staged)) _discardStaged();
      rethrow;
    }
  }

  void _discardStaged() {
    final staged = _staged;
    if (staged == null) return;
    _staged = null;
    staged.abort.complete();
    unawaited(_disposeMedia(staged.media));
  }

  static Future<void> _disposeMedia(Future<SourceStreamMedia> media) async {
    try {
      await (await media).file?.dispose();
    } on Object {
      // Cancelled resolutions and files already released by the player.
    }
  }

  Future<SourceStreamMedia> _resolve(
    _MediaKey id,
    SourceReference track,
    Map<_MediaKey, Future<SourceStreamMedia>> cache,
    Future<void> abort, {
    bool refresh = false,
  }) async {
    if (refresh) {
      final old = cache.remove(id);
      if (old != null) {
        try {
          await (await old).file?.dispose();
        } on Object {
          /* In use by an older request. */
        }
      }
    }
    if (!identical(cache, _media)) {
      throw const SourceException('Playback cancelled.', retryable: false);
    }
    final staged = _staged;
    if (!refresh && staged != null && staged.ready && staged.id == id) {
      _staged = null;
      _pinned.remove(id);
      final previous = cache[id];
      if (previous != null) unawaited(_disposeMedia(previous));
      cache[id] = staged.media;
      // File preparation on a later transport failure uses the same signal.
      unawaited(abort.then((_) => staged.abort.complete()));
      return staged.media;
    }
    final existing = cache[id];
    if (existing != null) return existing;
    final winner = _pinned[id];
    final pending = winner == null
        ? Future.microtask(() => _acquire(track, abort))
        : _renewMedia(winner.session, prepared: winner.prepared);
    cache[id] = pending;
    try {
      return await pending;
    } on Object {
      if (identical(cache[id], pending)) cache.remove(id);
      rethrow;
    }
  }

  Future<SourceStreamMedia> _acquire(
    SourceReference track,
    Future<void> abort,
  ) async {
    if (resolve != null) return await resolve!(track);
    final session = MornyeAcquisition(
      sources,
      probeAudio: probeAudio,
    ).playback(track, abort);
    return _nextMedia(session);
  }

  Future<SourceStreamMedia> _nextMedia(
    MornyePlaybackSession session, {
    SourceException? previousFailure,
    Duration? timeRemaining,
  }) => session.next<SourceStreamMedia>(
    (result, prepare, _) => _sourceMedia(session, result, prepare),
    previousFailure: previousFailure,
    timeRemaining: timeRemaining,
  );

  Future<SourceStreamMedia> _renewMedia(
    MornyePlaybackSession session, {
    required bool prepared,
  }) => session.refresh<SourceStreamMedia>((result, prepare, _) async {
    final media = prepared
        ? SourceStreamMedia(file: await prepare(), session: session)
        : await _sourceMedia(session, result, prepare);
    media.audioStarted = true;
    return media;
  });

  Future<SourceStreamMedia> _sourceMedia(
    MornyePlaybackSession session,
    Map<String, dynamic> result,
    Future<PreparedSourceAudio> Function() prepare,
  ) async {
    if (result['prepare'] == true) {
      return SourceStreamMedia(file: await prepare(), session: session);
    }
    final uri = Uri.tryParse(result['url'] as String? ?? '');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        InternetAddress.tryParse(uri.host) != null ||
        uri.host == 'localhost') {
      throw const SourceException('This source did not return a valid stream.');
    }
    final reportedRate = result['bitrate_kbps'];
    return SourceStreamMedia(
      uri: uri,
      session: session,
      sourceId: result['sourceId'] as String?,
      format: result['format'] as String?,
      bitRate:
          reportedRate is num &&
              reportedRate.isFinite &&
              reportedRate >= 1 &&
              reportedRate <= 10000
          ? reportedRate.round()
          : null,
      headers: result['headers'] is Map
          ? Map<String, dynamic>.from(result['headers'] as Map)
          : const {},
      prepare: result['prepareOnFailure'] == true ? prepare : null,
    );
  }

  Future<void> _serve(HttpRequest request) async {
    // Old requests keep their own cache/cancellation generation. A late failure
    // must never remove a replacement stream or overwrite its error state.
    final closed = _closed;
    final cache = _media;
    final selections = _cameraSelections;
    final pins = _pinned;
    final clients = _clients;
    var client = _client()..connectionTimeout = const Duration(seconds: 30);
    clients.add(client);
    _MediaKey? id;
    String? attempt;
    SourceException? upstreamFailure;
    SourceStreamMedia? usedMedia;
    SourceReference? activeTrack;
    final readyVersions = _readyVersions;
    int? readyVersionAtStart;
    final watch = Stopwatch()..start();
    var stage = PlaybackStage.resolve;
    var servingAudio = false;
    final purpose = request.headers['x-hyperstream-camera-source'];
    final camera = purpose?.singleOrNull == '1';
    bool currentFailure() {
      final key = id;
      return !camera &&
          !closed.isCompleted &&
          !servingAudio &&
          (key == null ||
              (key.revision == sources.revision &&
                  readyVersions[key] == readyVersionAtStart));
    }

    void recordSelection(Future<SourceStreamMedia>? entry) {
      final media = usedMedia;
      final key = id;
      if (!closed.isCompleted &&
          key != null &&
          media != null &&
          entry != null &&
          identical(cache[key], entry)) {
        selections[key.selection] = (key: key, entry: entry, media: media);
      }
    }

    void ready() {
      servingAudio = true;
      if (!closed.isCompleted) {
        sources.issue.value = null;
        final track = activeTrack;
        final media = usedMedia;
        if (track != null && media != null) {
          final session = media.session;
          final mediaId = id;
          if (mediaId != null &&
              request.method == 'GET' &&
              request.response.statusCode != 416 &&
              session != null &&
              session.canFallback) {
            media.audioStarted = true;
            pins[mediaId] = (session: session, prepared: media.file != null);
          }
          if (mediaId != null) {
            if (mediaId.revision == sources.revision) _failures.remove(mediaId);
            readyVersions[mediaId] = ++_readySequence;
          }
          final sourceId =
              media.file?.sourceId ?? media.sourceId ?? track.sourceId;
          onMedia?.call(
            track,
            media.info ??
                SourcePlaybackInfo(
                  sourceId: sourceId,
                  format: media.file?.file.path.split('.').last ?? media.format,
                  bitRate: media.bitRate,
                ),
          );
          if (media.file != null &&
              media.info == null &&
              media.probing == null &&
              onMedia != null) {
            final entry = cache[id];
            media.probing = () async {
              try {
                final info = await probeAudio(media.file!.file, sourceId);
                if (!closed.isCompleted && identical(cache[id], entry)) {
                  sources.diagnostics.record(
                    stage: PlaybackStage.mediaProbe,
                    outcome: info == null
                        ? PlaybackOutcome.failed
                        : PlaybackOutcome.ready,
                    sourceId: sourceId,
                  );
                  if (info != null) {
                    media.info = info;
                    onMedia?.call(track, info);
                  }
                }
              } on Object {
                // Optional quality metadata must never break audio playback.
              }
            }();
          }
        }
      }
    }

    try {
      final parts = request.uri.pathSegments;
      final registered = parts.length == 2 && parts[0] == _token
          ? _tracks[parts[1]]
          : null;
      if (registered == null || !['GET', 'HEAD'].contains(request.method)) {
        request.response.statusCode = HttpStatus.notFound;
        return;
      }
      final (:selection, :track) = registered;
      if (camera) {
        if (request.method != 'GET' ||
            !track.allowsDownload ||
            !sources.has(track.sourceId.replaceFirst('mornye:', ''))) {
          request.response.statusCode = HttpStatus.forbidden;
          return;
        }
        client.autoUncompress = false;
        final selected = selections[selection];
        if (selected == null ||
            !identical(cache[selected.key], selected.entry) ||
            !identical(await selected.entry, selected.media) ||
            !identical(cache[selected.key], selected.entry) ||
            selections[selection] != selected ||
            closed.isCompleted) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          return;
        }
        await _serveCamera(request, client, selected.media);
        return;
      }
      activeTrack = track;
      id = _mediaKey(selection);
      readyVersionAtStart = readyVersions[id];
      attempt = request.uri.queryParameters['attempt'];
      if (_terminalFailures.contains((id, attempt))) {
        request.response.statusCode = HttpStatus.badGateway;
        return;
      }
      if (!sources.has(track.sourceId.replaceFirst('mornye:', ''))) {
        throw const SourceException('Enable this provider in Music sources.');
      }
      var media = await _resolve(id, track, cache, closed.future);
      if (closed.isCompleted) return;
      usedMedia = media;
      stage = PlaybackStage.transport;
      if (media.file == null &&
          DateTime.now().difference(media.created) >
              const Duration(minutes: 5)) {
        media = await _resolve(id, track, cache, closed.future, refresh: true);
        if (closed.isCompleted) return;
        usedMedia = media;
      }
      final spotify = track.sourceId == 'mornye:spotify-web';
      final canFallback = media.session?.canFallback == true;
      var deadline = const Duration(seconds: 60);
      final budget = media.session?.remainingBudget;
      if (!media.audioStarted &&
          budget != null &&
          watch.elapsed + budget < deadline) {
        deadline = watch.elapsed + budget;
      }
      var refreshedAccess = false;
      while (!closed.isCompleted) {
        final currentEntry = cache[id];
        usedMedia = media;
        if (media.file case final file?) {
          await _serveFile(
            request,
            file.file,
            onReady: ready,
            onAudio: () => recordSelection(currentEntry),
          );
          break;
        }

        HttpClientResponse upstream;
        try {
          final remaining = deadline - watch.elapsed;
          if (canFallback && remaining <= Duration.zero) {
            throw TimeoutException('Audio connection timed out');
          }
          const maxOpen = Duration(seconds: 12);
          final openTimeout = remaining < maxOpen ? remaining : maxOpen;
          final connection = _open(client, request, media);
          upstream = await (canFallback
              ? connection.timeout(openTimeout)
              : connection);
          if (closed.isCompleted) return;
          final status = upstream.statusCode;
          if (![200, 206, 416].contains(status)) {
            final facts = PlaybackFailureFacts.read('HTTP $status');
            final canRefresh =
                !refreshedAccess &&
                [401, 403].contains(status) &&
                (!canFallback ||
                    media.audioStarted ||
                    (!spotify && media.sourceId == track.sourceId));
            final canPrepare =
                !media.audioStarted &&
                media.prepare != null &&
                (!canFallback ||
                    facts.allowsAudioFallback && facts.sourceCooldown == null);
            // Failed responses carry no audio. Keep their status even if they
            // never finish sending a body before we close the connection.
            if (!canFallback || canRefresh || canPrepare) {
              await upstream.drain<void>().timeout(
                canFallback
                    ? deadline - watch.elapsed
                    : const Duration(seconds: 30),
              );
            }
            if (closed.isCompleted) return;
            if (canRefresh) {
              refreshedAccess = true;
              media = await _resolve(
                id,
                track,
                cache,
                closed.future,
                refresh: true,
              );
              continue;
            }
            if (canPrepare) {
              final session = media.session;
              if (canFallback) {
                session?.limitRemainingTo(deadline - watch.elapsed);
              }
              final prepared = media.prepared ??= media.prepare!().then(
                (file) => SourceStreamMedia(file: file, session: session),
              );
              if (identical(cache[id], currentEntry)) cache[id] = prepared;
              try {
                media = await prepared;
              } catch (_) {
                if (identical(cache[id], prepared)) {
                  if (currentEntry == null) {
                    cache.remove(id);
                  } else {
                    cache[id] = currentEntry;
                  }
                }
                rethrow;
              }
              if (closed.isCompleted) return;
              continue;
            }
            upstreamFailure = SourceException(
              status == 404
                  ? 'This audio source could not provide this recording.'
                  : 'The audio source is unavailable. Try another source.',
              facts: facts,
              retryable: facts.retryable,
            );
            throw upstreamFailure;
          }
        } on Object catch (error) {
          if (closed.isCompleted) return;
          final session = media.session;
          if (media.audioStarted ||
              session == null ||
              (!session.canFallback && media.alternate == null)) {
            rethrow;
          }
          // Close this candidate's outstanding redirect/read before advancing.
          client.close(force: true);
          clients.remove(client);
          client = _client()..connectionTimeout = const Duration(seconds: 30);
          clients.add(client);
          final facts = PlaybackFailureFacts.read(error.toString());
          final failure = error is SourceException
              ? error
              : SourceException(
                  'Playback could not reach this music source.',
                  facts: facts,
                  retryable: facts.retryable,
                );
          final alternate = media.alternate ??= _nextMedia(
            session,
            previousFailure: failure,
            timeRemaining: deadline - watch.elapsed,
          );
          media = await alternate;
          if (closed.isCompleted) return;
          if (identical(cache[id], currentEntry)) cache[id] = alternate;
          continue;
        }

        // A parallel HEAD/range may already have initiated the handoff.
        // Once selected, all successful responses must describe that media.
        final replacement = media.alternate ?? media.prepared;
        if (replacement != null) {
          await upstream.drain<void>().timeout(const Duration(seconds: 20));
          media = await replacement;
          continue;
        }
        request.response.statusCode = upstream.statusCode;
        ready();
        _forwardStreamHeaders(upstream, request.response);
        if (request.method == 'GET') {
          final audio = upstream.timeout(const Duration(seconds: 60));
          await request.response.addStream(
            upstream.statusCode == 416
                ? audio
                : _observeFirstBytes(
                    audio,
                    () => recordSelection(currentEntry),
                  ),
          );
        } else {
          await upstream.drain<void>();
        }
        break;
      }
      if (!closed.isCompleted) sources.issue.value = null;
    } on Object catch (error) {
      final mayReport = currentFailure();
      final failure = error is SourceException
          ? error
          : const SourceException(
              'Playback could not reach this music source. Try again.',
            );
      // Raw CDN failures may leave an expired URL. Candidate exhaustion and
      // failed preparation have already resolved that candidate or chain.
      final terminal =
          !identical(error, upstreamFailure) &&
          (!failure.retryable || failure.facts?.retryable == false);
      final failureKey = id == null ? null : (id, attempt);
      final alreadyReported =
          failureKey != null && _terminalFailures.contains(failureKey);
      if (mayReport && terminal && failureKey != null && !alreadyReported) {
        _terminalFailures.add(failureKey);
        if (_terminalFailures.length > 512) {
          _terminalFailures.remove(_terminalFailures.first);
        }
      }
      // Retire unusable media so a new playback attempt can acquire it afresh.
      if (mayReport && !alreadyReported && id != null && usedMedia != null) {
        final cached = cache[id];
        if (cached != null) {
          unawaited(() async {
            try {
              final media = await cached;
              if (currentFailure() &&
                  !media.audioStarted &&
                  identical(media, usedMedia) &&
                  identical(cache[id], cached)) {
                cache.remove(id);
                await media.file?.dispose();
              }
            } on Object {
              /* Resolution failures retire themselves. */
            }
          }());
        }
      }
      // Native players routinely cancel range reads when seeking/preloading.
      // Once valid audio is flowing, do not turn that into a resolver failure
      // or discard a successfully prepared file. Genuine playback failures
      // still reach the player's error stream and trigger a fresh session.
      if (mayReport && !alreadyReported) {
        if (id != null) {
          _failures[id] = failure;
          if (_failures.length > 512) _failures.remove(_failures.keys.first);
        }
        sources.diagnostics.record(
          stage: stage,
          outcome: PlaybackOutcome.failed,
          sourceId: activeTrack?.sourceId ?? 'unknown',
          elapsedMs: watch.elapsedMilliseconds,
          privateError: error.toString(),
          facts: failure.facts,
          recording: activeTrack == null
              ? null
              : sources.diagnostics.recording(
                  activeTrack.sourceId,
                  activeTrack.trackId,
                ),
        );
        sources.issue.value = failure.message;
      }
      try {
        request.response.statusCode = HttpStatus.badGateway;
      } on Object {
        /* Headers already sent. */
      }
    } finally {
      client.close(force: true);
      clients.remove(client);
      try {
        await request.response.close();
      } on Object {
        /* Player disconnected. */
      }
      // Bound prepared media retained for seeks; unused temporary files are
      // removed as the listener moves through the queue.
      if (!camera && cache.length > 4) {
        final key = cache.keys.first;
        final old = cache.remove(key)!;
        selections.removeWhere((_, selection) => selection.key == key);
        try {
          await (await old).file?.dispose();
        } on Object {
          /* Still open. */
        }
      }
      if (!camera) {
        selections.removeWhere(
          (_, selection) => !identical(cache[selection.key], selection.entry),
        );
      }
    }
  }

  // Camera export reads the selected recording without refreshing, rematching
  // or preparing a different stream in the active playback session.
  Future<void> _serveCamera(
    HttpRequest request,
    HttpClient client,
    SourceStreamMedia media,
  ) async {
    final provider = media.file?.sourceId ?? media.sourceId;
    if (media.sourceId == bandcampSourceId ||
        media.file?.sourceId == bandcampSourceId ||
        (provider != null &&
            !sources.has(provider.replaceFirst('mornye:', '')))) {
      request.response.statusCode = HttpStatus.forbidden;
      return;
    }
    if (media.file case final file?) {
      await _serveFile(request, file.file);
      return;
    }
    final upstream = await _open(client, request, media, reportFailures: false);
    if (![200, 206, 416].contains(upstream.statusCode)) {
      request.response.statusCode = HttpStatus.badGateway;
      return;
    }
    request.response.statusCode = upstream.statusCode;
    _forwardStreamHeaders(upstream, request.response);
    // The native downloader can verify byte counts only for the identity body.
    final encoding = upstream.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null) {
      request.response.headers.set(HttpHeaders.contentEncodingHeader, encoding);
    }
    await request.response.addStream(
      upstream.timeout(const Duration(seconds: 60)),
    );
  }

  static void _forwardStreamHeaders(
    HttpClientResponse upstream,
    HttpResponse response,
  ) {
    for (final name in [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
    ]) {
      final value = upstream.headers.value(name);
      if (value != null) response.headers.set(name, value);
    }
  }

  Future<HttpClientResponse> _open(
    HttpClient client,
    HttpRequest incoming,
    SourceStreamMedia media, {
    bool reportFailures = true,
  }) async {
    var uri = media.uri!;
    for (var redirects = 0; redirects <= 5; redirects++) {
      final outgoing = await client.openUrl(incoming.method, uri);
      outgoing.followRedirects = false;
      for (final header in media.headers.entries) {
        // Only public request context from the reviewed resolver is forwarded.
        // No cookies, authorization, host override or player-supplied secrets.
        if ([
              'user-agent',
              'referer',
              'origin',
            ].contains(header.key.toLowerCase()) &&
            header.value is String &&
            !RegExp(r'[\r\n]').hasMatch(header.value as String)) {
          outgoing.headers.set(header.key, header.value);
        }
      }
      final range = incoming.headers.value(HttpHeaders.rangeHeader);
      if (range != null) outgoing.headers.set(HttpHeaders.rangeHeader, range);
      outgoing.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await outgoing.close().timeout(
        const Duration(seconds: 30),
      );
      // Range probes beyond EOF are a normal part of native player loading.
      if (reportFailures &&
          response.statusCode >= 400 &&
          response.statusCode != 416) {
        sources.diagnostics.record(
          stage: PlaybackStage.transport,
          outcome: PlaybackOutcome.failed,
          sourceId: media.sourceId ?? 'unknown',
          httpStatus: response.statusCode,
        );
      }
      if (![301, 302, 303, 307, 308].contains(response.statusCode)) {
        return response;
      }
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>().timeout(const Duration(seconds: 10));
      final target = location == null ? null : uri.resolve(location);
      if (redirects == 5 ||
          target == null ||
          target.scheme != 'https' ||
          target.host.isEmpty ||
          target.userInfo.isNotEmpty ||
          (media.sourceId == bandcampSourceId &&
              (target.port != 443 ||
                  (target.host != 'bandcamp.com' &&
                      !target.host.endsWith('.bcbits.com')))) ||
          InternetAddress.tryParse(target.host) != null ||
          target.host == 'localhost') {
        throw const SourceException(
          'This source returned an invalid audio redirect.',
        );
      }
      uri = target;
    }
    throw const SourceException('This source redirected too many times.');
  }

  static Stream<List<int>> _observeFirstBytes(
    Stream<List<int>> bytes,
    void Function() onAudio,
  ) {
    var started = false;
    return bytes.map((chunk) {
      if (!started && chunk.isNotEmpty) {
        started = true;
        onAudio();
      }
      return chunk;
    });
  }

  static Future<void> _serveFile(
    HttpRequest request,
    File file, {
    void Function()? onReady,
    void Function()? onAudio,
  }) async {
    final size = await file.length();
    if (size == 0) {
      throw const SourceException('This source returned an empty audio file.');
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = size - 1;
    if (range != null) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (match == null) {
        request.response.statusCode = 416;
        request.response.headers.set('Content-Range', 'bytes */$size');
        return;
      }
      start = int.parse(match[1]!);
      if (match[2]!.isNotEmpty) end = int.parse(match[2]!).clamp(0, size - 1);
      if (start > end || start >= size) {
        request.response.statusCode = 416;
        request.response.headers.set('Content-Range', 'bytes */$size');
        return;
      }
      request.response.statusCode = 206;
      request.response.headers.set('Content-Range', 'bytes $start-$end/$size');
    }
    onReady?.call();
    request.response.headers.set('Content-Type', audioMime(file.path));
    request.response.headers.set('Accept-Ranges', 'bytes');
    request.response.contentLength = end - start + 1;
    if (request.method == 'GET') {
      final audio = file.openRead(start, end + 1);
      await request.response.addStream(
        onAudio == null ? audio : _observeFirstBytes(audio, onAudio),
      );
    }
  }

  /// Retire failed streams without waiting for a stuck provider to finish.
  /// Its cancellation and eventual temporary-file cleanup remain attached to
  /// the old generation, so it cannot poison a fresh retry.
  Future<void> restart() async {
    final cleanup = _retire();
    await cleanup.$1;
    unawaited(cleanup.$2);
    await start();
  }

  (Future<void>, Future<void>) _retire() {
    if (!_closed.isCompleted) _closed.complete();
    final closing =
        _server?.close(force: true).then<void>((_) {}) ?? Future<void>.value();
    _server = null;
    final pending = List.of(_media.values);
    _media = {};
    _cameraSelections = {};
    _pinned = {};
    for (final client in _clients) {
      client.close(force: true);
    }
    _clients = {};
    _tracks.clear();
    _selections.clear();
    _failures.clear();
    _terminalFailures.clear();
    _readyVersions = {};
    _token = MornyeSources.nonce();
    return (
      closing,
      Future.wait(
        pending.map((value) async {
          try {
            await (await value).file?.dispose();
          } on Object {
            /* Best effort on exit, including cancelled provider requests. */
          }
        }),
      ).then<void>((_) {}),
    );
  }

  Future<void> close() async {
    _discardStaged();
    final cleanup = _retire();
    await cleanup.$1;
    await cleanup.$2;
  }
}

typedef _MediaKey = ({String selection, int revision});

class _StagedPlayback {
  _StagedPlayback(this.id);
  final _MediaKey id;
  final abort = Completer<void>();
  late final Future<SourceStreamMedia> media;
  bool ready = false;
}

class SourceStreamMedia {
  SourceStreamMedia({
    this.uri,
    this.file,
    this.headers = const {},
    this.prepare,
    this.session,
    this.sourceId,
    this.format,
    this.bitRate,
  }) : info = file?.playbackInfo;
  final Uri? uri;
  final String? sourceId;
  final String? format;
  final int? bitRate;
  SourcePlaybackInfo? info;
  Future<void>? probing;
  final PreparedSourceAudio? file;
  final Map<String, dynamic> headers;
  final Future<PreparedSourceAudio> Function()? prepare;
  final MornyePlaybackSession? session;
  bool audioStarted = false;
  Future<SourceStreamMedia>? alternate;
  Future<SourceStreamMedia>? prepared;
  final created = DateTime.now();
}
