import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/library.dart';
import 'navidrome_client.dart';

String mixTrackId(Track track) =>
    jsonEncode([track.source?.sourceId, track.source?.trackId ?? track.id]);

class TrackConnection {
  const TrackConnection(this.target, this.percent);
  final Track target;
  final int percent;

  Map<String, dynamic> toJson() => {
    'percent': percent,
    'target': _trackJson(target),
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

class TransitionCue {
  const TransitionCue(this.exitMs, this.entryMs);
  final int exitMs;
  final int entryMs;
  bool fits(Track from, Track to) =>
      exitMs > 0 &&
      exitMs <= from.duration.inMilliseconds &&
      entryMs >= 0 &&
      entryMs < to.duration.inMilliseconds;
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
    'cues': cues.map((k, v) => MapEntry(k, [v.exitMs, v.entryMs])),
  };

  PlaylistMix();
  PlaylistMix.fromJson(Map<String, dynamic> data) {
    strict = data['strict'] == true;
    connections = data['connections'] != false;
    order = List<String>.from(data['order'] as List);
    for (final e in (data['cues'] as Map<String, dynamic>).entries) {
      final times = e.value as List;
      cues[e.key] = TransitionCue(times[0] as int, times[1] as int);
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
