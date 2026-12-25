import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;
import 'package:external_host/external_host.dart';
import 'package:path_provider/path_provider.dart';

import 'account_store.dart';
import 'music_provider.dart';
import 'remote_transfer_background.dart';
import 'source_verification.dart';
import 'playback_diagnostics.dart';
import '../models/source_reference.dart';

part 'external_source_updates.dart';

enum StreamingQuality {
  auto('Auto'),
  high('256 kbps or better'),
  veryHigh('320 kbps or better'),
  lossless('Lossless');

  const StreamingQuality(this.label);
  final String label;

  bool accepts(Map result) {
    if (this == auto) return true;
    if (['flac', 'alac'].contains(result['codec']?.toString().toLowerCase()) ||
        result['format']?.toString().toLowerCase() == 'flac') {
      return true;
    }
    final rate = result['bitrate_kbps'];
    return this != lossless &&
        rate is num &&
        rate <= 10000 &&
        rate >= (this == high ? 256 : 320);
  }
}

class MornyeExtension {
  MornyeExtension(Map<String, dynamic> value)
    : id = value['id'] as String,
      name = value['display_name'] as String,
      version = (value['installed_version'] ?? value['version']) as String,
      pinnedVersion = value['version'] as String,
      rolledBackFrom = value['rolled_back_from'] as String?,
      url = Uri.parse(value['download_url'] as String),
      checksum = value['sha256'] as String,
      audio = value['audio'] == true,
      configurable = value['configurable'] != false,
      installed = value['installed'] == true,
      enabled = value['installed'] == true && value['enabled'] == true;
  final String id, name, version, checksum;
  final Uri url;
  final bool audio, configurable, installed, enabled;
  final String pinnedVersion;
  final String? rolledBackFrom;
  bool get updateAvailable =>
      installed && _compareRelease(version, pinnedVersion) < 0;
  bool get requiresVerification =>
      const {'qobuz-web', 'tidal-web', 'amazon', 'deezer'}.contains(id);
}

class ProviderVerificationRequired extends SourceException {
  ProviderVerificationRequired(
    this.providerId, {
    String? name,
    String detail = '',
    super.failureOrigin,
  }) : super(
         '${name ?? 'This source'} needs verification to continue.',
         facts: PlaybackFailureFacts.read('verification_required $detail'),
       );
  final String providerId;
}

/// Owns device-only settings, encrypted extension state, and the native host.
/// Neither Navidrome nor remote-folder credentials cross this boundary.
class MornyeSources extends ChangeNotifier {
  MornyeSources({
    Future<dynamic> Function(Map<String, dynamic>)? native,
    Future<Directory> Function()? directory,
    Future<List<int>> Function(Uri)? packageBytes,
    Future<List<int>> Function(Uri)? registryBytes,
    Future<String?> Function(String)? read,
    Future<void> Function(String, String)? write,
    Future<String> Function(Uri, String)? authenticate,
    PlaybackDiagnostics? diagnostics,
  }) : _native = native ?? callMornye,
       diagnostics = diagnostics ?? PlaybackDiagnostics.instance,
       _directory = directory ?? getApplicationSupportDirectory,
       _packageBytes = packageBytes ?? _readPackageBytes,
       _registryBytes =
           registryBytes ??
           ((url) => _readPackageBytes(url, maxSize: 512 * 1024)),
       _authenticate =
           authenticate ??
           ((url, scheme) => FlutterWebAuth2.authenticate(
             url: url.toString(),
             callbackUrlScheme: scheme,
             options: const FlutterWebAuth2Options(httpsHost: 'session-grant'),
           )),
       _read =
           read ?? ((key) => SecureAccountStore.defaultStorage.read(key: key)),
       _write =
           write ??
           ((key, value) =>
               SecureAccountStore.defaultStorage.write(key: key, value: value));
  static final instance = MornyeSources();
  final PlaybackDiagnostics diagnostics;
  final Future<dynamic> Function(Map<String, dynamic>) _native;
  final Future<Directory> Function() _directory;
  final Future<List<int>> Function(Uri) _packageBytes, _registryBytes;
  final updateStatus = <String, String>{};
  final _newlyInstalled = <String>{};
  final _unsupportedPackages = <(String, String)>{};
  Future<void>? _checking;
  Timer? _updateTimer;
  bool get checkingUpdates => _checking != null;
  final Future<String?> Function(String) _read;
  final Future<void> Function(String, String) _write;
  final Future<String> Function(Uri, String) _authenticate;
  static const _masterKey = 'hyperstream.mornye.master.v1';
  static const _choicesKey = 'hyperstream.mornye.choices.v1';

