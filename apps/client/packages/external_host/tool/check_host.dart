import 'dart:convert';
import 'dart:io';

import 'package:external_host/external_host.dart';

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp(
    'hyperstream-native-check-',
  );
  await callMornye({
    'op': 'init',
    'root': root.path,
    'key': base64Encode(List<int>.filled(32, 9)),
  });
  final catalog = await callMornye({'op': 'list'}) as List;
  const providers = {
    'spotify-web': '1.10.9',
    'qobuz-web': '1.2.31',
    'tidal-web': '1.2.23',
    'soundcloud': '1.0.16',
    'ytmusic-spotiflac': '2.4.10',
    'bandcamp': '1.0.0',
    'amazon': '2.3.24',
    'deezer': '1.3.13',
  };
  if (catalog.length != providers.length ||
      catalog.any(
        (e) => providers[e['id']] != e['version'] || e['installed'] != false,
      )) {
    throw StateError('Unexpected native provider catalog');
  }
  try {
    await callMornye({'op': 'enable', 'id': '../escape', 'enabled': true});
    throw StateError('Host accepted an invalid provider');
  } on MornyeHostException {
    // Expected: also checks error serialization across isolate boundaries.
  }
  stdout.writeln(
    'Native extension host: ${catalog.length} providers, FFI and isolation checks passed.',
  );
}
