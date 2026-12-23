const bandcampEndpoint = 'https://bandcamp.com/api/subsonic/rest/';
let bandcampUsername = '';
let bandcampPassword = '';
let bandcampAccount = '';

function bandcampFailure(code) {
  return {success: false, error_code: code};
}

function bandcampRequestUrl(method, parameters) {
  if (!bandcampUsername || !bandcampPassword) {
    throw new Error('bandcamp_credentials_required');
  }
  const salt = utils.generateKey(16).hex;
  if (!salt) throw new Error('bandcamp_service_unavailable');
  const query = {
    u: bandcampUsername, t: utils.md5(bandcampPassword + salt), s: salt,
    v: '1.16.1', c: 'hyperstream', f: 'json', ...parameters,
  };
  return bandcampEndpoint + method + '.view?' + Object.keys(query).map(
    key => key + '=' + encodeURIComponent(query[key])
  ).join('&');
}

function bandcampRequest(method, parameters) {
  const response = fetch(bandcampRequestUrl(method, parameters), {
    headers: {Accept: 'application/json'},
  });
  if (utils.isRequestCancelled()) throw new Error('request_cancelled');
  if (response.status === 401 || response.status === 403) {
    throw new Error('bandcamp_credentials_rejected');
  }
  if (response.status === 429) throw new Error('rate_limited');
  // The beta service has returned an empty HTTP 500 for invalid credentials.
  if (response.status === 500) throw new Error('bandcamp_catalog_unavailable');
  if (!response.ok) throw new Error('bandcamp_service_unavailable');
  const body = response.json();
  const data = body && body['subsonic-response'];
  if (data && data.status === 'ok') return data;
  const code = Number(data && data.error && data.error.code);
  if ([40, 41, 44, 50].includes(code)) {
    throw new Error('bandcamp_credentials_rejected');
  }
  if (code === 70) throw new Error('recording_unavailable');
  throw new Error('unexpected_response_format');
}

function bandcampSafe(action) {
  try {
    return action();
  } catch (error) {
    const code = String(error && error.message);
    // Preserve stable failure codes only, including when a host API throws.
    return bandcampFailure([
      'bandcamp_credentials_required', 'bandcamp_credentials_rejected',
      'bandcamp_catalog_unavailable', 'bandcamp_service_unavailable',
      'request_cancelled', 'rate_limited', 'recording_unavailable',
      'unexpected_response_format',
    ].includes(code) ? code : 'unexpected_response_format');
  }
}

function bandcampId(raw) {
  const value = typeof raw === 'string' || Number.isSafeInteger(raw) ? String(raw) : '';
  if (!value || value.length > 256 || /[\u0000-\u001F\u007F]/.test(value)) {
    throw new Error('unexpected_response_format');
  }
  return value;
}

// Subsonic IDs are opaque and scoped to the configured collection. Old queue
// entries never resolve against a different Fan account after configuration.
function bandcampScopedId(raw) {
  return bandcampAccount + ':' + bandcampId(raw);
}

function bandcampOriginalId(id) {
  if (!bandcampAccount) throw new Error('bandcamp_credentials_required');
  const prefix = bandcampAccount + ':';
  if (typeof id !== 'string' || !id.startsWith(prefix)) {
    throw new Error('recording_unavailable');
  }
  return bandcampId(id.slice(prefix.length));
}

function bandcampArtwork(value) {
  return typeof value === 'string' && /^https:\/\/f[0-9]+\.bcbits\.com\/img\/[a-z0-9_.-]+$/i.test(value)
    ? value : undefined;
}

function bandcampTrack(raw) {
  return {
    id: bandcampScopedId(raw.id), name: raw.title, artists: raw.artist,
    album_id: raw.albumId == null ? undefined : bandcampScopedId(raw.albumId),
    album_name: raw.album, album_artist: raw.displayAlbumArtist || raw.albumArtist,
    item_type: 'track', duration: raw.duration, disc_number: raw.discNumber,
    track_number: raw.track, cover_url: bandcampArtwork(raw.coverArt),
    isrc: bandcampIsrcs(raw)[0],
  };
}

