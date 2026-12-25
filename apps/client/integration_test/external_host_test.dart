import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:external_host/external_host.dart';
import 'package:hyperstream_client/services/external_sources.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('packaged native host initializes across Dart isolates', (
    tester,
  ) async {
    final root = await Directory.systemTemp.createTemp(
      'hyperstream-host-integration-',
    );
    final storage = <String, String>{};
    final sources = MornyeSources(
      directory: () async => root,
      read: (key) async => storage[key],
      write: (key, value) async {
        storage[key] = value;
      },
    );
    addTearDown(sources.dispose);
    await sources.restore();
    expect(sources.error, isNull);
    final catalog = await callMornye({'op': 'list'}) as List;
    const versions = {
      'spotify-web': '1.10.9',
      'qobuz-web': '1.2.33',
      'tidal-web': '1.2.25',
      'soundcloud': '1.0.16',
      'ytmusic-spotiflac': '2.4.10',
      'bandcamp': '1.0.0',
      'amazon': '2.3.26',
      'deezer': '1.3.15',
    };
    expect({for (final e in catalog) e['id']: e['version']}, versions);
    expect(catalog.every((e) => e['installed'] == false), true);
    const catalogs = {'spotify-web', 'amazon', 'deezer'};
    const signedProviders = {'amazon', 'deezer', 'qobuz-web', 'tidal-web'};
    expect(sources.extensions.length, versions.length);
    for (final extension in sources.extensions) {
      final id = extension.id;
      expect(extension.version, versions[id]);
      expect(extension.enabled, isFalse);
      expect(extension.audio, !catalogs.contains(id));
      expect(extension.requiresVerification, signedProviders.contains(id));
    }
    final bandcamp = sources.extensions.singleWhere((e) => e.id == 'bandcamp');
    expect(bandcamp.enabled, isFalse);
    await sources.install(bandcamp);
    expect(sources.error, isNull);
    expect(sources.has('bandcamp'), isTrue);
    final settings = await callMornye({'op': 'settings', 'id': 'bandcamp'});
    expect(
      (settings['fields'] as List).singleWhere(
        (f) => f['key'] == 'password',
      )['secret'],
      isTrue,
    );
    await sources.setEnabled('bandcamp', false);
    expect(sources.has('bandcamp'), isFalse);
    await sources.setEnabled('bandcamp', true);
    expect(sources.has('bandcamp'), isTrue);
    await expectLater(
      callMornye({'op': 'enable', 'id': '../escape', 'enabled': true}),
      throwsA(isA<MornyeHostException>()),
    );
    // The process-global Rust environment owns open encrypted-store handles;
    // its synthetic temp directory is left for OS temporary-file cleanup.
  });
}