  String _matchKey(String spotifyTrackId) =>
      'hyperstream.spotify-match.v1.${sha256.convert(utf8.encode(spotifyTrackId))}';

  Future<SourceReference?> rememberedSpotifyMatch(String spotifyTrackId) async {
    try {
      final raw = await _read(_matchKey(spotifyTrackId));
      if (raw == null) return null;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final match = SourceReference.fromJson(data);
      return _canPlayMatch(match) ? match : null;
    } on Object {
      // Normal matching is still available if this device preference is unreadable.
      return null;
    }
  }

  bool _canPlayMatch(SourceReference candidate) =>
      candidate.available &&
      candidate.trackId.trim().isNotEmpty &&
      enabled.any((e) => e.audio && candidate.sourceId == 'mornye:${e.id}');

  Future<void> rememberSpotifyMatch(
    String spotifyTrackId,
    SourceReference candidate,
  ) async {
    if (spotifyTrackId.isEmpty || !_canPlayMatch(candidate)) {
      throw const SourceException('This recording is no longer available.');
    }
    final key = _matchKey(spotifyTrackId);
    final value = jsonEncode({
      'sourceId': candidate.sourceId,
      'trackId': candidate.trackId,
    });
    try {
      await _write(key, value);
      if (await _read(key) != value) throw const FormatException();
    } on Object {
      throw const SourceException(
        'Could not save this recording choice. Try again.',
      );
    }
  }

  List<MornyeExtension> extensions = [];
  String? selected;
  String? audioProvider;
  StreamingQuality streamingQuality = StreamingQuality.auto;
  String? error;
  String? busy;
  final issue = ValueNotifier<String?>(null);
  final verification = ValueNotifier<String?>(null);
  Future<bool> Function(String)? presentVerification;
  ({String id, Future<bool> result})? _verificationRequest;
  Directory? root;
  Future<void>? _initializing;
  bool _ready = false;
  bool _disposed = false;
  Timer? _pump;
  bool _pumping = false;
  int _operations = 0;
  int _catalogRequest = 0;
  int _appliedCatalogRequest = 0;
  int revision = 0;

