import 'dart:convert';

import '../models/source_reference.dart';

enum PlaybackStage {
  player,
  match,
  resolve,
  download,
  provider,
  transport,
  mediaProbe,
  quality,
}

enum PlaybackOutcome { started, ready, failed, cancelled }

enum AvailabilityFailureOrigin { providerResponse, hostCall, sessionPreflight }

/// Extract facts from private errors, never their text. The report is deliberately
/// built from fixed labels and numbers, not a redacted copy of a provider log.
class PlaybackFailureFacts {
  const PlaybackFailureFacts._(this.reasons, this.httpStatuses);
  const PlaybackFailureFacts.noMatchingRecording()
    : this._(const ['no-matching-recording'], const []);
  const PlaybackFailureFacts.insufficientRecordingMetadata()
    : this._(const ['insufficient-recording-metadata'], const []);
  const PlaybackFailureFacts.recordingChoiceRequired()
    : this._(const ['recording-choice-required'], const []);
  const PlaybackFailureFacts.incompleteProviderResponse()
    : this._(const ['incomplete-provider-response'], const []);
  const PlaybackFailureFacts.qualityUnknown()
    : this._(const ['quality-unknown'], const []);
  const PlaybackFailureFacts.belowQualityTarget()
    : this._(const ['below-target'], const []);
  final List<String> reasons;
  final List<int> httpStatuses;

  factory PlaybackFailureFacts.read(String detail) {
    final text = detail.toLowerCase();
    final statuses =
        RegExp(r'\b(?:http(?: status)?|status(?:code)?)\s*[:=]?\s*([45]\d\d)\b')
            .allMatches(text)
            .map((match) => int.parse(match[1]!))
            .toSet()
            .toList()
          ..sort();
    final words = text.replaceAll(RegExp(r'[_-]+'), ' ');
    final reasons = <String>[
      if (text.contains('all qobuz download providers failed'))
        'all-audio-providers-failed',
      if (words.contains('verify required') ||
          words.contains('verification required') ||
          text.contains('needs verification'))
        'verification-required',
      if (statuses.contains(429) ||
          text.contains('rate limit') ||
          text.contains('rate_limit') ||
          text.contains('too many requests'))
        'rate-limited',
      if (text.contains('timeout') ||
          text.contains('timed out') ||
          text.contains('deadline exceeded'))
        'timeout',
      if (statuses.any((code) => code >= 500)) 'upstream-service-error',
      if (text.contains('provider_unavailable') ||
          text.contains('bandcamp_service_unavailable') ||
          text.contains('bandcamp_catalog_unavailable') ||
          text.contains('bandcamp_credentials_required') ||
          text.contains('bandcamp_credentials_rejected'))
        'provider-unavailable',
      if (text.contains('request_auth_invalid')) 'request-auth-invalid',
      if (text.contains('session_invalid')) 'session-invalid',
      if (text.contains('ticket resource mismatch') ||
          text.contains('ticket expired') ||
          text.contains('ticket already consumed'))
        'ticket-rejected',
      if (text.contains('no active accounts') ||
          text.contains('no available accounts'))
        'provider-account-unavailable',
      if (statuses.any(const {401, 403, 451}.contains) ||
          text.contains('forbidden') ||
          text.contains('unauthorized') ||
          text.contains('access denied') ||
          text.contains('geo_blocked') ||
          text.contains('geo-blocked'))
        'access-rejected',
      if (statuses.contains(451) ||
          RegExp(
            r'\b(?:geo(?:graphic(?:al)?)? ?|territor(?:y|ial) |region(?:al)? |'
            r'country |market |rights? |licen[cs](?:e|ing) )'
            r'(?:block|restrict|denied|unavailable|not available|not allowed|forbidden)|'
            r'\b(?:unavailable|not (?:available|licensed|permitted|allowed|playable)|blocked|restricted)'
            r' in (?:this |your |the )?(?:region|country|market|territory)|'
            r'\b(?:licensing restrictions?|insufficient rights|no streaming rights)\b',
          ).hasMatch(words))
        'rights-restricted',
      if (statuses.contains(404) ||
          text.contains('recording_unavailable') ||
          text.contains('track_unavailable') ||
          text.contains('track unavailable') ||
          text.contains('track not found') ||
          text.contains('not available for streaming'))
        'recording-unavailable',
      if (words.contains('no match') || words.contains('no results'))
        'no-matching-recording',
      if (words.contains('cloudflare challenge') || words.contains('captcha'))
        'upstream-challenge',
      if (text.contains('unexpected html') ||
          text.contains('unexpected_response_format') ||
          text.contains('non-json response'))
        'unexpected-response-format',
      if (text.contains('no download url') ||
          text.contains('missing expected payload'))
        'incomplete-provider-response',
      if (text.contains('missing ticket_id') ||
          text.contains('signed session runtime is not available'))
        'session-error',
      if (text.contains('preview-length') || text.contains('preview url'))
        'preview-only',
      if (text.contains('cancelled') ||
          text.contains('canceled') ||
          text.contains('superseded'))
        'cancelled',
      if (text.contains('socketexception') ||
          text.contains('failed host lookup') ||
          text.contains('connection refused') ||
          text.contains('connection reset'))
        'connection-error',
      if (text.contains('handshakeexception') || text.contains('certificate'))
        'tls-error',
      if (text.contains('out of memory')) 'runtime-memory-limit',
      if (text.contains('runtime is busy') || text.contains('runtime busy'))
        'runtime-busy',
    ];
    return PlaybackFailureFacts._(
      List.unmodifiable(reasons.isEmpty ? ['unclassified-error'] : reasons),
      List.unmodifiable(statuses),
    );
  }

