import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/library.dart';
import 'navidrome_client.dart';

String mixTrackId(Track track) =>
    jsonEncode([track.source?.sourceId, track.source?.trackId ?? track.id]);

/// A Song Transition: when [percent] wins its single draw for a queued
/// occurrence of the source song, [target] is queued next and played with the
/// optional [cue] (exit, entry and crossfade). Stored as a "link" for
/// compatibility with saved Track connections.
class TrackConnection {
  const TrackConnection(this.target, this.percent, [this.cue]);
  final Track target;
  final int percent;
  final TransitionCue? cue;

  Map<String, dynamic> toJson() => {
    'percent': percent,
    'target': _trackJson(target),
    if (cue != null && !cue!.isDefault) 'cue': cue!.toJson(),
  };
}

Map<String, dynamic> _trackJson(Track track) => {
  'id': track.id,
  'title': track.title,
  'artist': track.artist,
  'album': track.album,
  'duration': track.duration.inSeconds,
  'coverArt': track.coverArt,
  'albumId': track.albumId,
  'albumArtist': track.albumArtist,
  'suffix': track.container,
  'bitRate': track.bitRate,
  'starred': track.starred ? true : null,
  'source': track.source?.toJson(),
};

/// Default overlap offered by the Song Transitions editor. Saved transitions
/// without a crossfade (including every cue saved before crossfades existed)
/// remain hard cuts.
const kDefaultCrossfadeMs = 6000;
const kMaxCrossfadeMs = 12000;

class TransitionCue {
  const TransitionCue(this.exitMs, this.entryMs, [this.fadeMs = 0]);

  /// Where the outgoing song stops, in its own timeline; null plays it to the end.
  final int? exitMs;

  /// Where the incoming song starts, in its own timeline.
  final int entryMs;

  /// Length of the audible overlap ending at [exitMs]; 0 is a hard cut.
  final int fadeMs;

  bool get isDefault => exitMs == null && entryMs == 0 && fadeMs == 0;

  bool fits(Track from, Track to) =>
      (exitMs == null ||
          exitMs! > 0 && exitMs! <= from.duration.inMilliseconds) &&
      entryMs >= 0 &&
      (entryMs == 0 || entryMs < to.duration.inMilliseconds) &&
      fadeMs >= 0 &&
      fadeMs <= kMaxCrossfadeMs;

  List<int?> toJson() => [exitMs, entryMs, if (fadeMs > 0) fadeMs];

  /// Reads `[exit, entry]` (older saves) and `[exit|null, entry, fade]`.
  static TransitionCue? fromJson(Object? value) {
    if (value is! List || value.length < 2 || value.length > 3) return null;
    final exit = value[0], entry = value[1];
    final fade = value.length > 2 ? value[2] : 0;
    if ((exit != null && exit is! int) || entry is! int || fade is! int) {
      return null;
    }
    if (entry < 0 || fade < 0 || fade > kMaxCrossfadeMs) return null;
    if (exit != null && exit <= 0) return null;
    return TransitionCue(exit as int?, entry, fade);
  }
}

class PlaylistMix {
  bool strict = false;
  bool connections = true;
  List<String> order = [];
  final cues = <String, TransitionCue>{};

  // Stable keys distinguish repeated appearances of the same recording.
  Map<String, Track> entries(List<Track> tracks) {
    final occurrences = <String, int>{};
    final entries = <String, Track>{};
    for (final track in tracks) {
      final id = mixTrackId(track);
      final occurrence = occurrences.update(
        id,
        (n) => n + 1,
        ifAbsent: () => 0,
      );
      entries[jsonEncode([id, occurrence])] = track;
    }
    return entries;
  }

  List<String> sequence(Map<String, Track> entries) =>
      {...order.where(entries.containsKey), ...entries.keys}.toList();

  String pair(String a, String b) => jsonEncode([a, b]);
  Map<String, dynamic> toJson() => {
    'strict': strict,
    'connections': connections,
    'order': order,
    'cues': cues.map((k, v) => MapEntry(k, v.toJson())),
  };

  PlaylistMix();
  PlaylistMix.fromJson(Map<String, dynamic> data) {
    strict = data['strict'] == true;
    connections = data['connections'] != false;
    order = List<String>.from(data['order'] as List);
    for (final e in (data['cues'] as Map<String, dynamic>).entries) {
      final cue = TransitionCue.fromJson(e.value);
      if (cue != null) cues[e.key] = cue;
    }
  }
}

class AccountMix {
  final playlists = <String, PlaylistMix>{};
  final links = <String, List<TrackConnection>>{};
  final sources = <String, Track>{};
  PlaylistMix playlist(String id) => playlists.putIfAbsent(id, PlaylistMix.new);
  AccountMix();
  AccountMix.fromJson(Map<String, dynamic> data) {
    for (final e in (data['sources'] as Map<String, dynamic>? ?? {}).entries) {
      sources[e.key] = Track.fromJson(
        e.value as Map<String, dynamic>,
        saved: true,
      );
    }
    for (final e in (data['playlists'] as Map<String, dynamic>).entries) {
      playlists[e.key] = PlaylistMix.fromJson(e.value as Map<String, dynamic>);
    }
    for (final e in (data['links'] as Map<String, dynamic>).entries) {
      links[e.key] = [
        for (final item in e.value as List)
          if (item['percent'] is int &&
              item['percent'] >= 0 &&
              item['percent'] <= 100)
            TrackConnection(
              Track.fromJson(
                item['target'] as Map<String, dynamic>,
                saved: true,
              ),
              item['percent'] as int,
              TransitionCue.fromJson(item['cue']),
            ),
      ];
    }
  }
  Map<String, dynamic> toJson() => {
    'sources': sources.map((k, v) => MapEntry(k, _trackJson(v))),
    'playlists': playlists.map((k, v) => MapEntry(k, v.toJson())),
    'links': links.map(
      (k, v) => MapEntry(k, [for (final link in v) link.toJson()]),
    ),
  };
}

class MixStore {
  MixStore({this.persist});
  final Future<void> Function(String)? persist;
  final _accounts = <String, AccountMix>{};
  Future<void> _pending = Future.value();
  String? notice;

  /// Set by the playback service when this device can overlap two songs.
  bool crossfadeSupported = false;

  AccountMix forClient(NavidromeClient client) {
    final key = sha256
        .convert(
          utf8.encode(jsonEncode([client.baseUri.toString(), client.username])),
        )
        .toString();
    return _accounts.putIfAbsent(key, AccountMix.new);
  }

  static Future<MixStore> load() async {
    const key = 'hyperstream.playlist-mix.v1';
    try {
      final prefs = SharedPreferencesAsync();
      final raw = await prefs
          .getString(key)
          .timeout(const Duration(seconds: 3));
      final store = MixStore(persist: (v) => prefs.setString(key, v));
      if (raw != null) {
        for (final e in (jsonDecode(raw) as Map<String, dynamic>).entries) {
          store._accounts[e.key] = AccountMix.fromJson(
            e.value as Map<String, dynamic>,
          );
        }
      }
      return store;
    } on Object {
      return MixStore()
        ..notice = 'Saved mixes are unavailable. Edits apply to this session.';
    }
  }

  Future<void> save() {
    if (persist == null) return Future.value();
    final json = jsonEncode(_accounts.map((k, v) => MapEntry(k, v.toJson())));
    return _pending = _pending.then((_) async {
      try {
        await persist!(json);
        notice = null;
      } on Object {
        notice = 'Mix changes could not be saved on this device.';
      }
    });
  }
}