  Iterable<MornyeExtension> get enabled => extensions.where((e) => e.enabled);
  bool has(String id) => enabled.any((e) => e.id == id);
  String name(String id) =>
      extensions.where((e) => e.id == id).firstOrNull?.name ??
      musicSourceName('mornye:$id');
  static String nonce() => base64UrlEncode(
    List<int>.generate(24, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');

  Future<void> restore() =>
      _initializing ??= _restore().whenComplete(() => _initializing = null);
  Future<void> _restore() async {
    if (_disposed || _ready) return;
    var failure = 'Music source storage could not open. Try again.';
    try {
      final support = await _directory();
      final storage = Directory('${support.path}/music-extensions');
      root = storage;
      // Check before creating directories so an old installation with no
      // current sessions keeps its existing device-verification eligibility.
      final fresh =
          await FileSystemEntity.type(storage.path, followLinks: false) ==
          FileSystemEntityType.notFound;
      await storage.create(recursive: true);
      failure = 'Music source storage could not be prepared for background playback. Try again.';
      await RemoteTransferBackground().prepareDirectory(storage);
      failure = 'Saved music source access could not be read. Unlock your device and try again.';
      var key = await _read(_masterKey);
      if (key == null) {
        for (final name in ['data', 'managed-data']) {
          final data = Directory('${storage.path}/$name');
          final type = await FileSystemEntity.type(
            data.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.notFound &&
              (type != FileSystemEntityType.directory ||
                  !await data.list().isEmpty)) {
            throw const SourceException(
              'Unlock your device to access saved music source sessions.',
            );
          }
        }
        final eligible = fresh && await _read(_choicesKey) == null;
        key = base64Encode(
          List<int>.generate(32, (_) => Random.secure().nextInt(256)),
        );
        failure = 'Music source access could not be saved securely. Try again.';
        await _write(_masterKey, key);
        if (await _read(_masterKey) != key) {
          throw const FormatException();
        }
        if (eligible) {
          // The upstream backend owns the device credential and its lifecycle.
          // This empty marker only records eligibility for a fresh secure install.
          final marker = File(
            '${storage.path}/managed-data/.v2-device-install',
          );
          await marker.create(recursive: true, exclusive: true);
        }
      }
      failure = 'The music extension engine could not start. Restart Hyperstream and try again.';
      await _native({'op': 'init', 'root': storage.path, 'key': key});
      failure = 'Saved music source preferences could not be read. Try again.';
      final choices = await _read(_choicesKey);
      if (choices != null) {
        final value = jsonDecode(choices) as Map<String, dynamic>;
        streamingQuality =
            StreamingQuality.values
                .where((q) => q.name == value['quality'])
                .firstOrNull ??
            StreamingQuality.auto;
        selected = value['catalog'] as String?;
        audioProvider = value['audio'] as String?;
      }
      _ready = true;
      failure = 'The music extension catalog could not load. Try again.';
      await refresh();
      if (_disposed) return;
      error = null;
      _updateTimer ??= Timer.periodic(
        const Duration(hours: 1),
        (_) => unawaited(checkUpdates()),
      );
      unawaited(_startUpdateCheck(refreshCatalog: false));
    } on SourceException catch (exception) {
      _ready = false;
      error = exception.message;
    } on Object {
      _ready = false;
      error = failure;
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh() async {
    final request = ++_catalogRequest;
    final catalog = (await _native({'op': 'list'})) as List;
    if (_disposed || request < _appliedCatalogRequest) return;
    _appliedCatalogRequest = request;
    extensions = catalog
        .map((e) => MornyeExtension(Map<String, dynamic>.from(e as Map)))
        .toList();
    if (selected != null && !has(selected!)) selected = enabled.firstOrNull?.id;
    if (audioProvider == null ||
        !enabled.any((e) => e.id == audioProvider && e.audio)) {
      audioProvider = enabled.where((e) => e.audio).firstOrNull?.id;
    }
    revision++;
    notifyListeners();
  }

  Future<void> choose({
    String? catalog,
    String? audio,
    StreamingQuality? quality,
    bool legacy = false,
  }) async {
    final nextCatalog = legacy ? null : catalog ?? selected;
    final nextAudio = audio ?? audioProvider;
    if (nextCatalog != null && !has(nextCatalog)) {
      throw const SourceException('Enable this provider first.');
    }
    if (nextAudio != null &&
        !enabled.any((e) => e.id == nextAudio && e.audio)) {
      throw const SourceException('Choose an enabled audio provider.');
    }
    final raw = jsonEncode({
      'catalog': nextCatalog,
      'audio': nextAudio,
      'quality': (quality ?? streamingQuality).name,
    });
    await _write(_choicesKey, raw);
    if (await _read(_choicesKey) != raw) {
      throw const SourceException('Could not save your provider selection.');
    }
    selected = nextCatalog;
    audioProvider = nextAudio;
    streamingQuality = quality ?? streamingQuality;
    revision++;
    notifyListeners();
  }

  static Future<List<int>> _readPackageBytes(
    Uri url, {
    int maxSize = 16 * 1024 * 1024,
  }) async {
    if (url.scheme == 'asset') {
      final data = await rootBundle.load(url.path);
      if (data.lengthInBytes > maxSize) throw const FormatException();
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    }
    final client = http.Client();
    try {
      final request = http.Request('GET', url)..followRedirects = false;
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) throw const FormatException();
      final bytes = <int>[];
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 30),
      )) {
        if (bytes.length + chunk.length > maxSize) {
          throw const FormatException();
        }
        bytes.addAll(chunk);
      }
      return bytes;
    } finally {
      client.close();
    }
  }

  Future<void> _installVerifiedPackage(
    MornyeExtension extension, {
    _RegistryRelease? release,
  }) async {
    final digest = release?.digest ?? extension.checksum;
    final package = (extension.id, digest);
    if (_unsupportedPackages.contains(package)) {
      throw const MornyeHostException(_unsupportedSharedDevice);
    }
    final temp = await Directory('${root!.path}/downloads')
        .createTemp('install-');
    try {
      final bytes = await _packageBytes(release?.url ?? extension.url);
      if (_disposed) return;
      if (sha256.convert(bytes).toString() != digest) {
        throw const FormatException();
      }
      final file = File('${temp.path}/provider.sflx');
      await file.writeAsBytes(bytes, flush: true);
      await _native({
        'op': 'install',
        'id': extension.id,
        'path': file.path,
        if (release != null)
          'update': {'version': release.version, 'sha256': release.digest},
      });
    } on MornyeHostException catch (failure) {
      if (_requiresSharedDevice(failure)) _unsupportedPackages.add(package);
      rethrow;
    } finally {
      await temp.delete(recursive: true);
    }
  }

