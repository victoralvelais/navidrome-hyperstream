import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hyperstream_client/services/music_link.dart';
import 'package:hyperstream_client/services/music_provider.dart';

void main() {
  const spotify = '4uLU6hMCjMI75M1A2tKUQC';
  const tidalPlaylist = '211f25df-dcd1-4e82-bc31-79407d04f8dd';
  const video = 'dQw4w9WgXcQ';
  for (final (url, provider, kind, id) in [
    ('spotify:track:$spotify', 'spotify-web', MusicLinkKind.track, spotify),
    ('sewerslvt.bandcamp.com', 'bandcamp', MusicLinkKind.artist, null),
    (
      'https://sewerslvt.bandcamp.com/album/skitzofrenia-simulation?from=search',
      'bandcamp',
      MusicLinkKind.album,
      null,
    ),
    (
      'https://sewerslvt.bandcamp.com/track/my-fvcked-up-head?token=private',
      'bandcamp',
      MusicLinkKind.track,
      null,
    ),
    (
      'open.spotify.com/intl-de/album/$spotify?si=x',
      'spotify-web',
      MusicLinkKind.album,
      spotify,
    ),
    (
      'https://open.spotify.com/embed/playlist/$spotify',
      'spotify-web',
      MusicLinkKind.playlist,
      spotify,
    ),
    (
      'https://listen.tidal.com/track/123/u',
      'tidal-web',
      MusicLinkKind.track,
      '123',
    ),
    (
      'https://embed.tidal.com/albums/456',
      'tidal-web',
      MusicLinkKind.album,
      '456',
    ),
    (
      'https://tidal.com/browse/playlist/$tidalPlaylist',
      'tidal-web',
      MusicLinkKind.playlist,
      tidalPlaylist,
    ),
    (
      'https://open.qobuz.com/track/123',
      'qobuz-web',
      MusicLinkKind.track,
      '123',
    ),
    (
      'https://www.qobuz.com/us-en/album/album-name/abc123',
      'qobuz-web',
      MusicLinkKind.album,
      'abc123',
    ),
    (
      'https://play.qobuz.com/playlist/345',
      'qobuz-web',
      MusicLinkKind.playlist,
      '345',
    ),
    (
      'https://m.soundcloud.com/artist/song?utm_source=copy',
      'soundcloud',
      MusicLinkKind.track,
      null,
    ),
    (
      'https://soundcloud.com/artist/sets/shared-album',
      'soundcloud',
      null,
      null,
    ),
    (
      'https://soundcloud.com/artist/sets/shared-playlist',
      'soundcloud',
      null,
      null,
    ),
    (
      'https://youtu.be/$video?si=123&list=PL123',
      'ytmusic-spotiflac',
      MusicLinkKind.track,
      video,
    ),
    (
      'https://music.youtube.com/browse/MPREb123',
      'ytmusic-spotiflac',
      MusicLinkKind.album,
      'MPREb123',
    ),
    (
      'https://www.youtube.com/playlist?list=PL123',
      'ytmusic-spotiflac',
      MusicLinkKind.playlist,
      'PL123',
    ),
  ]) {
    test('recognizes $url', () {
      final link = PastedLink.parse(url) as MusicLink;
      expect(link.providerId, provider);
      expect(link.kind, kind);
      expect(link.id, id);
      expect(link.uri.queryParameters.keys, everyElement(isIn(['v', 'list'])));
      expect(link.resolvedByProvider, provider == 'soundcloud');
    });
  }

  test('Amazon Music retains regional track context without share tokens', () {
    final track = PastedLink.parse(
      'https://music.amazon.co.uk/albums/B001234567?trackAsin=B000123ABC&ref=private',
    ) as MusicLink;
    expect(track.providerName, 'Amazon Music');
    expect(track.sourceId, 'mornye:amazon');
    expect(track.id, 'B000123ABC');
    expect(track.kind, MusicLinkKind.track);
    expect(track.resolvedByProvider, isTrue);
    expect(
      track.uri.toString(),
      'https://music.amazon.co.uk/albums/B001234567?trackAsin=B000123ABC',
    );
    for (final kind in ['track', 'album', 'playlist']) {
      final link =
          PastedLink.parse('music.amazon.com/${kind}s/B001234567') as MusicLink;
      expect(link.kind?.name, kind);
    }
  });

  test('Deezer canonicalizes localized links and bounds short links', () async {
    for (final kind in ['track', 'album', 'playlist']) {
      final link = PastedLink.parse(
        'deezer.com/us/$kind/987?token=private',
      ) as MusicLink;
      expect(link.providerName, 'Deezer');
      expect(link.kind?.name, kind);
      expect(link.id, '987');
      expect(link.uri.toString(), 'https://www.deezer.com/$kind/987');
    }
    final link =
        PastedLink.parse('https://link.deezer.com/s/123Ab') as MusicLink;
    expect(link.shortLink, isTrue);
    final expanded = await link.expand(
      client: MockClient(
        (_) async => http.Response(
          '',
          302,
          headers: {
            'location': 'https://www.deezer.com/fr/track/123?utm=private',
          },
        ),
      ),
    );
    expect(expanded.uri.toString(), 'https://www.deezer.com/track/123');
  });

  test('rejects unsupported links and retains ordinary search text', () {
    for (final input in [
      'https://music.amazon.com.evil.test/tracks/B000123ABC',
      'https://music.amazon.com/albums/B000123ABC?trackAsin=bad',
      'https://music.amazon.com/tracks/B000123ABC?trackAsin=B000123DEF',
      'https://music.amazon.com/albums/B000123ABC?trackAsin=B000123ABC&trackAsin=B000123DEF',
      'https://www.deezer.com/track/malformed',
      'https://link.deezer.com:8080/s/123Ab',
      'https://open.spotify.com.evil.test/track/$spotify',
      'https://open.spotify.com@evil.test/track/$spotify',
      'https://evil.test@open.spotify.com/track/$spotify',
      'https://open.spotify.com:8443/track/$spotify',
      'https://music.youtube.com/channel/UC123',
      'https://soundcloud.com/artist/followers',
      'https://sewerslvt.bandcamp.com.evil.test/track/my-fvcked-up-head',
      'https://sewerslvt.bandcamp.com:8443/track/my-fvcked-up-head',
      'https://evil.test@sewerslvt.bandcamp.com/track/my-fvcked-up-head',
      'https://sewerslvt.bandcamp.com/track%2Fmy-fvcked-up-head',
    ]) {
      expect(PastedLink.parse(input), isA<UnsupportedLink>(), reason: input);
    }
    expect(PastedLink.parse('artist: song'), isNull);
    expect(PastedLink.parse('artist.name/song'), isNull);
  });

  test('Monochrome recognizes tracks-catalog release links', () {
    for (final url in [
      'https://monochrome.st/album/tracks/123456789012345678',
      'https://monochrome.tf/album/mono/123456789012345678',
      'https://tracks.monochrome.st/releases/123456789012345678',
    ]) {
      final link = PastedLink.parse(url) as MusicLink;
      expect(link.providerId, 'monochrome', reason: url);
      expect(link.kind, MusicLinkKind.album, reason: url);
      expect(link.id, '123456789012345678', reason: url);
    }
    for (final url in [
      'https://monochrome.st/album/t/123456789',
      'https://monochrome.st/album/apple/123456789',
      'https://monochrome.st/track/tracks/123456789012345678',
      'https://monochrome.st/userplaylist/123456789',
    ]) {
      final link = PastedLink.parse(url) as UnsupportedLink;
      expect(link.providerId, 'monochrome', reason: url);
    }
  });

  test(
    'short Spotify links resolve relative hops on the same provider',
    () async {
      final link = PastedLink.parse('https://spotify.link/first') as MusicLink;
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        expect(request.followRedirects, false);
        return http.Response(
          '',
          302,
          headers: {
            'location': requests.length == 1
                ? '/second'
                : 'https://open.spotify.com/album/$spotify?si=tracking',
          },
        );
      });
      addTearDown(client.close);
      final expanded = await link.expand(client: client);
      expect(requests.map((uri) => uri.path), ['/first', '/second']);
      expect(expanded.kind, MusicLinkKind.album);
      expect(
        expanded.uri.toString(),
        'https://open.spotify.com/album/$spotify',
      );
    },
  );

  test('short Spotify links stop before a redirect to another host', () async {
    final link = PastedLink.parse('https://spotify.link/first') as MusicLink;
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      return http.Response(
        '',
        302,
        headers: {'location': 'https://tidal.com/browse/track/123'},
      );
    });
    addTearDown(client.close);
    await expectLater(
      link.expand(client: client),
      throwsA(isA<SourceException>()),
    );
    expect(requests, [link.uri]);
  });

  test('short SoundCloud links expand to a canonical public set', () async {
    final link =
        PastedLink.parse('https://on.soundcloud.com/token') as MusicLink;
    final client = MockClient((request) async {
      expect(request.url, link.uri);
      expect(request.followRedirects, false);
      return http.Response(
        '',
        302,
        headers: {
          'location':
              'https://soundcloud.com/artist/sets/collection?utm_source=copy',
        },
      );
    });
    addTearDown(client.close);
    final expanded = await link.expand(client: client);
    expect(
      expanded.uri.toString(),
      'https://soundcloud.com/artist/sets/collection',
    );
    expect(expanded.resolvedByProvider, true);
    expect(expanded.shortLink, false);
  });
}
