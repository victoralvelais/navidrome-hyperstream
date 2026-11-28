import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/services/audio_file_share.dart';

List<int> _ascii(String value, [int pad = 0]) => [
  ...value.codeUnits,
  ...List.filled(pad, 0),
];

void main() {
  test('names shared audio by the format its bytes contain', () {
    expect(audioSuffixFromHeader(_ascii('fLaC', 8)), 'flac');
    expect(audioSuffixFromHeader(_ascii('ID3', 8)), 'mp3');
    expect(audioSuffixFromHeader([0xFF, 0xFB, 0x90, 0x64]), 'mp3');
    expect(audioSuffixFromHeader([0xFF, 0xF1, 0x50, 0x80]), 'aac');
    expect(
      audioSuffixFromHeader([0, 0, 0, 0x20, ..._ascii('ftypM4A ')]),
      'm4a',
    );
    expect(audioSuffixFromHeader(_ascii('RIFF\x00\x00\x00\x00WAVE')), 'wav');
    expect(audioSuffixFromHeader(_ascii('FORM\x00\x00\x00\x00AIFF')), 'aiff');
    final ogg = List<int>.filled(40, 0)..setAll(0, 'OggS'.codeUnits);
    expect(audioSuffixFromHeader(ogg), 'ogg');
    ogg.setAll(28, 'OpusHead'.codeUnits);
    expect(audioSuffixFromHeader(ogg), 'opus');
    expect(
      audioSuffixFromHeader([
        0x1A,
        0x45,
        0xDF,
        0xA3,
        ..._ascii('\x42\x82webm'),
      ]),
      'webm',
    );
    expect(audioSuffixFromHeader(_ascii('{"error":1}')), isNull);
    expect(audioSuffixFromHeader(const []), isNull);
  });

  test(
    'renames a mislabeled file and keeps unknown content unchanged',
    () async {
      final directory = await Directory.systemTemp.createTemp('suffix-');
      addTearDown(() => directory.delete(recursive: true));
      final mislabeled = await File('${directory.path}/Artist - Song.flac')
          .writeAsBytes(_ascii('ID3', 32));
      final renamed = await matchAudioExtension(mislabeled);
      expect(renamed.path, endsWith('Artist - Song.mp3'));
      expect(await renamed.exists(), isTrue);

      final unknown = await File('${directory.path}/Other.flac')
          .writeAsBytes(List.filled(32, 7));
      expect((await matchAudioExtension(unknown)).path, unknown.path);

      // Already correct: same file, no rename.
      final correct = await File('${directory.path}/Right.flac')
          .writeAsBytes(_ascii('fLaC', 32));
      expect((await matchAudioExtension(correct)).path, correct.path);
    },
  );

  test('a dot in a directory name is not treated as an extension', () async {
    final root = await Directory.systemTemp.createTemp('suffix-');
    addTearDown(() => root.delete(recursive: true));
    final directory = await Directory('${root.path}/track.v2').create();
    final bare = await File('${directory.path}/Audio')
        .writeAsBytes(_ascii('OggS', 40));
    final renamed = await matchAudioExtension(bare);
    expect(renamed.path, '${directory.path}/Audio.ogg');
    expect(await renamed.exists(), isTrue);
    expect(await Directory('${root.path}/track.v2').exists(), isTrue);
  });

  test('short and empty files are read safely', () async {
    final directory = await Directory.systemTemp.createTemp('suffix-');
    addTearDown(() => directory.delete(recursive: true));
    final empty = await File('${directory.path}/Empty.flac').writeAsBytes([]);
    expect((await matchAudioExtension(empty)).path, empty.path);
    final oneByte = await File('${directory.path}/One.flac')
        .writeAsBytes([0xFF]);
    expect((await matchAudioExtension(oneByte)).path, oneByte.path);
    // A 3-byte ID3 tag is enough to recognise MP3.
    final tiny = await File('${directory.path}/Tiny.flac')
        .writeAsBytes(_ascii('ID3'));
    expect((await matchAudioExtension(tiny)).path, endsWith('Tiny.mp3'));
    // Truncated headers must not index past the end.
    expect(audioSuffixFromHeader(_ascii('Ogg')), isNull);
    expect(audioSuffixFromHeader(_ascii('RIFF\x00\x00')), isNull);
    expect(audioSuffixFromHeader([0x1A, 0x45, 0xDF]), isNull);
    expect(audioSuffixFromHeader(_ascii('OggS', 10)), 'ogg');
  });
}
