import 'dart:async';

import 'package:http/http.dart' as http;

import '../models/library.dart';
import '../models/source_reference.dart';
import 'music_provider.dart';

enum MusicLinkKind { track, album, playlist, artist }

/// Text pasted into a search field that is a URL rather than a query. URLs
/// never reach Navidrome or unrelated sources as search text.
sealed class PastedLink {
  const PastedLink();

  /// Returns null for ordinary search text.
  static PastedLink? parse(String text) {
    final value = text.trim();
    if (value.isEmpty || RegExp(r'\s').hasMatch(value)) return null;
    final spotify = RegExp(
      r'^spotify:(track|album|playlist):([A-Za-z0-9]{22})$',
    ).firstMatch(value);
    if (spotify != null) {
      return MusicLink._(
        'spotify-web',
        Uri.https('open.spotify.com', '/${spotify[1]}/${spotify[2]}'),
        _kind(spotify[1]!),
        spotify[2],
      );
    }
    if (value.startsWith('spotify:')) {
      return const UnsupportedLink(
        'Paste a Spotify song, album or playlist link.',
        providerId: 'spotify-web',
      );
    }
    var uri = Uri.tryParse(value);
    final bare =
        uri != null &&
        !uri.hasScheme &&
        (RegExp(r'^[A-Za-z0-9.-]+\.[A-Za-z]{2,}/').hasMatch(value) ||
            _bandcampArtistHost.hasMatch(value.toLowerCase()));
    if (bare) uri = Uri.tryParse('https://$value');
    if (uri == null || !const {'http', 'https'}.contains(uri.scheme)) {
      return null;
    }
    if (uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    final provider = providerForHost(host);
    // Scheme-less text is only a link when it names a music service host.
    if (bare && provider == null) return null;
    if (provider == null) {
      return const UnsupportedLink(
        'No matching music source for this link. Paste a public music link from a supported service.',
      );
    }
    if (uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 443)) {
      return UnsupportedLink(
        'This ${_name(provider)} link isn’t a public share link.',
        providerId: provider,
      );
    }
    uri = uri.replace(host: host);
    try {
      return switch (provider) {
        'spotify-web' => _spotify(uri),
        'tidal-web' => _tidal(uri),
        'qobuz-web' => _qobuz(uri),
        'amazon' => _amazon(uri),
        'deezer' => _deezer(uri),
        'soundcloud' => _soundcloud(uri),
        'bandcamp' => _bandcamp(uri),
        'monochrome' => _monochrome(uri),
        _ => _youtube(uri),
      };
    } on FormatException {
      return UnsupportedLink(_hint(provider), providerId: provider);
    }
  }

  static const providers = [
    'spotify-web',
    'qobuz-web',
    'tidal-web',
    'amazon',
    'deezer',
    'soundcloud',
    'bandcamp',
    'ytmusic-spotiflac',
  ];

  static String? providerForHost(String host) => switch (host) {
    'open.spotify.com' ||
    'play.spotify.com' ||
    'spotify.link' ||
    'spotify.app.link' => 'spotify-web',
    'tidal.com' ||
    'www.tidal.com' ||
    'listen.tidal.com' ||
    'desktop.tidal.com' ||
    'embed.tidal.com' => 'tidal-web',
    'qobuz.com' ||
    'www.qobuz.com' ||
    'open.qobuz.com' ||
    'play.qobuz.com' => 'qobuz-web',
    'music.amazon.com' ||
    'music.amazon.co' ||
    'music.amazon.de' ||
    'music.amazon.co.uk' ||
    'music.amazon.co.jp' ||
    'music.amazon.fr' ||
    'music.amazon.it' ||
    'music.amazon.es' ||
    'music.amazon.in' ||
    'music.amazon.com.br' ||
    'music.amazon.com.mx' ||
    'music.amazon.com.au' => 'amazon',
    'deezer.com' ||
    'www.deezer.com' ||
    'deezer.page.link' ||
    'link.deezer.com' => 'deezer',
    'soundcloud.com' ||
    'www.soundcloud.com' ||
    'm.soundcloud.com' ||
    'on.soundcloud.com' => 'soundcloud',
    'youtube.com' ||
    'www.youtube.com' ||
    'm.youtube.com' ||
    'music.youtube.com' ||
    'youtu.be' => 'ytmusic-spotiflac',
    // The built-in Monochrome app and its default tracks API host. Requests
    // always use the configured endpoint, never the pasted host.
    'monochrome.st' ||
    'www.monochrome.st' ||
    'monochrome.tf' ||
    'www.monochrome.tf' ||
    'tracks.monochrome.st' => 'monochrome',
    'bandcamp.com' => 'bandcamp',
    _ when _bandcampArtistHost.hasMatch(host) => 'bandcamp',
    _ => null,
  };