function bandcampAlbum(raw) {
  return {
    id: bandcampScopedId(raw.id), name: raw.name, artists: raw.artist,
    item_type: 'album', total_tracks: raw.songCount,
    cover_url: bandcampArtwork(raw.coverArt),
  };
}

function bandcampRows(value) {
  if (value == null) return [];
  if (!Array.isArray(value)) throw new Error('unexpected_response_format');
  return value;
}

function bandcampSearch(query, type, limit) {
  const data = bandcampRequest('search3', {
    query: String(query).trim(), artistCount: type === 'all' ? limit : 0,
    albumCount: type === 'all' ? limit : 0, songCount: limit,
    artistOffset: 0, albumOffset: 0, songOffset: 0,
  }).searchResult3;
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error('unexpected_response_format');
  }
  return data;
}

function bandcampSong(id) {
  const original = bandcampOriginalId(id);
  const song = bandcampRequest('getSong', {id: original}).song;
  if (!song || bandcampId(song.id) !== original) throw new Error('recording_unavailable');
  return song;
}

function bandcampIsrcs(track) {
  const values = Array.isArray(track.isrc) ? track.isrc : [track.isrc];
  return values.filter(value => typeof value === 'string').map(
    value => value.toUpperCase().replace(/-/g, '')
  ).filter(value => /^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$/.test(value));
}

registerExtension({
  initialize(settings) {
    bandcampUsername = String(settings.username || '').trim();
    bandcampPassword = String(settings.password || '').trim();
    bandcampAccount = bandcampUsername && bandcampPassword
      ? utils.sha256(bandcampUsername).slice(0, 24) : '';
  },
  customSearch(query, options) {
    return bandcampSafe(() => {
      const limit = Math.min(30, Math.max(1, Number(options && options.limit) || 30));
      const data = bandcampSearch(query, 'all', limit);
      return {
        tracks: bandcampRows(data.song).map(bandcampTrack),
        albums: bandcampRows(data.album).map(bandcampAlbum),
        artists: bandcampRows(data.artist).map(artist => ({
          id: bandcampScopedId(artist.id), name: artist.name,
          cover_url: bandcampArtwork(artist.coverArt),
        })),
      };
    });
  },
  getTrack(id) {
    return bandcampSafe(() => bandcampTrack(bandcampSong(id)));
  },
  getAlbum(id) {
    return bandcampSafe(() => {
      const original = bandcampOriginalId(id);
      const data = bandcampRequest('getAlbum', {id: original}).album;
      if (!data || bandcampId(data.id) !== original) throw new Error('recording_unavailable');
      return {...bandcampAlbum(data), tracks: bandcampRows(data.song).map(bandcampTrack)};
    });
  },
  getArtist(id) {
    return bandcampSafe(() => {
      const original = bandcampOriginalId(id);
      const data = bandcampRequest('getArtist', {id: original}).artist;
      if (!data || bandcampId(data.id) !== original) throw new Error('recording_unavailable');
      return {albums: bandcampRows(data.album).map(bandcampAlbum)};
    });
  },
  checkAvailability(isrc, title) {
    return bandcampSafe(() => {
      const code = typeof isrc === 'string' ? bandcampIsrcs({isrc})[0] : undefined;
      if (!code || typeof title !== 'string' || !title.trim() || !bandcampAccount) {
        return {available: false};
      }
      const matches = bandcampRows(bandcampSearch(title, 'track', 30).song).filter(
        song => bandcampIsrcs(song).includes(code)
      );
      return matches.length === 1 ? {available: true, track_id: bandcampScopedId(matches[0].id)}
        : {available: false};
    });
  },
  hyperstreamResolve(id) {
    return bandcampSafe(() => {
      const song = bandcampSong(id);
      // Resolve at playback time. This authenticated URL is only passed to the
      // local proxy, while metadata and saved queues contain the opaque ID.
      return {url: bandcampRequestUrl('stream', {id: bandcampId(song.id)})};
    });
  },
  hyperstreamDownload() {
    return bandcampFailure('bandcamp_stream_only');
  },
});