  Map<String, Object> toJson() => {
    'reasons': reasons,
    if (httpStatuses.isNotEmpty) 'http_status': httpStatuses,
  };

  /// A different enabled source may serve the same recording for these
  /// failures. Any additional reason requiring user action takes precedence.
  static const _fallbackReasons = {
    'recording-unavailable',
    'no-matching-recording',
    'timeout',
    'provider-unavailable',
    'upstream-service-error',
    'connection-error',
    'runtime-busy',
    'all-audio-providers-failed',
    'incomplete-provider-response',
    'unexpected-response-format',
  };

  bool get allowsAudioFallback => reasons.every(_fallbackReasons.contains);
  bool get isNoMatch =>
      reasons.length == 1 && reasons.first == 'no-matching-recording';

  bool get allowsRecordingFallback => reasons.every(
    (reason) => reason == 'rate-limited' || _fallbackReasons.contains(reason),
  );

  /// A plain 401/403 ends this provider's attempt. Other Spotify audio
  /// candidates match and authorize the recording through their own provider.
  bool get allowsIndependentAudioSource =>
      allowsRecordingFallback ||
      (httpStatuses.any(const {401, 403}.contains) &&
          reasons.every(
            (reason) =>
                reason == 'access-rejected' ||
                _fallbackReasons.contains(reason),
          ));

  Duration? get sourceCooldown {
    if (!allowsRecordingFallback) return null;
    if (reasons.contains('rate-limited')) return const Duration(seconds: 90);
    if (reasons.any(
      const {
        'timeout',
        'connection-error',
        'upstream-service-error',
        'provider-unavailable',
      }.contains,
    )) {
      return const Duration(seconds: 20);
    }
    return null;
  }

  /// These failures already exhausted extension retries or need user action.
  /// Retrying from the native player would repeat the whole provider chain.
  bool get retryable => !reasons.any(
    const {
      'all-audio-providers-failed',
      'recording-choice-required',
      'recording-unavailable',
      'preview-only',
      'rate-limited',
      'access-rejected',
      'rights-restricted',
      'request-auth-invalid',
      'session-invalid',
      'ticket-rejected',
      'provider-account-unavailable',
      'provider-unavailable',
      'verification-required',
      'cancelled',
    }.contains,
  );
}

/// A small, session-only diagnostic timeline. Nothing is uploaded or persisted.
/// Track titles/IDs, account/server details, URLs, paths and raw errors are absent.
class PlaybackDiagnostics {
  static final instance = PlaybackDiagnostics();
  final _events = <Map<String, Object>>[];
  final _recordings = <String, int>{};
  int _sequence = 0;
  int _nextRecording = 0;
  int _operation = 0;

  int beginOperation() => ++_operation;

  /// Session-local numbers allow comparing resolutions without exporting IDs.
  int recording(String sourceId, String privateTrackId) {
    final mediaId = sourceId.startsWith('mornye:')
        ? providerMediaId(sourceId.substring(7), privateTrackId)
        : privateTrackId;
    final key = jsonEncode([sourceId, mediaId]);
    final existing = _recordings[key];
    if (existing != null) return existing;
    if (_recordings.length >= 512) _recordings.remove(_recordings.keys.first);
    return _recordings[key] = ++_nextRecording;
  }