  static final _bandcampArtistHost = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.bandcamp\.com$',
  );

  static String _name(String provider) => provider == 'monochrome'
      ? 'Monochrome'
      : musicSourceName('mornye:$provider');

  static String _hint(String provider) => switch (provider) {
    'soundcloud' => 'Paste a public SoundCloud song, album or playlist link.',
    'bandcamp' => 'Paste a public Bandcamp artist, song or album link.',
    'monochrome' => 'Paste a Monochrome album link.',
    'ytmusic-spotiflac' =>
      'Paste a YouTube video, public playlist or YouTube Music album link.',
    _ => 'Paste a ${_name(provider)} song, album or playlist link.',
  };

  static MusicLinkKind _kind(String value) => switch (value) {
    'track' || 'tracks' => MusicLinkKind.track,
    'album' || 'albums' => MusicLinkKind.album,
    'playlist' || 'playlists' => MusicLinkKind.playlist,
    _ => throw const FormatException(),
  };

  static List<String> _path(Uri uri) =>
      uri.pathSegments.where((p) => p.isNotEmpty).toList();

  static final _token = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static PastedLink _spotify(Uri uri) {
    final path = _path(uri);
    if (const {'spotify.link', 'spotify.app.link'}.contains(uri.host)) {
      if (path.length != 1 || !_token.hasMatch(path.single)) {
        throw const FormatException();
      }
      return MusicLink._(
        'spotify-web',
        Uri.https(uri.host, '/${path.single}'),
        null,
        null,
        shortLink: true,
      );
    }
    // /intl-xx/ locale and /embed/ prefixes appear in copied share links.
    if (path.isNotEmpty && path.first.startsWith('intl-')) path.removeAt(0);
    if (path.isNotEmpty && path.first == 'embed') path.removeAt(0);
    if (path.length != 2 || !RegExp(r'^[A-Za-z0-9]{1,64}$').hasMatch(path[1])) {
      throw const FormatException();
    }
    return MusicLink._(
      'spotify-web',
      Uri.https('open.spotify.com', '/${path[0]}/${path[1]}'),
      _kind(path[0]),
      path[1],
    );
  }

  static PastedLink _tidal(Uri uri) {
    final path = _path(uri);
    if (path.isNotEmpty && path.first == 'browse') path.removeAt(0);
    // Share links append /u; embeds use plural kinds.
    if (path.length == 3 && path.last == 'u') path.removeLast();
    if (path.length != 2) throw const FormatException();
    final kind = _kind(path[0]);
    final id = path[1];
    final valid = kind == MusicLinkKind.playlist
        ? RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(id)
        : RegExp(r'^\d{1,20}$').hasMatch(id);
    if (!valid) throw const FormatException();
    final name = kind.name;
    return MusicLink._(
      'tidal-web',
      Uri.https('tidal.com', '/browse/$name/$id'),
      kind,
      id,
    );
  }

  static PastedLink _qobuz(Uri uri) {
    final path = _path(uri);
    final MusicLinkKind kind;
    final String id;
    if (const {'open.qobuz.com', 'play.qobuz.com'}.contains(uri.host)) {
      if (path.length != 2) throw const FormatException();
      kind = _kind(path[0]);
      id = path[1];
    } else {
      // Store pages: /{locale}/album/{slug}/{id} and /{locale}/playlists/{slug}/{id}.
      final index = path.indexWhere(
        (p) => const {'album', 'playlists', 'track'}.contains(p),
      );
      if (index < 0 || index + 1 >= path.length) {
        throw const FormatException();
      }
      kind = _kind(path[index]);
      id = path.last;
    }
    if (!RegExp(r'^[A-Za-z0-9]{1,64}$').hasMatch(id)) {
      throw const FormatException();
    }
    return MusicLink._(
      'qobuz-web',
      Uri.https('open.qobuz.com', '/${kind.name}/$id'),
      kind,
      id,
    );
  }

  static PastedLink _amazon(Uri uri) {
    final path = _path(uri);
    if (path.length != 2) throw const FormatException();
    final kind = _kind(path.first);
    final id = path.last;
    final asin = RegExp(r'^[A-Z0-9]{10}$');
    if (kind == MusicLinkKind.playlist
        ? !_token.hasMatch(id)
        : !asin.hasMatch(id)) {
      throw const FormatException();
    }
    // Preserve the regional storefront and the selected song on an album.
    final selected = uri.queryParametersAll.entries
        .where((e) => e.key.toLowerCase() == 'trackasin')
        .expand((e) => e.value)
        .toList();
    if (selected.isNotEmpty &&
        (kind != MusicLinkKind.album ||
            selected.length != 1 ||
            !asin.hasMatch(selected.single))) {
      throw const FormatException();
    }
    final track = selected.firstOrNull;
    return MusicLink._(
      'amazon',
      Uri.https(
        uri.host,
        '/${kind.name}s/$id',
        track == null ? null : {'trackAsin': track},
      ),
      track == null ? kind : MusicLinkKind.track,
      track ?? id,
      resolvedByProvider: true,
    );
  }

  static PastedLink _deezer(Uri uri) {
    final path = _path(uri);
    if (const {'link.deezer.com', 'deezer.page.link'}.contains(uri.host)) {
      if (path.isEmpty ||
          path.length > 2 ||
          (path.length == 2 && path.first != 's') ||
          !_token.hasMatch(path.last)) {
        throw const FormatException();
      }
      return MusicLink._(
        'deezer',
        Uri.https(uri.host, '/${path.join('/')}'),
        null,
        null,
        shortLink: true,
      );
    }
    if (path.length == 3 &&
        RegExp(r'^[a-z]{2}(?:-[a-z]{2})?$').hasMatch(path.first)) {
      path.removeAt(0);
    }
    if (path.length != 2 || !RegExp(r'^\d{1,20}$').hasMatch(path.last)) {
      throw const FormatException();
    }
    final kind = _kind(path.first);
    return MusicLink._(
      'deezer',
      Uri.https('www.deezer.com', '/${kind.name}/${path.last}'),
      kind,
      path.last,
    );
  }

  static PastedLink _soundcloud(Uri uri) {
    final path = _path(uri);
    final short = uri.host == 'on.soundcloud.com';
    const profileSections = {
      'sets',
      'albums',
      'tracks',
      'likes',
      'followers',
      'following',
      'reposts',
      'playlists',
      'popular-tracks',
    };
    final valid = short
        ? path.length == 1
        : (path.length == 2 && !profileSections.contains(path[1])) ||
              (path.length == 3 && path[1] == 'sets');
    if (!valid) throw const FormatException();
    // Discard tracking and private-link tokens; queues keep public identities.
    return MusicLink._(
      'soundcloud',
      Uri(
        scheme: 'https',
        host: short ? 'on.soundcloud.com' : 'soundcloud.com',
        pathSegments: path,
      ),
      path.length == 3 ? null : (short ? null : MusicLinkKind.track),
      null,
      // SoundCloud resolves creator/slug URLs itself, never by numeric ID.
      resolvedByProvider: true,
      // on.soundcloud.com expands to a canonical link before resolution.
      shortLink: short,
    );
  }

  static PastedLink _bandcamp(Uri uri) {
    if (!_bandcampArtistHost.hasMatch(uri.host) ||
        const {
          'www.bandcamp.com',
          'daily.bandcamp.com',
          'blog.bandcamp.com',
          'get.bandcamp.com',
        }.contains(uri.host)) {
      throw const FormatException();
    }
    final path = _path(uri);
    if (path.isEmpty || (path.length == 1 && path.single == 'music')) {
      return MusicLink._(
        'bandcamp',
        Uri.https(uri.host, '/music'),
        MusicLinkKind.artist,
        null,
      );
    }
    if (path.length != 2 ||
        !const {'track', 'album'}.contains(path.first) ||
        !_token.hasMatch(path.last)) {
      throw const FormatException();
    }
    // Open the public release page and discard private or tracking parameters.
    return MusicLink._(
      'bandcamp',
      Uri.https(uri.host, '/${path.first}/${path.last}'),
      _kind(path.first),
      null,
    );
  }

  /// Monochrome app routes are /{kind}/[{catalog}/]{id}; tracks/, mono/ and
  /// monochrome/ name the tracks catalog. Its tracks API can look up releases
  /// only (GET /releases/{id}); songs and playlists have no lookup.
  static PastedLink _monochrome(Uri uri) {
    final path = _path(uri);
    if (path.length < 2) throw const FormatException();
    var kind = path.first;
    var rest = path.sublist(1);
    if (uri.host == 'tracks.monochrome.st') {
      if (kind == 'releases') kind = 'album';
    } else if (rest.length == 2) {
      if (const {'t', 'apple'}.contains(rest.first)) {
        return UnsupportedLink(
          'This Monochrome link is from its ${rest.first == 't' ? 'Tidal' : 'Apple Music'} catalog. Only tracks-catalog album links can be opened.',
          providerId: 'monochrome',
        );
      }
      if (!const {'tracks', 'mono', 'monochrome'}.contains(rest.first)) {
        throw const FormatException();
      }
      rest = rest.sublist(1);
    }
    if (rest.length != 1 || !_token.hasMatch(rest.single)) {
      throw const FormatException();
    }
    return switch (kind) {
      'album' => MusicLink._(
        'monochrome',
        Uri.https('monochrome.st', '/album/tracks/${rest.single}'),
        MusicLinkKind.album,
        rest.single,
      ),
      'track' => const UnsupportedLink(
        'Monochrome song links can’t be opened: its tracks API has no song lookup. Paste an album link.',
        providerId: 'monochrome',
      ),
      'playlist' || 'userplaylist' => const UnsupportedLink(
        'Monochrome playlist links can’t be opened: its tracks API has no playlist lookup.',
        providerId: 'monochrome',
      ),
      _ => throw const FormatException(),
    };
  }

  static PastedLink _youtube(Uri uri) {
    final path = _path(uri);
    final video = uri.host == 'youtu.be'
        ? path.firstOrNull
        : uri.queryParameters['v'] ??
              (path.length == 2 &&
                      const {
                        'shorts',
                        'live',
                        'embed',
                        'v',
                      }.contains(path.first)
                  ? path.last
                  : null);
    if (video != null && RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(video)) {
      return MusicLink._(
        'ytmusic-spotiflac',
        Uri.https('music.youtube.com', '/watch', {'v': video}),
        MusicLinkKind.track,
        video,
      );
    }
    final playlist = uri.queryParameters['list'];
    if (playlist != null && _token.hasMatch(playlist)) {
      return MusicLink._(
        'ytmusic-spotiflac',
        Uri.https('music.youtube.com', '/playlist', {'list': playlist}),
        MusicLinkKind.playlist,
        playlist,
      );
    }
    if (path.length == 2 &&
        path.first == 'browse' &&
        _token.hasMatch(path[1])) {
      return MusicLink._(
        'ytmusic-spotiflac',
        Uri.https('music.youtube.com', '/browse/${path[1]}'),
        MusicLinkKind.album,
        path[1],
      );
    }
    throw const FormatException();
  }
}