  void _setUpdateStatus(String id, String text) {
    if (_disposed) return;
    updateStatus[id] = text;
    notifyListeners();
  }

  Future<void> checkUpdates() => _startUpdateCheck(refreshCatalog: true);

  Future<void> _startUpdateCheck({
    required bool refreshCatalog,
    Set<String>? onlyProviders,
  }) {
    if (!_ready || _disposed) return Future.value();
    final checking = _checking;
    if (checking != null) return checking;
    final future =
        Future.microtask(
          () => _checkInstalledUpdates(
            this,
            refreshCatalog: refreshCatalog,
            onlyProviders: onlyProviders,
          ),
        ).whenComplete(() {
          _checking = null;
          if (_disposed) return;
          if (_newlyInstalled.isEmpty) {
            notifyListeners();
          } else {
            final pending = _newlyInstalled.toSet();
            _newlyInstalled.clear();
            unawaited(
              _startUpdateCheck(refreshCatalog: false, onlyProviders: pending),
            );
          }
        });
    _checking = future;
    notifyListeners();
    return future;
  }

  Future<void> install(MornyeExtension extension) async {
    if (busy != null) return;
    busy = extension.id;
    error = null;
    notifyListeners();
    try {
      await _installVerifiedPackage(extension);
      await refresh();
      if (!extension.installed) {
        if (_hasUpstreamRegistry(extension)) {
          if (checkingUpdates) {
            _newlyInstalled.add(extension.id);
          } else {
            unawaited(
              _startUpdateCheck(
                refreshCatalog: false,
                onlyProviders: {extension.id},
              ),
            );
          }
        }
        await choose(catalog: extension.id);
      }
    } on Object catch (failure) {
      error = _requiresSharedDevice(failure)
          ? _sharedDeviceStatus(extension.pinnedVersion)
          : extension.url.scheme == 'asset'
          ? 'Could not install the bundled provider package. Try installing it again.'
          : 'Could not install the verified provider package. Check your connection and try again.';
    } finally {
      busy = null;
      notifyListeners();
    }
  }

  Future<void> setEnabled(String id, bool value) async {
    await execute({'op': 'enable', 'id': id, 'enabled': value});
    await refresh();
    if (value) await choose(catalog: id);
  }