  void record({
    required PlaybackStage stage,
    required PlaybackOutcome outcome,
    String? sourceId,
    String? extensionVersion,
    int? elapsedMs,
    int? nativeCode,
    int? httpStatus,
    String? privateError,
    PlaybackFailureFacts? facts,
    int? operation,
    int? recording,
    int? matchedRecording,
    String? method,
    AvailabilityFailureOrigin? failureOrigin,
    Object? privateProviderFailures,
  }) {
    final source = sourceId == null || sourceId == 'navidrome'
        ? 'Navidrome'
        : musicSourceName(sourceId);
    final failure =
        facts ??
        (privateError == null ? null : PlaybackFailureFacts.read(privateError));
    // Replacing a query normally cancels its outstanding provider requests.
    final cancelledSearch =
        method == 'customSearch' &&
        outcome == PlaybackOutcome.failed &&
        failure != null &&
        failure.httpStatuses.isEmpty &&
        failure.reasons.length == 1 &&
        failure.reasons.single == 'cancelled';
    _events.add({
      'event': ++_sequence,
      'time_utc': DateTime.now().toUtc().toIso8601String(),
      'source': source,
      'stage': stage.name,
      'outcome': cancelledSearch
          ? PlaybackOutcome.cancelled.name
          : outcome.name,
      if (operation != null && operation > 0) 'operation': operation,
      if (failureOrigin != null)
        if (method == 'checkAvailability')
          'availability_failure_origin': failureOrigin.name
        else
          'failure_origin': failureOrigin.name,
      if (recording != null && recording > 0) 'recording': recording,
      if (matchedRecording != null && matchedRecording > 0)
        'matched_recording': matchedRecording,
      if (const {
        'customSearch',
        'getTrack',
        'getAlbum',
        'getArtist',
        'getPlaylist',
        'handleUrl',
        'checkAvailability',
        'hyperstreamResolve',
        'hyperstreamDownload',
      }.contains(method))
        'method': method!,
      if (extensionVersion != null &&
          RegExp(r'^\d{1,4}\.\d{1,4}\.\d{1,4}$').hasMatch(extensionVersion))
        'extension_version': extensionVersion,
      if (elapsedMs != null && elapsedMs >= 0) 'elapsed_ms': elapsedMs,
      'native_code': ?nativeCode,
      if (httpStatus != null && httpStatus >= 100 && httpStatus <= 599)
        'http_status': [httpStatus],
      if (failure != null) ...failure.toJson(),
      if (privateProviderFailures is List && privateProviderFailures.isNotEmpty)
        'provider_failures': [
          for (final entry in privateProviderFailures.take(12).whereType<Map>())
            _providerFacts(entry),
        ],
    });
    if (_events.length > 80) _events.removeAt(0);
  }

  static Map<String, Object> _providerFacts(Map entry) {
    final code = entry['code'] is String
        ? (entry['code'] as String).toUpperCase()
        : '';
    return {
      if (entry['candidate'] is int &&
          entry['candidate'] >= 1 &&
          entry['candidate'] <= 12)
        'candidate': entry['candidate'] as int,
      if (const ['6', '7', '27'].contains(entry['quality']))
        'quality': entry['quality'] as String,
      if (const {
        'PROVIDER_UNAVAILABLE',
        'REQUEST_AUTH_INVALID',
        'SESSION_INVALID',
        'VERIFY_REQUIRED',
      }.contains(code))
        'code': code
      else if (code.isNotEmpty)
        'code': 'UNRECOGNIZED',
      if (const {
        'none',
        'same_operation',
        'new_ticket',
        'poll_existing',
      }.contains(entry['retry_mode']))
        'retry_mode': entry['retry_mode'] as String,
      ...PlaybackFailureFacts.read(
        [
          if (entry['message'] is String) entry['message'] as String,
          code,
        ].join(' '),
      ).toJson(),
    };
  }

  String report({String? appVersion, String? platform}) =>
      const JsonEncoder.withIndent('  ').convert({
        'report': 'Hyperstream playback diagnostics',
        'schema': 1,
        if (appVersion != null &&
            RegExp(r'^\d+\.\d+\.\d+$').hasMatch(appVersion))
          'app_version': appVersion,
        if (['ios', 'android', 'windows', 'macos', 'linux'].contains(platform))
          'platform': platform,
        'events': _events,
      });
}
