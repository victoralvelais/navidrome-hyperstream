import '../../widgets/search_field_icon.dart';

import 'package:hyperstream_client/widgets/app_icon.dart';

import 'dart:async';

import 'discover_page.dart';
import 'external_music_page.dart';
import 'music_link_result.dart';
import 'online_search_toggle.dart';
import '../../widgets/pull_to_refresh.dart';
import '../../widgets/glass_surface.dart';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../../models/library.dart';
import '../../services/library_collections.dart';
import '../../services/music_link.dart';
import '../../services/music_sources.dart';
import '../../services/navidrome_client.dart';
import '../../services/playback_service.dart';
import '../library/cover_art.dart';
import '../library/collection_actions.dart';
import '../library/catalog_widgets.dart';

enum _SearchPage { all, artists, albums, songs }

class LibrarySearch extends StatefulWidget {
  const LibrarySearch({
    super.key,
    required this.client,
    required this.playback,
    required this.onAlbumSelected,
    this.collections,
    this.onArtistSelected,
    this.onSongSelected,
    this.discover = false,
    this.sources,
  });

  final NavidromeClient client;
  final PlaybackService playback;
  final ValueChanged<Album> onAlbumSelected;
  final LibraryCollections? collections;
  final ValueChanged<Artist>? onArtistSelected;
  final Future<void> Function(Track)? onSongSelected;
  final bool discover;
  final MusicSources? sources;

  @override
  State<LibrarySearch> createState() => _LibrarySearchState();
}

class _LibrarySearchState extends State<LibrarySearch> {
  static const _pageSize = 20;
  final _controller = TextEditingController();
  final _searchFocus = FocusNode();
  // Keep the editor (including focus/selection) when discovery becomes results.
  final _headerKey = GlobalKey();
  final _scroll = ScrollController();
  final List<Album> _albums = [];
  final List<Track> _songs = [];
  final List<Artist> _artists = [];
  late _SearchPage _filter = widget.onSongSelected != null
      ? _SearchPage.songs
      : _SearchPage.all;
  final _adding = <String>{};
  bool _online = false;
  int _onlineRefresh = 0;
  bool _expandedLibrary = false;
  bool get _previewLibrary =>
      _online && _filter == _SearchPage.all && !_expandedLibrary;

  /// A pasted URL is opened through its own source, never searched as text.
  PastedLink? _link;

  void _toggleOnline(bool value) {
    // Online augments the current library request; toggling it must not reset
    // library results, pagination, focus, or an in-flight library response.
    setState(() => _online = value);
  }

