import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/models/source_reference.dart';

void main() {
  test('saved grouped recordings retain provider-prefixed catalog IDs', () {
    const metadata = (title: 'Song', artist: 'Artist', durationMs: 180000);
    const source = SourceReference(
      sourceId: 'mornye:soundcloud',
      trackId: '123',
      isrc: 'USAAA2400001',
      catalogMetadata: metadata,
    );
    final valid = [
      ('mornye:tidal-web', 'tidal:7'),
      ('mornye:qobuz-web', 'qobuz:456'),
      ('mornye:qobuz-web', 'qobuz:${List.filled(64, '4').join()}'),
      ('mornye:deezer', 'legacy-id_32'),
    ];
    final invalid = [
      ('mornye:tidal-web', 'qobuz:1'),
      ('mornye:qobuz-web', 'tidal:1'),
      ('mornye:deezer', 'tidal:1'),
      ('mornye:tidal-web', 'tidal:'),
      ('mornye:tidal-web', 'tidal:-123'),
      ('mornye:tidal-web', 'tidal:123/1'),
      ('mornye:tidal-web', 'tidal:123\n'),
      ('mornye:qobuz-web', 'qobuz:１２３'),
      ('mornye:qobuz-web', 'qobuz:${List.filled(65, '4').join()}'),
      ('tidal-web', 'tidal:123'),
      ('mornye:tidal-web.example', '123'),
    ];
    SourceReference reference((String, String) alternate) => SourceReference(
      sourceId: alternate.$1,
      trackId: alternate.$2,
      isrc: source.isrc,
      catalogMetadata: metadata,
    );
    final grouped = source.withAlternates(valid.map(reference).toList());
    final saved = grouped.toJson();
    expect(saved['alternateRecordings'], [
      for (final (provider, id) in valid) {'sourceId': provider, 'trackId': id},
    ]);
    final restored = SourceReference.fromJson(saved, catalogMetadata: metadata);
    expect(restored.playbackSelectionKey, grouped.playbackSelectionKey);

    for (final alternate in invalid) {
      expect(
        source.withAlternates([
          reference(alternate),
        ]).toJson()['alternateRecordings'],
        isEmpty,
        reason: alternate.toString(),
      );
    }
    final restoredWithUntrustedRows = SourceReference.fromJson({
      ...saved,
      'alternateRecordings': [
        for (final (provider, id) in [valid.first, ...invalid])
          {'sourceId': provider, 'trackId': id},
      ],
    }, catalogMetadata: metadata);
    expect(
      restoredWithUntrustedRows.alternates.map(
        (ref) => (ref.sourceId, ref.trackId),
      ),
      [valid.first],
    );
  });

  test('provider media IDs strip only the matching numeric prefix', () {
    expect(providerMediaId('tidal-web', 'tidal:123'), '123');
    expect(providerMediaId('qobuz-web', 'qobuz:456'), '456');
    expect(providerMediaId('tidal-web', '123'), '123');
    expect(providerMediaId('qobuz-web', 'tidal:123'), 'tidal:123');
    expect(providerMediaId('tidal-web', 'tidal:123/4'), 'tidal:123/4');
  });
}
