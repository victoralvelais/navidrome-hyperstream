import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/library.dart';
import '../models/source_reference.dart';
import 'external_sources.dart';
import 'music_link.dart';
import 'music_provider.dart';
import 'music_sources.dart';

class OnlineSearchIssue {
  const OnlineSearchIssue(
    this.source, {
    this.verificationProvider,
    this.message,
  });
  final OnlineSource source;
  final String? verificationProvider;
  final String? message;
}

/// One query owns its transports, cancellation and deadlines. Each completion
/// publishes a ranked snapshot; slow/failed providers cannot hide other results.
class OnlineSearch extends ChangeNotifier {
  OnlineSearch(
    this.sources,
    this.query, {
    this.timeout = const Duration(seconds: 25),
  });
  final MusicSources sources;
  final String query;
  final Duration timeout;
  final _results = <String, SourceSearch>{};
  final _issues = <String, OnlineSearchIssue>{};
  final _pending = <String, OnlineSource>{};
  final _abort = <Completer<void>>{};
  bool _disposed = false;
  bool _started = false;
  String? error;
  List<Track> tracks = const [];
  final choices = <String, List<Track>>{};
  List<SourceAlbum> albums = const [];
  List<SourceArtist> artists = const [];
  List<OnlineSearchIssue> get issues =>
      _issues.values.toList()
        ..sort((a, b) => a.source.name.compareTo(b.source.name));
  List<OnlineSource> get pending => _pending.values.toList();
  bool get busy => _pending.isNotEmpty;

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    var targets = sources.onlineSources
        .where(
          (e) => sources.searchSource == null || e.id == sources.searchSource,
        )
        .toList();
    final link = PastedLink.parse(query);
    if (link != null) {
      // A link belongs to one service. It goes only to that source, even when
      // another source is selected; the saved choice is left unchanged.
      targets = link is MusicLink
          ? sources.onlineSources
                .where((e) => e.id == sources.linkSource(link))
                .toList()
          : [];
      if (targets.isEmpty) {
        error = switch (link) {
          UnsupportedLink(:final message) => message,
          MusicLink(:final providerName) =>
            'Enable $providerName in Music sources to open this link.',
        };
      }
    }
    if (query.trim().isEmpty) return;
    _pending.addEntries(targets.map((e) => MapEntry(e.id, e)));
    notifyListeners();
    var next = 0;
    Future<void> worker() async {
      while (!_disposed && next < targets.length) {
        final target = targets[next++];
        await _load(target, verify: sources.searchSource != null);
      }
    }