  Future<void> _add(Track song) async {
    if (!_adding.add(song.id)) return;
    setState(() {});
    try {
      await widget.onSongSelected!(song);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Added ${song.title} to playlist.')),
        );
      }
    } on NavidromeException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.message)));
      }
    } finally {
      if (mounted) setState(() => _adding.remove(song.id));
    }
  }

  Timer? _debounce;
  String _query = '';
  int _revision = 0;
  int? _loadingRevision;
  bool _busy = false;
  bool _moreAlbums = false;
  bool _moreSongs = false;
  bool _moreArtists = false;
  String? _error;
  _SearchPage _failedPage = _SearchPage.all;

  void _changed(String text) {
    final query = text.trim();
    if (query == _query) return;
    _debounce?.cancel();
    final revision = ++_revision;
    setState(() {
      _query = query;
      _link = PastedLink.parse(query);
      _expandedLibrary = false;
      _albums.clear();
      _songs.clear();
      _artists.clear();
      _error = null;
      _moreAlbums = false;
      _moreSongs = false;
      _moreArtists = false;
      _busy = query.isNotEmpty && _link == null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    if (query.isNotEmpty && _link == null) {
      _debounce = Timer(
        const Duration(milliseconds: 350),
        () => _load(revision),
      );
    }
  }

  void _submit() {
    FocusScope.of(context).unfocus();
    if (_online || _link != null) {
      setState(() => ++_onlineRefresh);
    }
    if (_debounce?.isActive ?? false) {
      _debounce!.cancel();
      _load(_revision);
    }
  }

  Future<void> _load(int revision, {_SearchPage page = _SearchPage.all}) async {
    final query = _query;
    // Music URLs are never sent to Navidrome as search text.
    if (query.isEmpty || _link != null || _loadingRevision == revision) {
      return;
    }
    _loadingRevision = revision;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final results = await widget.client.search(
        query,
        albumOffset: page == _SearchPage.albums ? _albums.length : 0,
        songOffset: page == _SearchPage.songs ? _songs.length : 0,
        albumCount:
            widget.onSongSelected == null &&
                (page == _SearchPage.all || page == _SearchPage.albums)
            ? _pageSize
            : 0,
        songCount: page == _SearchPage.all || page == _SearchPage.songs
            ? _pageSize
            : 0,
        artistCount:
            widget.onArtistSelected != null &&
                (page == _SearchPage.all || page == _SearchPage.artists)
            ? _pageSize
            : 0,
        artistOffset: page == _SearchPage.artists ? _artists.length : 0,
      );
      // A slow response for an earlier query must never replace a newer search.
      if (!mounted || revision != _revision) return;
      setState(() {
        if (page == _SearchPage.all) {
          _albums.clear();
          _songs.clear();
          _artists.clear();
        }
        if (page == _SearchPage.all || page == _SearchPage.albums) {
          _albums.addAll(results.albums);
          _moreAlbums = results.albums.length == _pageSize;
        }
        if (page == _SearchPage.all || page == _SearchPage.songs) {
          _songs.addAll(results.tracks);
          _moreSongs = results.tracks.length == _pageSize;
        }
        if (page == _SearchPage.all || page == _SearchPage.artists) {
          _artists.addAll(results.artists);
          _moreArtists = results.artists.length == _pageSize;
        }
      });
    } on NavidromeException catch (error) {
      if (mounted && revision == _revision) {
        setState(() {
          _error = error.message;
          _failedPage = page;
        });
      }
    } finally {
      if (mounted && revision == _revision) {
        _loadingRevision = null;
        setState(() => _busy = false);
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchFocus.dispose();
    _controller.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
    child: Text(
      text,
      style: Theme.of(context).textTheme.titleLarge
          ?.copyWith(fontWeight: FontWeight.w700),
    ),
  );

  Widget _message(String text, {IconData? icon}) => Padding(
    padding: const EdgeInsets.all(32),
    child: Column(
      children: [
        if (icon != null) ...[
          AppIcon(icon, size: 48, color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 16),
        ],
        Text(text, textAlign: TextAlign.center),
      ],
    ),
  );

  Widget _header() => PinnedHeaderSliver(
    key: _headerKey,
    child: Column(
      key: const ValueKey('search-controls'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: GlassSurface(
            key: const ValueKey('search-bar'),
            radius: 28,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 52),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      label: _online
                          ? 'Search library and online'
                          : 'Search your library',
                      child: TextField(
                        controller: _controller,
                        focusNode: _searchFocus,
                        onTapOutside: (_) => _searchFocus.unfocus(),
                        onChanged: _changed,
                        onSubmitted: (_) => _submit(),
                        textInputAction: TextInputAction.search,
                        autocorrect: false,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w600),
                        decoration: InputDecoration(
                          filled: false,
                          hintText: widget.onSongSelected != null
                              ? 'Find songs to add'
                              : 'Search',
                          hintStyle: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 14,
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          prefixIcon: SearchFieldIcon(_searchFocus, size: 22),
                          suffixIconConstraints: const BoxConstraints(
                            minWidth: 44,
                            minHeight: 44,
                          ),
                          suffixIcon: _query.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: 'Clear search',
                                  icon: const AppIcon(
                                    Icons.close_rounded,
                                    size: 20,
                                  ),
                                  onPressed: () {
                                    _controller.clear();
                                    _changed('');
                                  },
                                ),
                        ),
                      ),
                    ),
                  ),
                  if (widget.onSongSelected == null)
                    TextFieldTapRegion(
                      child: OnlineSearchToggle(
                        key: const ValueKey('search-online-toggle'),
                        enabled: _online,
                        onChanged: _toggleOnline,
                        sources: widget.sources ?? MusicSources.instance,
                      ),
                    ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
          ),
        ),
        if (widget.onSongSelected == null &&
            _link == null &&
            (_query.isNotEmpty || !widget.discover))
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Row(
              children: _SearchPage.values
                  .where(
                    (page) =>
                        page != _SearchPage.artists ||
                        widget.onArtistSelected != null,
                  )
                  .map(
                    (page) => Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: ValueKey('search-filter-${page.name}'),
                        label: Text(
                          '${page.name[0].toUpperCase()}${page.name.substring(1)}',
                        ),
                        selected: _filter == page,
                        shape: const StadiumBorder(),
                        side: BorderSide(
                          color: Theme.of(context).colorScheme.onSurface
                              .withValues(alpha: .14),
                        ),
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _filter = page),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ),
        if (_busy) const LinearProgressIndicator(),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => widget.discover && _query.isEmpty
      ? DiscoverPage(
          client: widget.client,
          onAlbum: widget.onAlbumSelected,
          leadingSlivers: [_header()],
        )
      : StreamBuilder<MediaItem?>(
          stream: widget.playback.mediaItem,
          initialData: widget.playback.mediaItem.value,
          builder: (context, playing) => PullToRefresh(
            onRefresh: () async {
              _debounce?.cancel();
              if (_online || _link != null) {
                setState(() => ++_onlineRefresh);
              }
              await _load(++_revision);
            },
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              controller: _scroll,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                _header(),
                if (_link case final link?)
                  widget.onSongSelected != null
                      ? SliverToBoxAdapter(
                          child: _message(
                            'Links can’t be added here. Search your library by name.',
                          ),
                        )
                      : MusicLinkResult(
                          key: ValueKey('music-link:$_query'),
                          link: link,
                          client: widget.client,
                          playback: widget.playback,
                          sources: widget.sources,
                          refreshRevision: _onlineRefresh,
                          sliver: true,
                        )
                else ...[
                  if (_online && _query.isNotEmpty)
                    SliverToBoxAdapter(child: _heading('Library')),
                  if (_query.isEmpty)
                    SliverToBoxAdapter(
                      child: _message(
                        widget.onSongSelected != null
                            ? 'Find your next listen. Search albums and songs in your Navidrome library.'
                            : 'Find your next listen. Search your library, or paste a music link to play it.',
                        icon: Icons.manage_search_rounded,
                      ),
                    ),
                  if ((_filter == _SearchPage.all ||
                          _filter == _SearchPage.artists) &&
                      _artists.isNotEmpty) ...[
                    SliverToBoxAdapter(child: _heading('Artists')),
                    SliverList.builder(
                      itemCount: _previewLibrary
                          ? _artists.length.clamp(0, 3)
                          : _artists.length,
                      itemBuilder: (_, index) => ArtistRow(
                        artist: _artists[index],
                        client: widget.client,
                        onTap: () {
                          FocusScope.of(context).unfocus();
                          widget.onArtistSelected?.call(_artists[index]);
                        },
                      ),
                    ),
                    if (_moreArtists && !_previewLibrary)
                      SliverToBoxAdapter(
                        child: TextButton(
                          onPressed: _busy
                              ? null
                              : () =>
                                    _load(_revision, page: _SearchPage.artists),
                          child: const Text('More artists'),
                        ),
                      ),
                  ],
                  if ((_filter == _SearchPage.all ||
                          _filter == _SearchPage.albums) &&
                      _albums.isNotEmpty) ...[
                    SliverToBoxAdapter(child: _heading('Albums')),
                    AlbumGrid(
                      albums: _previewLibrary
                          ? _albums.take(4).toList()
                          : _albums,
                      client: widget.client,
                      onSelected: (album) {
                        FocusScope.of(context).unfocus();
                        widget.onAlbumSelected(album);
                      },
                    ),
                  ],
                  if ((_filter == _SearchPage.all ||
                          _filter == _SearchPage.albums) &&
                      _moreAlbums &&
                      !_previewLibrary)
                    SliverToBoxAdapter(
                      child: TextButton(
                        onPressed: _busy
                            ? null
                            : () => _load(_revision, page: _SearchPage.albums),
                        child: const Text('More albums'),
                      ),
                    ),
                  if ((_filter == _SearchPage.all ||
                          _filter == _SearchPage.songs) &&
                      _songs.isNotEmpty) ...[
                    SliverToBoxAdapter(child: _heading('Songs')),
                    SliverList.builder(
                      itemCount: _previewLibrary
                          ? _songs.length.clamp(0, 5)
                          : _songs.length,
                      itemBuilder: (context, index) {
                        final song = _songs[index];
                        return ListTile(
                          selected: playing.data?.id == song.id,
                          leading: SizedBox(
                            width: 48,
                            height: 48,
                            child: CoverArt(
                              client: widget.client,
                              id: song.coverArt,
                            ),
                          ),
                          title: Text(
                            song.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${song.artist} · ${song.album}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: widget.onSongSelected != null
                              ? IconButton(
                                  tooltip: 'Add ${song.title} to playlist',
                                  onPressed: _adding.contains(song.id)
                                      ? null
                                      : () => _add(song),
                                  icon: const AppIcon(
                                    Icons.add_circle_outline_rounded,
                                  ),
                                )
                              : widget.collections == null
                              ? const AppIcon(Icons.play_arrow_rounded)
                              : SongActions(
                                  collections: widget.collections!,
                                  mixStore: widget.playback.mixStore,
                                  suggestions: _songs,
                                  song: song,
                                ),
                          onTap: () {
                            FocusScope.of(context).unfocus();
                            if (widget.onSongSelected != null) {
                              _add(song);
                              return;
                            }
                            // Snapshot the loaded results so later paging/searching
                            // cannot mutate a queue while the native player loads.
                            widget.playback.playAlbum(
                              widget.client,
                              List.of(_songs),
                              index,
                            );
                          },
                        );
                      },
                    ),
                  ],
                  if ((_filter == _SearchPage.all ||
                          _filter == _SearchPage.songs) &&
                      _moreSongs &&
                      !_previewLibrary)
                    SliverToBoxAdapter(
                      child: TextButton(
                        onPressed: _busy
                            ? null
                            : () => _load(_revision, page: _SearchPage.songs),
                        child: const Text('More songs'),
                      ),
                    ),
                  if (!_busy && _error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          children: [
                            Text(_error!, textAlign: TextAlign.center),
                            TextButton(
                              onPressed: () =>
                                  _load(_revision, page: _failedPage),
                              child: const Text('Retry search'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (!_busy &&
                      _error == null &&
                      _query.isNotEmpty &&
                      (_filter == _SearchPage.all
                          ? _albums.isEmpty &&
                                _songs.isEmpty &&
                                _artists.isEmpty
                          : switch (_filter) {
                              _SearchPage.artists => _artists.isEmpty,
                              _SearchPage.albums => _albums.isEmpty,
                              _SearchPage.songs => _songs.isEmpty,
                              _SearchPage.all => false,
                            }))
                    SliverToBoxAdapter(
                      child: _message(
                        _online ? 'No library matches.' : 'No matches. Try another album, song, or artist name.',
                      ),
                    ),
                  if (_previewLibrary &&
                      (_albums.length > 4 ||
                          _songs.length > 5 ||
                          _artists.length > 3))
                    SliverToBoxAdapter(
                      child: TextButton(
                        onPressed: () =>
                            setState(() => _expandedLibrary = true),
                        child: const Text('Show all library matches'),
                      ),
                    ),
                  if (_online && _query.isNotEmpty)
                    ExternalMusicPage(
                      key: const ValueKey('online-search-results'),
                      client: widget.client,
                      playback: widget.playback,
                      sources: widget.sources,
                      searchQuery: _query,
                      refreshRevision: _onlineRefresh,
                      showTracks:
                          _filter == _SearchPage.all ||
                          _filter == _SearchPage.songs,
                      showAlbums:
                          _filter == _SearchPage.all ||
                          _filter == _SearchPage.albums,
                      showArtists:
                          _filter == _SearchPage.all ||
                          _filter == _SearchPage.artists,
                    ),
                ],
                const SliverToBoxAdapter(child: DockSpacer()),
              ],
            ),
          ),
        );
}