class UnsupportedLink extends PastedLink {
  const UnsupportedLink(this.message, {this.providerId});
  final String message;
  final String? providerId;
}

class MusicLink extends PastedLink {
  const MusicLink._(
    this.providerId,
    this.uri,
    this.kind,
    this.id, {
    this.shortLink = false,
    this.resolvedByProvider = false,
  });

  /// Mornye extension ID of the owning service.
  final String providerId;

  /// Canonical public URL without tracking parameters.
  final Uri uri;

  /// Null when only the provider can tell (SoundCloud sets, short links).
  final MusicLinkKind? kind;
  final String? id;
  final bool shortLink;
  final bool resolvedByProvider;

  /// The built-in Monochrome source's ID depends on its configured endpoint;
  /// use [MusicSources.linkSource] to look it up.
  bool get builtIn => providerId == 'monochrome';
  String get sourceId => builtIn ? 'monochrome' : 'mornye:$providerId';
  String get providerName => builtIn ? 'Monochrome' : musicSourceName(sourceId);

  /// Short share links redirect to the full link. Only redirects that stay on
  /// the same provider's hosts are followed; nothing else is fetched.
  Future<MusicLink> expand({http.Client? client, Future<void>? abort}) async {
    if (!shortLink) return this;
    final transport = client ?? http.Client();
    final cancel = Completer<void>();
    if (abort != null) {
      unawaited(
        abort.then((_) {
          if (!cancel.isCompleted) cancel.complete();
        }),
      );
    }
    final timer = Timer(const Duration(seconds: 10), () {
      if (!cancel.isCompleted) cancel.complete();
    });
    try {
      var next = uri;
      for (var hop = 0; hop < 4; hop++) {
        final request =
            http.AbortableRequest('GET', next, abortTrigger: cancel.future)
              ..followRedirects = false
              ..headers['Accept'] = 'text/html';
        final response = await transport.send(request);
        await response.stream.listen(null).cancel();
        final location = response.headers['location'];
        if (response.statusCode < 300 ||
            response.statusCode >= 400 ||
            location == null) {
          break;
        }
        next = next.resolve(location);
        final parsed = PastedLink.parse(next.toString());
        if (parsed is MusicLink && parsed.providerId == providerId) {
          if (!parsed.shortLink) return parsed;
          continue;
        }
        break;
      }
    } on Object {
      // Fall through to the actionable message below.
    } finally {
      timer.cancel();
      if (!cancel.isCompleted) cancel.complete();
      if (client == null) transport.close();
    }
    throw SourceException(
      'This $providerName short link couldn’t be opened. Open it in a browser, then paste the full link.',
      retryable: false,
    );
  }
}

/// A pasted link opened by its source: a song, or a collection with its songs
/// in provider order (repeats kept).
typedef OpenedLink = ({
  Track? track,
  SourceAlbum? collection,
  List<Track> tracks,
});