    await Future.wait(
      List.generate(targets.length.clamp(0, 3), (_) => worker()),
    );
  }

  Future<void> retry(OnlineSearchIssue issue) async {
    if (_disposed || _pending.containsKey(issue.source.id)) return;
    _issues.remove(issue.source.id);
    _pending[issue.source.id] = issue.source;
    notifyListeners();
    await _load(issue.source, verify: true);
  }

  Future<void> _load(OnlineSource target, {required bool verify}) async {
    MusicProvider? provider;
    final cancel = Completer<void>();
    _abort.add(cancel);
    try {
      provider = sources.providerById(target.id);
      Future<SourceSearch> request() async {
        // Each request gets its own deadline; the user's verification browser
        // time is not charged against a network timeout.
        return provider!
            .search(query, abort: cancel.future)
            .timeout(
              timeout,
              onTimeout: () {
                if (!cancel.isCompleted) cancel.complete();
                throw TimeoutException('Source search timed out');
              },
            );
      }

      final result = verify && sources.extensions != null
          ? await sources.extensions!.withVerification(
              request,
              isCurrent: () => !_disposed && !cancel.isCompleted,
            )
          : await request();
      if (!_disposed) _results[target.id] = result;
    } on Object catch (failure) {
      if (!_disposed) {
        _issues[target.id] = OnlineSearchIssue(
          target,
          verificationProvider: failure is ProviderVerificationRequired
              ? failure.providerId
              : null,
          message: target.id == bandcampSourceId && failure is SourceException
              ? failure.message
              : null,
        );
      }
    } finally {
      if (!cancel.isCompleted) cancel.complete();
      _abort.remove(cancel);
      provider?.close();
      if (!_disposed) {
        _pending.remove(target.id);
        _rank();
        notifyListeners();
      }
    }
  }

  void _rank() {
    final songRows = <(Track, double, int)>[];
    final albumRows = <(SourceAlbum, double, int)>[];
    final seenTracks = <String>{}, seenAlbums = <String>{};
    for (final result in _results.entries) {
      for (var i = 0; i < result.value.tracks.length; i++) {
        final track = result.value.tracks[i];
        final source = track.source;
        if (source == null ||
            source.sourceId != result.key ||
            !seenTracks.add('${source.sourceId}/${source.trackId}')) {
          continue;
        }
        songRows.add((
          track,
          relevance(
            query,
            track.title,
            track.artist,
            i,
            available: source.available,
          ),
          i,
        ));
      }
      for (var i = 0; i < result.value.albums.length; i++) {
        final album = result.value.albums[i];
        if (album.sourceId != result.key ||
            !seenAlbums.add('${album.sourceId}/${album.id}')) {
          continue;
        }
        albumRows.add((
          album,
          relevance(query, album.title, album.artist, i),
          i,
        ));
      }
    }
    songRows.sort((a, b) {
      final score = b.$2.compareTo(a.$2);
      if (score != 0) return score;
      final rank = a.$3.compareTo(b.$3);
      return rank != 0 ? rank : a.$1.id.compareTo(b.$1.id);
    });
    albumRows.sort((a, b) {
      final score = b.$2.compareTo(a.$2);
      if (score != 0) return score;
      final rank = a.$3.compareTo(b.$3);
      return rank != 0
          ? rank
          : '${a.$1.sourceId}/${a.$1.id}'.compareTo(
              '${b.$1.sourceId}/${b.$1.id}',
            );
    });
    final ranked = songRows.map((r) => r.$1);
    choices.clear();
    tracks = List.unmodifiable(
      sources.searchSource == null && PastedLink.parse(query) == null
          ? groupRecordings(
              ranked,
              choices: choices,
              audioSources: sources.extensions?.enabled
                  .where((e) => e.audio)
                  .map((e) => 'mornye:${e.id}')
                  .toSet(),
            )
          : ranked,
    );
    albums = List.unmodifiable(albumRows.map((r) => r.$1));
    final seenArtists = <String>{};
    artists = List.unmodifiable([
      for (final result in _results.entries)
        for (final artist in result.value.artists)
          if (artist.sourceId == result.key &&
              seenArtists.add('${artist.sourceId}/${artist.id}'))
            artist,
    ]);
  }

  static Iterable<Track> groupRecordings(
    Iterable<Track> ranked, {
    Map<String, List<Track>>? choices,
    Set<String>? audioSources,
  }) sync* {
    final groups = <List<Track>>[];
    final buckets = <(String, String), List<List<Track>>>{};
    final seen = <String>{};
    for (final track in ranked) {
      final ref = track.source;
      if (ref != null && !seen.add(ref.identity)) continue;
      final key = (_catalogText(track.title), _catalogText(track.artist));
      final bucket = buckets.putIfAbsent(key, () => []);
      final matches = bucket.where(
        (group) => group.every((other) => _compatible(other, track)),
      );
      if (matches.length == 1) {
        matches.single.add(track);
      } else {
        final group = [track];
        groups.add(group);
        bucket.add(group);
      }
    }
    // Some catalogs provide only a title and artist. Offer those rows as
    // explicit choices only when a single corroborated group can receive them.
    final folded = <List<Track>>{};
    for (final bucket in buckets.values) {
      final established = bucket.where((g) => g.length > 1).toList();
      for (final singleton in bucket.where((g) => g.length == 1)) {
        final track = singleton.single;
        if (track.duration > Duration.zero ||
            track.source?.available != true ||
            recordingCode(track.source?.isrc) != null ||
            !{'', 'unknown album'}.contains(_catalogText(track.album))) {
          continue;
        }
        // A competing catalog version makes title and artist insufficient.
        if (established.length != 1 ||
            bucket.any(
              (g) =>
                  g != established.single &&
                  g != singleton &&
                  g.any(
                    (t) =>
                        t.duration > Duration.zero ||
                        recordingCode(t.source?.isrc) != null,
                  ),
            )) {
          continue;
        }
        established.single.add(track);
        folded.add(singleton);
      }
    }
    for (final group in groups) {
      if (folded.contains(group)) continue;
      if (group.length == 1) {
        yield group.first;
        continue;
      }
      final first = group.firstWhere(
        (t) =>
            recordingCode(t.source?.isrc) != null &&
            (audioSources?.contains(t.source!.sourceId) ?? true),
        orElse: () => group.firstWhere(
          (t) => recordingCode(t.source?.isrc) != null,
          orElse: () => group.first,
        ),
      );
      choices?[first.id] = List.unmodifiable(group);
      final ref = first.source!;
      final code = recordingCode(ref.isrc);
      final verified = [
        for (final other in group.map((t) => t.source!))
          if (code != null &&
              other.sourceId != 'mornye:spotify-web' &&
              (audioSources?.contains(other.sourceId) ?? true) &&
              code == recordingCode(other.isrc) &&
              other.sourceId != ref.sourceId &&
              sameCatalogRecording(ref.catalogMetadata, other.catalogMetadata))
            other,
      ];
      yield verified.isEmpty
          ? first
          : first.withActivity(recording: ref.withAlternates(verified));
    }
  }

  static String _catalogText(String value) =>
      value.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');

  // Called only within an exact full-title/artist bucket. Never discard edition
  // suffixes, additional artist credits or punctuation to manufacture a match.
  static bool _compatible(Track a, Track b) {
    final left = a.source, right = b.source;
    if (left == null || right == null || !left.available || !right.available) {
      return false;
    }
    if (const {
          '',
          'untitled track',
          'unknown title',
        }.contains(_catalogText(a.title)) ||
        const {
          '',
          'unknown artist',
          'various artists',
        }.contains(_catalogText(a.artist))) {
      return false;
    }
    final ac = recordingCode(left.isrc), bc = recordingCode(right.isrc);
    if (ac != null && bc != null && ac != bc) return false;
    final album = _catalogText(a.album), otherAlbum = _catalogText(b.album);
    final hasAlbum = album.isNotEmpty && album != 'unknown album';
    final hasOther = otherAlbum.isNotEmpty && otherAlbum != 'unknown album';
    final verifiedCode = ac != null && ac == bc;
    if (!verifiedCode && hasAlbum && hasOther && album != otherAlbum) {
      return false;
    }
    if (a.duration > Duration.zero && b.duration > Duration.zero) {
      return (a.duration - b.duration).inMilliseconds.abs() <= 2000;
    }
    return hasAlbum && hasOther && album == otherAlbum;
  }

  static final _words = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static String _normalized(String value) =>
      _words.allMatches(value.toLowerCase()).map((m) => m.group(0)!).join(' ');

  /// Metadata relevance dominates provider rank. No service supplies a
  /// comparable universal score, so rank is only a modest tie-breaker.
  static double relevance(
    String query,
    String title,
    String artist,
    int rank, {
    bool available = true,
  }) {
    final q = _normalized(query),
        t = _normalized(title),
        a = _normalized(artist);
    if (q.isEmpty) return 0;
    final tokens = q.split(' ').toSet();
    final fields = '$t $a'.split(' ').toSet();
    final coverage = tokens.where(fields.contains).length / tokens.length;
    var score = coverage * 500 + 40 / (rank + 1);
    if (t == q) {
      score += 250;
    } else if (t.contains(q)) {
      score += 140;
    }
    if (a == q) {
      score += 130;
    } else if (a.contains(q)) {
      score += 80;
    }
    if ('$t $a' == q || '$a $t' == q) score += 280;
    if (!available) score -= 200;
    return score;
  }

  @override
  void dispose() {
    _disposed = true;
    for (final cancel in _abort) {
      if (!cancel.isCompleted) cancel.complete();
    }
    _abort.clear();
    super.dispose();
  }
}