  Future<dynamic> execute(
    Map<String, dynamic> request, {
    Future<void>? abort,
  }) async {
    if (!_ready) {
      await restore();
      if (!_ready) throw SourceException(error!);
    }
    final requestId = nonce();
    final watch = Stopwatch()..start();
    final providerId = request['id'] as String?;
    final operation = diagnostics.beginOperation();
    final args = request['args'];
    final recording =
        const {
              'getTrack',
              'hyperstreamResolve',
              'hyperstreamDownload',
            }.contains(request['method']) &&
            args is List &&
            args.isNotEmpty
        ? diagnostics.recording('mornye:$providerId', '${args.first}')
        : null;
    final stage = switch (request['method']) {
      'hyperstreamResolve' => PlaybackStage.resolve,
      'hyperstreamDownload' => PlaybackStage.download,
      _ => PlaybackStage.provider,
    };
    void record(
      PlaybackOutcome outcome, {
      String? detail,
      Object? failures,
      AvailabilityFailureOrigin? origin,
    }) => diagnostics.record(
      stage: stage,
      outcome: outcome,
      sourceId: 'mornye:${providerId ?? 'unknown'}',
      extensionVersion: extensions
          .where((e) => e.id == providerId)
          .firstOrNull
          ?.version,
      elapsedMs: watch.elapsedMilliseconds,
      privateError: detail,
      operation: operation,
      failureOrigin: origin,
      recording: recording,
      method: request['method'] as String?,
      privateProviderFailures: failures,
    );
    record(PlaybackOutcome.started);
    var finished = false;
    _operations++;
    _pump ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => unawaited(_pumpCommands()),
    );
    if (abort != null) {
      unawaited(
        abort
            .then((_) async {
              if (!finished) {
                await _native({
                  'op': 'cancel',
                  'id': ?providerId,
                  'request_id': requestId,
                });
              }
            })
            .catchError((Object _) {}),
      );
    }
    try {
      final result = await _native({...request, 'request_id': requestId});
      // Availability lookups can report access or cancellation as a reason on
      // a successful host call. Preserve that decision for Spotify fallback.
      if (request['method'] == 'checkAvailability' &&
          result is Map &&
          result['success'] != false &&
          result['needs_verification'] != true &&
          result['available'] == false) {
        final detail = _failureDetail(result);
        final facts = PlaybackFailureFacts.read(detail);
        if (result['skip_fallback'] == true ||
            facts.reasons.any(
              (r) => r != 'unclassified-error' && r != 'no-matching-recording',
            )) {
          record(
            PlaybackOutcome.failed,
            detail: detail,
            origin: AvailabilityFailureOrigin.providerResponse,
          );
          await _checkVerification(
            providerId,
            detail,
            AvailabilityFailureOrigin.providerResponse,
          );
          throw SourceException(
            _providerFailure(providerId, detail),
            failureOrigin: AvailabilityFailureOrigin.providerResponse,
            retryable:
                result['skip_fallback'] != true &&
                facts.allowsAudioFallback &&
                facts.retryable,
            facts: facts,
            skipFallback: result['skip_fallback'] == true,
          );
        }
      }
      if (result is Map &&
          (result['success'] == false ||
              result['needs_verification'] == true)) {
        final detail = _failureDetail(result);
        final origin = result['session_preflight'] == true
            ? AvailabilityFailureOrigin.sessionPreflight
            : AvailabilityFailureOrigin.providerResponse;
        record(
          PlaybackOutcome.failed,
          detail: detail,
          failures: result['provider_failures'],
          origin: origin,
        );
        await _checkVerification(providerId, detail, origin);
        if (request['id'] == 'soundcloud' &&
            result['error_code'] == 'track_unavailable') {
          throw SourceException(
            'This SoundCloud upload does not offer a full playable stream. Try another upload.',
            retryable: false,
            facts: PlaybackFailureFacts.read(detail),
            failureOrigin: origin,
            skipFallback: result['skip_fallback'] == true,
          );
        }
        throw _providerException(
          providerId,
          detail,
          origin,
          skipFallback: result['skip_fallback'] == true,
        );
      }
      if (request['op'] == 'save_settings') {
        revision++;
        notifyListeners();
      }
      record(PlaybackOutcome.ready);
      return result;
    } on MornyeHostException catch (failure) {
      final origin = failure.detail.startsWith('signed-session-preflight: ')
          ? AvailabilityFailureOrigin.sessionPreflight
          : AvailabilityFailureOrigin.hostCall;
      record(PlaybackOutcome.failed, detail: failure.detail, origin: origin);
      await _checkVerification(providerId, failure.detail, origin);
      throw _providerException(providerId, failure.detail, origin);
    } finally {
      finished = true;
      _operations--;
      if (_operations == 0) {
        _pump?.cancel();
        _pump = null;
      }
    }
  }

  static String _failureDetail(Map result) => [
    if (result['needs_verification'] == true) 'verification_required',
    for (final key in [
      'reason',
      'error_message',
      'error',
      'error_code',
      'error_type',
    ])
      if (result[key] is String) result[key] as String,
    if (result['provider_failures'] is List)
      for (final failure
          in (result['provider_failures'] as List).take(12).whereType<Map>())
        for (final key in ['message', 'code'])
          if (failure[key] is String) failure[key] as String,
  ].join(' ');

  SourceException _providerException(
    String? id,
    String detail,
    AvailabilityFailureOrigin origin, {
    bool skipFallback = false,
  }) {
    final facts = PlaybackFailureFacts.read(detail);
    return SourceException(
      _providerFailure(id, detail),
      failureOrigin: origin,
      retryable: !skipFallback && facts.retryable,
      facts: facts,
      skipFallback: skipFallback,
    );
  }

  String _providerFailure(String? id, String detail) {
    final provider = id == null ? 'This provider' : name(id);
    if (id == 'bandcamp') {
      if (detail.contains('bandcamp_credentials_required')) {
        return 'Add your Bandcamp Subsonic credentials in Music sources > Bandcamp > Configure.';
      }
      if (detail.contains('bandcamp_credentials_rejected') ||
          detail.contains('bandcamp_catalog_unavailable')) {
        return 'Bandcamp could not open your collection. Check your Subsonic credentials in Music sources and try again.';
      }
      if (detail.contains('bandcamp_stream_only')) {
        return bandcampStreamOnlyMessage;
      }
    }
    // Classify known extension/runtime errors, but never surface the original
    // text: it can contain signed URLs, headers, session grants or response data.
    final reasons = PlaybackFailureFacts.read(detail).reasons;
    if (reasons.contains('verification-required')) {
      return '$provider needs verification. Open Home > Music sources to review verification.';
    }
    if (reasons.contains('rights-restricted')) {
      return '$provider restricts access to this recording in this location or under its licensing terms.';
    }
    if (reasons.contains('access-rejected') ||
        reasons.contains('request-auth-invalid') ||
        reasons.contains('session-invalid') ||
        reasons.contains('ticket-rejected')) {
      return '$provider rejected access to this request. Review its verification and settings in Home > Music sources.';
    }
    if (reasons.contains('rate-limited')) {
      return '$provider is limiting requests. Wait a little before retrying, or choose another source.';
    }
    if (reasons.contains('timeout')) {
      return '$provider took too long to return audio. Try again or choose another source.';
    }
    if (reasons.contains('upstream-service-error') ||
        reasons.contains('provider-unavailable') ||
        reasons.contains('provider-account-unavailable')) {
      return '$provider’s audio service is temporarily unavailable. Try again later or choose another source.';
    }
    if (reasons.contains('recording-unavailable')) {
      return '$provider could not provide this recording. Choose another source.';
    }
    if (reasons.contains('all-audio-providers-failed')) {
      return '$provider could not get audio from any of its providers. Try again later or choose another source.';
    }
    if (reasons.contains('upstream-challenge') ||
        reasons.contains('unexpected-response-format') ||
        reasons.contains('incomplete-provider-response')) {
      return '$provider’s audio service returned an unusable response. Try again later or choose another source.';
    }
    return '$provider could not complete this request. Try again or choose another source.';
  }

  Future<void> _checkVerification(
    String? id,
    String detail,
    AvailabilityFailureOrigin origin,
  ) async {
    if (id == null) return;
    try {
      final pending = await _native({'op': 'pending', 'id': id})
          .timeout(const Duration(seconds: 5));
      if (pending == null || _isVerified(pending)) return;
      SourceVerification(pending, providerId: id);
    } on Object {
      // Keep the original failure actionable even if the host cannot inspect
      // its pending challenge. The next explicit attempt can check again.
      return;
    }
    diagnostics.record(
      stage: PlaybackStage.provider,
      outcome: PlaybackOutcome.failed,
      sourceId: 'mornye:$id',
      privateError: 'verification_required',
    );
    verification.value = id;
    throw ProviderVerificationRequired(
      id,
      name: name(id),
      detail: detail,
      failureOrigin: origin,
    );
  }

  /// Share one browser across playback, imports and catalog requests. A later
  /// user action can try again after cancellation; this request retries once.
  Future<bool> requestVerification(
    String id, {
    Future<bool> Function(String)? fallback,
  }) async {
    while (true) {
      final active = _verificationRequest;
      if (active == null) break;
      if (active.id == id) return active.result;
      try {
        await active.result;
      } on Object {
        // Another provider's failure does not cancel this provider's request.
      }
    }
    final present = presentVerification ?? fallback;
    if (present == null) return false;
    late final Future<bool> result;
    result = Future<bool>.microtask(() => present(id)).whenComplete(() {
      if (identical(_verificationRequest?.result, result)) {
        _verificationRequest = null;
      }
    });
    _verificationRequest = (id: id, result: result);
    return result;
  }

  Future<T> withVerification<T>(
    Future<T> Function() action, {
    bool Function()? isCurrent,
  }) async {
    try {
      return await action();
    } on ProviderVerificationRequired catch (needed) {
      if (isCurrent?.call() == false) rethrow;
      final complete = await requestVerification(needed.providerId);
      if (!complete || isCurrent?.call() == false) {
        throw const SourceException(
          'Verification was not completed. Try again to continue.',
        );
      }
      return action();
    }
  }

  Future<bool> verify(String id) async {
    Object? pending;
    try {
      pending = await execute({'op': 'verify', 'id': id});
    } on ProviderVerificationRequired {
      pending = await _pendingVerification(id);
    }
    if (_isVerified(pending)) {
      _verificationCompleted(id);
      return true;
    }
    if (pending == null) throw _expiredVerification;
    final challenge = SourceVerification(pending, providerId: id);
    verification.value = id;
    final String response;
    try {
      response = await _authenticate(challenge.auth, challenge.callback.scheme);
    } on PlatformException catch (error) {
      if (error.code == 'CANCELED') return false;
      throw const SourceException(
        'The verification browser could not open. Try Verify again, or paste a code from your current verification page.',
      );
    }
    await _completeVerification(id, challenge, response, manual: false);
    return true;
  }

  Future<void> pasteVerification(String id, String response) async {
    // Do not bootstrap here: it could replace the challenge the user completed.
    await restore();
    if (!_ready) throw SourceException(error!);
    final pending = await _pendingVerification(id);
    if (pending == null || _isVerified(pending)) throw _expiredVerification;
    await _completeVerification(
      id,
      SourceVerification(pending, providerId: id),
      response,
      manual: true,
    );
  }

  static const _expiredVerification = SourceException(
    'This verification attempt has expired. Retry the action for a fresh code.',
  );

  static bool _isVerified(Object? result) =>
      result is Map && result['authenticated'] == true;

  Future<Object?> _pendingVerification(String id) async {
    try {
      return await _native({'op': 'pending', 'id': id});
    } on MornyeHostException {
      throw const SourceException(
        'Could not check verification. Check your connection and retry.',
      );
    }
  }

  Future<void> _completeVerification(
    String id,
    SourceVerification challenge,
    String response, {
    required bool manual,
  }) async {
    final grant = challenge.grant(response, manual: manual);
    try {
      final result = await execute({
        'op': 'grant',
        'id': id,
        'owner_id': challenge.owner,
        'state': challenge.state,
        'grant': grant,
      });
      if (_isVerified(result)) {
        _verificationCompleted(id);
        return;
      }
    } on SourceException {
      // Keep native exchange errors out of the verification UI.
    }
    throw const SourceException(
      'The source could not accept this verification. Check your connection and retry the action for fresh verification.',
    );
  }

  void _verificationCompleted(String id) {
    if (verification.value == id) verification.value = null;
    issue.value = null;
    revision++;
    notifyListeners();
  }

  Future<void> _pumpCommands() async {
    if (_pumping) return;
    _pumping = true;
    try {
      final commands = await _native({'op': 'ffmpeg_poll'}) as List;
      await Future.wait(
        commands.map((dynamic command) async {
          final done = Completer<FFmpegSession>();
          Timer? cancellation;
          int? sessionId;
          try {
            final running = await FFmpegKit.executeWithArgumentsAsync(
              List<String>.from(command['arguments'] as List),
              done.complete,
            );
            sessionId = running.getSessionId();
            cancellation = Timer.periodic(const Duration(seconds: 1), (
              _,
            ) async {
              try {
                final active = await _native({
                  'op': 'ffmpeg_active',
                  'command_id': command['command_id'],
                });
                if (active != true) await FFmpegKit.cancel(sessionId);
              } on Object {
                await FFmpegKit.cancel(sessionId);
              }
            });
            final session = await done.future.timeout(
              const Duration(minutes: 5),
            );
            await _native({
              'op': 'ffmpeg_complete',
              'command_id': command['command_id'],
              'success': ReturnCode.isSuccess(await session.getReturnCode()),
              'output': await session.getOutput() ?? '',
              'error': 'Media preparation failed.',
            });
          } on Object {
            if (sessionId != null) await FFmpegKit.cancel(sessionId);
            await _native({
              'op': 'ffmpeg_complete',
              'command_id': command['command_id'],
              'success': false,
              'error': 'Media preparation failed.',
            });
          } finally {
            cancellation?.cancel();
          }
        }),
      );
    } on Object {
      /* A stopped host has no commands to deliver. */
    } finally {
      _pumping = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pump?.cancel();
    _updateTimer?.cancel();
    issue.dispose();
    verification.dispose();
    super.dispose();
  }
}
