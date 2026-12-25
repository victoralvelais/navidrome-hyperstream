import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/services/external_sources.dart';
import 'package:hyperstream_client/services/music_provider.dart';
import 'package:hyperstream_client/services/playback_diagnostics.dart';
import 'package:external_host/external_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.hyperstream/remote_transfer');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late MornyeSources sources;
  late PlaybackDiagnostics diagnostics;
  late Map<String, String> saved;
  late List<String> operations;
  late bool rejectDirectory;
  late bool rejectEngine;
  late bool discardKeyWrite;
  late String? providerFailure;
  late Map<String, Object>? structuredFailure;
  late bool rejectPending;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    directory = await Directory.systemTemp.createTemp('mornye-startup-test-');
    saved = {};
    operations = [];
    rejectDirectory = false;
    rejectEngine = false;
    discardKeyWrite = false;
    providerFailure = null;
    structuredFailure = null;
    rejectPending = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'prepareDirectory');
      expect(call.arguments, '${directory.path}/music-extensions');
      if (rejectDirectory) {
        throw PlatformException(code: 'file_protection');
      }
      return null;
    });
    diagnostics = PlaybackDiagnostics();
    sources = MornyeSources(
      registryBytes: (_) async => throw const SocketException('offline'),
      diagnostics: diagnostics,
      directory: () async => directory,
      read: (key) async => saved[key],
      write: (key, value) async {
        if (!discardKeyWrite) saved[key] = value;
      },
      native: (request) async {
        operations.add(request['op'] as String);
        if (rejectEngine) {
          throw const MornyeHostException(
            'Synthetic failure with private/path and secret=session',
          );
        }
        if (request['method'] == 'hyperstreamResolve' &&
            providerFailure != null) {
          throw MornyeHostException(providerFailure!);
        }
        if (const {
          'hyperstreamResolve',
          'hyperstreamDownload',
        }.contains(request['method'])) {
          return structuredFailure;
        }
        if (request['op'] == 'pending' && rejectPending) {
          throw const MornyeHostException('Private pending request failure');
        }
        if (request['op'] == 'list') {
          return [
            if (providerFailure != null || structuredFailure != null)
              {
                'id': 'qobuz-web',
                'display_name': 'Qobuz',
                'version': '1.0.0',
                'download_url': 'https://example.test/qobuz.sflx',
                'sha256': '0' * 64,
                'installed': true,
                'enabled': true,
              },
            {
              'id': 'spotify-web',
              'display_name': 'Spotify Web',
              'version': '1.0.0',
              'download_url': 'https://example.test/provider.sflx',
              'sha256': '0' * 64,
              'installed': false,
            },
          ];
        }
        return null;
      },
    );
  });

  tearDown(() async {
    sources.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
    await directory.delete(recursive: true);
  });

  const storageKey = 'hyperstream.mornye.master.v1';
  const choicesKey = 'hyperstream.mornye.choices.v1';
  File deviceMarker() => File(
    '${directory.path}/music-extensions/managed-data/.v2-device-install',
  );

  test(
    'new secure storage creates an empty upstream eligibility marker',
    () async {
      await sources.restore();
      expect(sources.error, isNull);
      expect(saved, contains(storageKey));
      expect(await deviceMarker().length(), 0);
      expect(operations, ['init', 'list']);
    },
  );

  for (final priorInstall in ['root', 'key', 'preferences']) {
    test(
      '$priorInstall evidence preserves individual verification eligibility',
      () async {
        switch (priorInstall) {
          case 'root':
            await Directory('${directory.path}/music-extensions').create();
          case 'key':
            saved[storageKey] = base64Encode(List.filled(32, 0));
          case 'preferences':
            saved[choicesKey] = '{}';
        }
        await sources.restore();
        expect(sources.error, isNull);
        expect(await deviceMarker().exists(), false);
        expect(operations, ['init', 'list']);
      },
    );
  }

  for (final dataPath in ['data', 'managed-data']) {
    test(
      'key loss preserves $dataPath and never creates eligibility',
      () async {
        final state = File(
          '${directory.path}/music-extensions/$dataPath/state.enc',
        );
        await state.create(recursive: true);
        await state.writeAsString('synthetic existing state');
        await sources.restore();
        expect(sources.error, contains('access saved music source sessions'));
        expect(operations, isEmpty);
        expect(saved, isNot(contains(storageKey)));
        expect(await deviceMarker().exists(), false);
        expect(await state.readAsString(), 'synthetic existing state');
      },
    );
  }

  test(
    'a key that cannot be read back creates no eligibility marker',
    () async {
      discardKeyWrite = true;
      await sources.restore();
      expect(sources.error, contains('could not be saved securely'));
      expect(await deviceMarker().exists(), false);
      expect(operations, isEmpty);
    },
  );

  test(
    'iOS storage rejection explains the stage and retry loads providers',
    () async {
      rejectDirectory = true;
      await sources.restore();
      expect(sources.error, contains('storage could not be prepared'));
      expect(sources.error, isNot(contains('Unlock')));
      expect(operations, isEmpty);
      expect(saved, isEmpty);

      rejectDirectory = false;
      await sources.restore();
      expect(sources.error, isNull);
      expect(sources.extensions.single.id, 'spotify-web');
      expect(operations, ['init', 'list']);
    },
  );

  test(
    'engine failures hide private details and retry preserves the key',
    () async {
      rejectEngine = true;
      await sources.restore();
      expect(sources.error, contains('extension engine could not start'));
      expect(sources.error, isNot(contains('private/path')));
      expect(sources.error, isNot(contains('secret=session')));
      final original = Map<String, String>.from(saved);
      expect(original, isNotEmpty);

      rejectEngine = false;
      await sources.restore();
      expect(sources.error, isNull);
      expect(saved, original);
      expect(sources.extensions.single.id, 'spotify-web');
    },
  );

  test('one registry request checks every installed provider including disabled sources', () async {
    final registry = Completer<List<int>>();
    var requests = 0;
    String? rolledBackFrom;
    var offline = false;
    final installed = <String, String>{
      for (final id in [
        'spotify-web',
        'qobuz-web',
        'tidal-web',
        'soundcloud',
        'amazon',
        'deezer',
        'ytmusic-spotiflac',
        'bandcamp',
      ])
        id: id == 'qobuz-web' ? '1.9.9' : '1.2.3',
    };
    const registryVersions = {
      'spotify-web': '1.2.4',
      'qobuz-web': '1.10.0',
      'tidal-web': '1.2.4',
      'soundcloud': '2.0.0',
      'amazon': '1.3.0',
      'deezer': '1.2.4',
      'ytmusic-spotiflac': '1.3.0',
    };
    const updatable = ['spotify-web', 'qobuz-web', 'amazon', 'deezer'];
    final package = utf8.encode('test package');
    final checksum = sha256.convert(package).toString();
    String filename(String id) => id == 'amazon' ? 'amzn' : id;
    const base = 'https://raw.githubusercontent.com/mornyeapp/Mornye-Extension';
    final updates = <String>[];
    final checked = MornyeSources(
      read: (key) async => saved[key],
      write: (key, value) async {
        saved[key] = value;
      },
      directory: () async => directory,
      registryBytes: (uri) {
        expect(uri.toString(), '$base/main/registry-unified.json');
        requests++;
        if (offline) throw const SocketException('offline');
        return registry.future;
      },
      packageBytes: (uri) async {
        expect(
          uri.toString(),
          '$base/main/extensions/${filename(updatable[updates.length])}.sflx',
        );
        return package;
      },
      native: (request) async {
        if (request['op'] == 'list') {
          return [
            for (final item in installed.entries)
              {
                'id': item.key,
                'display_name': item.key,
                'version': '1.2.3',
                'installed_version': item.value,
                if (item.key == 'spotify-web')
                  'rolled_back_from': rolledBackFrom,
                'installed': true,
                'enabled': false,
                'audio': false,
                'sha256': checksum,
                'download_url':
                    '$base/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/extensions/${filename(item.key)}.sflx',
              },
          ];
        }
        if (request['op'] == 'install') {
          final id = request['id'] as String;
          updates.add(id);
          expect(request['update'], {
            'version': registryVersions[id],
            'sha256': checksum,
          });
          installed[id] = registryVersions[id]!;
        }
        return null;
      },
    );
    addTearDown(checked.dispose);
    await Directory('${directory.path}/music-extensions/downloads')
        .create(recursive: true);
    await checked.restore();
    final manual = checked.checkUpdates();
    expect(identical(manual, checked.checkUpdates()), isTrue);
    registry.complete(
      utf8.encode(
        jsonEncode({
          'version': 1,
          'extensions': [
            for (final id in registryVersions.keys)
              {
                'id': id,
                'version': registryVersions[id],
                'runtime': 'javascript',
                'sha256': checksum,
                'min_app_version': id == 'ytmusic-spotiflac'
                    ? '5.6.1'
                    : '5.6.0',
                'download_url': id == 'tidal-web'
                    ? 'https://example.org/evil'
                    : '$base/main/extensions/${filename(id)}.sflx',
              },
          ],
        }),
      ),
    );
    await manual;
    expect(requests, 1);
    expect(updates, updatable);
    expect(checked.enabled, isEmpty);
    expect(checked.updateStatus['spotify-web'], 'Updated to 1.2.4');
    expect(
      checked.updateStatus['soundcloud'],
      'Version 2.0.0 awaits compatibility review',
    );
    expect(checked.updateStatus['bandcamp'], isNull);
    expect(checked.updateStatus['tidal-web'], contains('failed'));
    for (final id in ['qobuz-web', 'amazon', 'deezer']) {
      expect(
        checked.updateStatus[id],
        'Updated to ${registryVersions[id]}',
        reason: id,
      );
    }
    expect(
      checked.updateStatus['ytmusic-spotiflac'],
      'Version 1.3.0 requires Mornye 5.6.1 or later',
    );
    // The native host can roll back lazily during a later provider call.
    rolledBackFrom = '1.2.4';
    installed['spotify-web'] = '1.2.3';
    offline = true;
    await checked.checkUpdates();
    expect(
      checked.extensions.firstWhere((e) => e.id == 'spotify-web').version,
      '1.2.3',
    );
    expect(
      checked.updateStatus['spotify-web'],
      'Previous version restored · update check failed',
    );
    offline = false;
    await checked.checkUpdates();
    expect(
      checked.updateStatus['spotify-web'],
      'Previous version restored · awaiting another release',
    );
    expect(checked.updateStatus['qobuz-web'], 'Up to date');
    expect(updates, updatable);
  });

  test(
    'Registry can recover a failed pin and skips known unsupported packages',
    () async {
      const upstream =
          'https://raw.githubusercontent.com/mornyeapp/Mornye-Extension';
      const revision = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const pins = {
        'spotify-web': '1.1.0',
        'qobuz-web': '1.0.0',
        'soundcloud': '1.1.0',
        'deezer': '2.0.0',
      };
      final installed = {for (final id in pins.keys) id: '1.0.0'};
      final registryVersions = {
        'spotify-web': '1.2.0',
        'qobuz-web': '1.1.0',
        'soundcloud': '1.1.0',
        'deezer': '2.1.0',
      };
      final downloads = <String>[];
      final installs = <String>[];
      List<int> archive(String id, String version) =>
          utf8.encode('$id $version');
      String digest(String id, String version) =>
          sha256.convert(archive(id, version)).toString();
      await Directory('${directory.path}/music-extensions/downloads')
          .create(recursive: true);
      final checked = MornyeSources(
        directory: () async => directory,
        read: (key) async => saved[key],
        write: (key, value) async {
          saved[key] = value;
        },
        packageBytes: (uri) async {
          final id = uri.pathSegments.last.split('.').first;
          final version = uri.pathSegments[2] == 'main'
              ? registryVersions[id]!
              : pins[id]!;
          downloads.add('$id $version');
          return archive(id, version);
        },
        registryBytes: (_) async => utf8.encode(
          jsonEncode({
            'version': 1,
            'extensions': [
              for (final entry in registryVersions.entries)
                {
                  'id': entry.key,
                  'version': entry.value,
                  'runtime': 'javascript',
                  'sha256': digest(entry.key, entry.value),
                  'min_app_version': '5.6.0',
                  'download_url': '$upstream/main/extensions/${entry.key}.sflx',
                },
            ],
          }),
        ),
        native: (request) async {
          if (request['op'] == 'list') {
            return [
              for (final id in pins.keys)
                {
                  'id': id,
                  'display_name': id,
                  'version': pins[id],
                  'installed_version': installed[id],
                  'installed': true,
                  'enabled': true,
                  'sha256': digest(id, pins[id]!),
                  'download_url': '$upstream/$revision/extensions/$id.sflx',
                },
            ];
          }
          if (request['op'] == 'install') {
            final id = request['id'] as String;
            final update = request['update'] as Map?;
            if (update == null) throw const MornyeHostException('Pin rejected');
            final version = update['version'] as String;
            installs.add('$id $version');
            if (id == 'qobuz-web' && version == '1.1.0') {
              throw const MornyeHostException(
                'unsupported_shared_device_verification',
              );
            }
            installed[id] = version;
          }
          return null;
        },
      );
      addTearDown(checked.dispose);
      await checked.restore();
      await checked.checkUpdates();
      expect(installs, ['spotify-web 1.2.0', 'qobuz-web 1.1.0']);
      expect(checked.updateStatus['spotify-web'], 'Updated to 1.2.0');
      expect(
        checked.updateStatus['qobuz-web'],
        contains('requires shared device verification'),
      );
      expect(installed['qobuz-web'], '1.0.0');
      for (final id in ['soundcloud', 'deezer']) {
        expect(checked.updateStatus[id], 'Update failed · retry available');
        expect(installed[id], '1.0.0');
      }

      await checked.checkUpdates();
      expect(downloads.where((e) => e == 'qobuz-web 1.1.0'), hasLength(1));
      expect(installs, ['spotify-web 1.2.0', 'qobuz-web 1.1.0']);
      expect(
        checked.updateStatus['qobuz-web'],
        contains('requires shared device verification'),
      );

      registryVersions['qobuz-web'] = '1.1.1';
      await checked.checkUpdates();
      expect(installs, [
        'spotify-web 1.2.0',
        'qobuz-web 1.1.0',
        'qobuz-web 1.1.1',
      ]);
      expect(checked.updateStatus['qobuz-web'], 'Updated to 1.1.1');
    },
  );

  for (final alreadyChecking in [true, false]) {
    test(
      'A newly installed provider checks for updates (active check: $alreadyChecking)',
      () async {
        final package = utf8.encode('test provider');
        final checksum = sha256.convert(package).toString();
        const upstream =
            'https://raw.githubusercontent.com/mornyeapp/Mornye-Extension';
        const revision = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
        var registryRequests = 0;
        final currentRequest = Completer<List<int>>();
        final installRequestStarted = Completer<void>();
        final installRequest = Completer<List<int>>();
        final versions = <String, String>{
          if (alreadyChecking) 'soundcloud': '1.0.0',
        };
        final installs = <String>[];
        await Directory('${directory.path}/music-extensions/downloads')
            .create(recursive: true);
        final checked = MornyeSources(
          directory: () async => directory,
          read: (key) async => saved[key],
          write: (key, value) async {
            saved[key] = value;
          },
          packageBytes: (_) async => package,
          registryBytes: (_) {
            registryRequests++;
            if (alreadyChecking && registryRequests == 1) {
              return currentRequest.future;
            }
            installRequestStarted.complete();
            return installRequest.future;
          },
          native: (request) async {
            if (request['op'] == 'list') {
              return [
                for (final id in ['soundcloud', 'spotify-web', 'deezer'])
                  {
                    'id': id,
                    'display_name': id,
                    'version': '1.0.0',
                    'installed_version': versions[id],
                    'installed': versions.containsKey(id),
                    'enabled': versions.containsKey(id),
                    'sha256': checksum,
                    'download_url': '$upstream/$revision/extensions/$id.sflx',
                  },
              ];
            }
            if (request['op'] == 'install') {
              final id = request['id'] as String;
              final update = request['update'] as Map?;
              installs.add(id);
              versions[id] = (update?['version'] as String?) ?? '1.0.0';
            }
            return null;
          },
        );
        addTearDown(checked.dispose);
        await checked.restore();
        final initialCheck = checked.checkUpdates();
        if (!alreadyChecking) await initialCheck;
        await checked.install(
          checked.extensions.firstWhere((e) => e.id == 'spotify-web'),
        );
        expect(checked.error, isNull);
        expect(checked.selected, 'spotify-web');
        expect(checked.checkingUpdates, isTrue);
        if (alreadyChecking) {
          expect(registryRequests, 1);
          expect(installs, ['spotify-web']);
          currentRequest.completeError(const SocketException('offline'));
          await initialCheck;
        }
        await installRequestStarted.future;
        final automatic = checked.checkUpdates();
        installRequest.complete(
          utf8.encode(
            jsonEncode({
              'version': 1,
              'extensions': [
                for (final id in ['soundcloud', 'spotify-web', 'deezer'])
                  {
                    'id': id,
                    'version': '1.1.0',
                    'runtime': 'javascript',
                    'sha256': checksum,
                    'min_app_version': '5.6.0',
                    'download_url': '$upstream/main/extensions/$id.sflx',
                  },
              ],
            }),
          ),
        );
        await automatic;
        expect(registryRequests, alreadyChecking ? 2 : 1);
        expect(installs, ['spotify-web', 'spotify-web']);
        expect(checked.updateStatus['spotify-web'], 'Updated to 1.1.0');
        expect(checked.updateStatus['deezer'], isNull);
        if (alreadyChecking) {
          expect(checked.updateStatus['soundcloud'], contains('failed'));
        }
      },
      timeout: const Timeout(Duration(seconds: 5)),
    );
  }

  for (final canUpdate in [true, false]) {
    test(
      'Tidal stays usable during background update (success: $canUpdate)',
      () async {
        final downloadStarted = Completer<void>();
        final package = Completer<List<int>>();
        final updated = Completer<void>();
        final root = await Directory(
          '${directory.path}/music-extensions/downloads',
        ).create(recursive: true);
        const choiceKey = 'hyperstream.mornye.choices.v1';
        const preference = '{"catalog":"tidal-web","audio":"tidal-web"}';
        saved[choiceKey] = preference;
        final bytes = utf8.encode('verified fixture package');
        var installedVersion = '1.2.14';
        final tidalSources = MornyeSources(
          directory: () async => directory,
          read: (key) async => saved[key],
          write: (key, value) async {
            saved[key] = value;
          },
          registryBytes: (_) async => throw const SocketException('offline'),
          packageBytes: (_) {
            downloadStarted.complete();
            return package.future;
          },
          native: (request) async {
            final operation = request['op'] as String;
            operations.add(operation);
            if (operation == 'list') {
              return [
                {
                  'id': 'tidal-web',
                  'display_name': 'Tidal',
                  'version': '1.2.19',
                  'installed_version': installedVersion,
                  'download_url': 'https://example.test/tidal.sflx',
                  'sha256': sha256.convert(bytes).toString(),
                  'audio': true,
                  'installed': true,
                  'enabled': true,
                },
              ];
            }
            if (operation == 'install') {
              expect(
                await File(request['path'] as String).readAsBytes(),
                bytes,
              );
              installedVersion = '1.2.19';
            }
            return null;
          },
        );
        addTearDown(tidalSources.dispose);
        tidalSources.addListener(() {
          if (tidalSources.extensions.singleOrNull?.version == '1.2.19' &&
              !updated.isCompleted) {
            updated.complete();
          }
        });
        await tidalSources.restore();
        await downloadStarted.future;
        expect(tidalSources.extensions.single.version, '1.2.14');
        expect(tidalSources.has('tidal-web'), isTrue);
        expect(tidalSources.selected, 'tidal-web');
        expect(tidalSources.audioProvider, 'tidal-web');
        expect(tidalSources.busy, isNull);
        if (canUpdate) {
          package.complete(bytes);
          await updated.future;
          expect(tidalSources.extensions.single.updateAvailable, isFalse);
          expect(operations, ['init', 'list', 'install', 'list']);
        } else {
          package.completeError(const SocketException('offline'));
          // Wait for the failed attempt to release its staging directory.
          for (
            var attempt = 0;
            attempt < 100 && !await root.list().isEmpty;
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          expect(await root.list().isEmpty, isTrue);
          expect(tidalSources.extensions.single.version, '1.2.14');
          expect(tidalSources.error, isNull);
          expect(operations, ['init', 'list']);
        }
        expect(saved[choiceKey], preference);
        expect(tidalSources.selected, 'tidal-web');
        expect(tidalSources.audioProvider, 'tidal-web');
      },
      timeout: const Timeout(Duration(seconds: 5)),
    );
  }

  for (final (detail, message) in [
    ('request timed out', 'took too long'),
    ('HTTP 429', 'limiting requests'),
    ('HTTP 503', 'temporarily unavailable'),
    ('HTTP 403', 'rejected access'),
    ('HTTP 404', 'could not provide this recording'),
    ('unexpected response', 'could not complete this request'),
  ]) {
    test('Qobuz reports a safe message for $detail', () async {
      providerFailure = '$detail https://example.test/audio?token=synthetic';
      rejectPending = true;
      await expectLater(
        sources.execute({
          'op': 'resolve',
          'id': 'qobuz-web',
          'method': 'hyperstreamResolve',
        }),
        throwsA(
          isA<SourceException>()
              .having((error) => error.message, 'provider', contains('Qobuz'))
              .having((error) => error.message, 'reason', contains(message))
              .having(
                (error) => error.retryable,
                'automatic retry',
                !['HTTP 429', 'HTTP 403', 'HTTP 404'].contains(detail),
              )
              .having(
                (error) => error.message,
                'sanitized text',
                allOf(
                  isNot(contains('example.test')),
                  isNot(contains('token=synthetic')),
                  isNot(contains('pending request failure')),
                ),
              ),
        ),
      );
      final report = diagnostics.report();
      final events =
          (jsonDecode(report) as Map<String, dynamic>)['events']
              as List<dynamic>;
      expect(events.last, containsPair('stage', 'resolve'));
      expect(events.last, containsPair('outcome', 'failed'));
      expect(events.last, containsPair('source', 'Qobuz'));
      expect(report, isNot(contains('example.test')));
    });
  }

  for (final origin in AvailabilityFailureOrigin.values) {
    test(
      'resolver failures preserve $origin without private details',
      () async {
        const detail = 'synthetic-private-value';
        switch (origin) {
          case AvailabilityFailureOrigin.providerResponse:
            structuredFailure = {'success': false, 'error': detail};
          case AvailabilityFailureOrigin.sessionPreflight:
            providerFailure = 'signed-session-preflight: $detail';
          case AvailabilityFailureOrigin.hostCall:
            providerFailure = detail;
        }
        await expectLater(
          sources.execute({
            'op': 'call',
            'id': 'qobuz-web',
            'method': 'hyperstreamResolve',
          }),
          throwsA(
            isA<SourceException>().having(
              (e) => e.failureOrigin,
              'origin',
              origin,
            ),
          ),
        );
        final report = diagnostics.report();
        expect(report, isNot(contains(detail)));
        final failed = (jsonDecode(report)['events'] as List).last as Map;
        expect(failed['failure_origin'], origin.name);
        expect(failed.containsKey('availability_failure_origin'), isFalse);
      },
    );
  }

  test('exhausted Qobuz audio providers stop automatic retries', () async {
    providerFailure =
        'All Qobuz download providers failed: HTTP 503; '
        'HTTP 429 https://example.test/audio?token=synthetic';
    await expectLater(
      sources.execute({
        'op': 'call',
        'id': 'qobuz-web',
        'method': 'hyperstreamResolve',
      }),
      throwsA(
        isA<SourceException>()
            .having((error) => error.retryable, 'automatic retry', isFalse)
            .having(
              (error) => error.facts?.reasons,
              'facts',
              contains('all-audio-providers-failed'),
            )
            .having((error) => error.facts?.httpStatuses, 'HTTP statuses', [
              429,
              503,
            ]),
      ),
    );
    expect(diagnostics.report(), isNot(contains('token=synthetic')));
  });

  test(
    'native Qobuz response correlates and classifies provider attempts',
    () async {
      const trackId = 'synthetic-private-track-id';
      structuredFailure = {
        'success': false,
        'error_message': 'All Qobuz download providers failed',
        'provider_failures': [
          {
            'candidate': 1,
            'quality': '6',
            'message': 'HTTP 503 for https://example.test/?token=synthetic',
            'code': 'PROVIDER_UNAVAILABLE',
            'retry_mode': 'new_ticket',
          },
        ],
      };
      await expectLater(
        sources.execute({
          'op': 'call',
          'id': 'qobuz-web',
          'method': 'hyperstreamResolve',
          'args': [trackId, 'LOSSLESS'],
        }),
        throwsA(
          isA<SourceException>()
              .having((error) => error.retryable, 'automatic retry', isFalse)
              .having(
                (error) => error.facts?.reasons,
                'facts',
                contains('provider-unavailable'),
              ),
        ),
      );
      final report = diagnostics.report();
      final events =
          (jsonDecode(report) as Map<String, dynamic>)['events'] as List;
      final started = events.first as Map;
      final failed = events.last as Map;
      expect(started['outcome'], 'started');
      expect(failed['outcome'], 'failed');
      expect(failed['recording'], isA<int>());
      expect(failed['operation'], isA<int>());
      expect(started['recording'], failed['recording']);
      expect(started['operation'], failed['operation']);
      expect(failed['method'], 'hyperstreamResolve');
      expect(failed['provider_failures'], [
        {
          'candidate': 1,
          'quality': '6',
          'code': 'PROVIDER_UNAVAILABLE',
          'retry_mode': 'new_ticket',
          'reasons': ['upstream-service-error', 'provider-unavailable'],
          'http_status': [503],
        },
      ]);
      for (final value in [trackId, 'example.test', 'token=synthetic']) {
        expect(report, isNot(contains(value)));
      }
    },
  );

  test(
    'structured download failure supplies safe facts to diagnostics',
    () async {
      structuredFailure = {
        'success': false,
        'error_message': 'HTTP 503 for https://example.test/?token=synthetic',
      };
      await expectLater(
        sources.execute({
          'op': 'download',
          'id': 'qobuz-web',
          'method': 'hyperstreamDownload',
        }),
        throwsA(
          isA<SourceException>().having(
            (error) => error.message,
            'message',
            contains('temporarily unavailable'),
          ),
        ),
      );
      final report = diagnostics.report();
      final events =
          (jsonDecode(report) as Map<String, dynamic>)['events']
              as List<dynamic>;
      expect(events.last, containsPair('stage', 'download'));
      expect(events.last, containsPair('failure_origin', 'providerResponse'));
      expect(events.last, containsPair('outcome', 'failed'));
      expect(events.last, containsPair('http_status', [503]));
      expect(report, isNot(contains('example.test')));
    },
  );
}
