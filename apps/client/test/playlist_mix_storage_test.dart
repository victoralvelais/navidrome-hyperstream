import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperstream_client/models/library.dart';
import 'package:hyperstream_client/services/playlist_mix.dart';

const _targetJson = {'id': 'next', 'title': 'Next', 'duration': 180};

void main() {
  test('reads an older global link without a cue or source snapshot', () {
    final mix = AccountMix.fromJson({
      'playlists': <String, dynamic>{},
      'links': {
        'previous': [
          {'target': _targetJson, 'percent': 37},
        ],
      },
    });

    final link = mix.links['previous']!.single;
    expect(link.target.id, 'next');
    expect(link.percent, 37);
    expect(link.cue, isNull);
    expect(link.toJson().containsKey('cue'), isFalse);
    expect(mix.sources, isEmpty);
  });

  test('reads and preserves a two-value strict cue as a hard cut', () {
    final mix = PlaylistMix.fromJson({
      'strict': true,
      'connections': false,
      'order': ['previous', 'next'],
      'cues': {
        '["previous","next"]': [45000, 1200],
      },
    });

    expect(mix.strict, isTrue);
    expect(mix.connections, isFalse);
    expect(mix.order, ['previous', 'next']);
    final cue = mix.cues[mix.pair('previous', 'next')]!;
    expect(cue.exitMs, 45000);
    expect(cue.entryMs, 1200);
    expect(cue.fadeMs, 0);
    expect(cue.toJson(), [45000, 1200]);
  });

  test('round-trips cue settings and probability endpoints through JSON', () {
    final target = Track.fromJson(_targetJson);
    final mix = AccountMix();
    final playlist = mix.playlist('list');
    final pair = playlist.pair('previous', 'next');
    playlist.cues[pair] = const TransitionCue(90000, 2100, 3500);
    mix.links['previous'] = [
      TrackConnection(target, 0, const TransitionCue(88000, 450, 2400)),
      TrackConnection(target, 36, const TransitionCue(null, 0, 6000)),
      TrackConnection(target, 100, const TransitionCue(null, 0)),
    ];

    final restored = AccountMix.fromJson(
      jsonDecode(jsonEncode(mix.toJson())) as Map<String, dynamic>,
    );

    expect(restored.playlist('list').cues[pair]!.toJson(), [90000, 2100, 3500]);
    final links = restored.links['previous']!;
    expect(links.map((link) => link.percent), [0, 36, 100]);
    expect(links[0].cue!.toJson(), [88000, 450, 2400]);
    expect(links[1].cue!.exitMs, isNull);
    expect(links[1].cue!.toJson(), [null, 0, 6000]);
    expect(links[2].cue, isNull);
  });

  test('ignores malformed cue values while keeping valid saved settings', () {
    final malformedCues = <String, dynamic>{
      'not a list': '8000,0',
      'too short': [8000],
      'too long': [8000, 0, 0, 0],
      'wrong exit type': [8000.5, 0],
      'wrong entry type': [8000, '0'],
      'wrong fade type': [8000, 0, null],
      'nonpositive exit': [0, 0],
      'negative entry': [8000, -1],
      'negative fade': [8000, 0, -1],
      'excessive fade': [8000, 0, kMaxCrossfadeMs + 1],
    };
    final mix = AccountMix.fromJson({
      'playlists': {
        'list': {
          'strict': true,
          'order': ['previous', 'next'],
          'cues': {
            ...malformedCues,
            'valid': [null, 100, 0],
          },
        },
      },
      'links': {
        'previous': [
          for (final malformed in malformedCues.values)
            {'target': _targetJson, 'percent': 60, 'cue': malformed},
        ],
      },
    });

    final cues = mix.playlist('list').cues;
    expect(cues.keys, ['valid']);
    expect(cues['valid']!.toJson(), [null, 100]);
    expect(mix.links['previous'], hasLength(malformedCues.length));
    expect(
      mix.links['previous']!.map((link) => link.cue),
      everyElement(isNull),
    );
  });
}
