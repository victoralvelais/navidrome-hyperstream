import 'package:flutter/material.dart';

import '../../models/library.dart';
import '../../services/navidrome_client.dart';
import '../../services/playlist_mix.dart';
import 'song_transition_editor.dart';

Future<void> openTrackConnections(
  BuildContext context, {
  required NavidromeClient client,
  required MixStore store,
  required Track song,
  Iterable<Track> suggestions = const [],
}) {
  final tracks = suggestions.toList();
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => PlaylistMixEditor(
        client: client,
        store: store,
        initialSource: song,
        suggestions: tracks,
      ),
    ),
  );
}

class TrackConnectionsButton extends StatelessWidget {
  const TrackConnectionsButton({
    super.key,
    required this.client,
    required this.store,
    required this.song,
    this.suggestions = const [],
  });

  final NavidromeClient client;
  final MixStore store;
  final Track song;
  final Iterable<Track> suggestions;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Song Transitions for ${song.title}',
    icon: const Icon(Icons.link_rounded),
    onPressed: () => openTrackConnections(
      context,
      client: client,
      store: store,
      song: song,
      suggestions: suggestions,
    ),
  );
}

class PlaylistMixEditor extends StatefulWidget {
  const PlaylistMixEditor({
    super.key,
    required this.client,
    this.playlist,
    this.initialSource,
    this.suggestions = const [],
    required this.store,
  });
  final NavidromeClient client;
  final MusicPlaylist? playlist;
  final Track? initialSource;
  final List<Track> suggestions;
  final MixStore store;

  @override
  State<PlaylistMixEditor> createState() => _PlaylistMixEditorState();
}

class _PlaylistMixEditorState extends State<PlaylistMixEditor> {
  late final account = widget.store.forClient(widget.client);
  late final mix = widget.playlist == null
      ? PlaylistMix()
      : account.playlist('playlist/${widget.playlist!.id}');
  late final entries = mix.entries(widget.playlist?.tracks ?? const []);
  late Track? source = widget.initialSource;

  Future<void> _change(VoidCallback change) async {
    setState(change);
    await widget.store.save();
    if (mounted && widget.store.notice != null) setState(() {});
  }

  Future<Track?> _pick(String label) async {
    final picker = _TrackPicker(
      widget.client,
      widget.playlist?.tracks ?? widget.suggestions,
      label,
    );
    return showSearch<Track?>(context: context, delegate: picker);
  }

  Future<void> _link(Track from, [TrackConnection? existing]) async {
    final target = existing?.target ?? await _pick('Choose the next song');
    if (!mounted || target == null) return;
    final key = mixTrackId(from);
    if (mixTrackId(target) == key) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Choose another song for this transition.'),
        ),
      );
      return;
    }
    final links = account.links[key] ?? [];
    final i = links.indexWhere(
      (l) => mixTrackId(l.target) == mixTrackId(target),
    );
    final result = await showSongTransitionEditor(
      context,
      from: from,
      to: target,
      initial: i < 0 ? null : links[i].cue,
      percent: i < 0 ? 50 : links[i].percent,
      crossfadeSupported: widget.store.crossfadeSupported,
    );
    if (!mounted || result == null) return;
    await _change(() {
      account.sources[key] = from;
      final list = account.links.putIfAbsent(key, () => []);
      final at = list.indexWhere(
        (l) => mixTrackId(l.target) == mixTrackId(target),
      );
      final link = TrackConnection(
        target,
        result.$2!,
        result.$1.isDefault ? null : result.$1,
      );
      // Keep the link's place: the first winning link is the one played next.
      if (at < 0) {
        list.add(link);
      } else {
        list[at] = link;
      }
    });
  }

  Future<void> _cue(List<String> order, int i) async {
    final a = order[i], b = order[i + 1];
    final from = entries[a]!, to = entries[b]!;
    final key = mix.pair(a, b);
    final prior = i == 0 ? null : mix.cues[mix.pair(order[i - 1], a)];
    final next = i + 2 >= order.length
        ? null
        : mix.cues[mix.pair(b, order[i + 2])];
    final result = await showSongTransitionEditor(
      context,
      from: from,
      to: to,
      initial: mix.cues[key],
      crossfadeSupported: widget.store.crossfadeSupported,
      outgoingStartMs: prior?.entryMs ?? 0,
      incomingEndMs: next?.exitMs,
      validate: (cue) {
        if ((cue.exitMs ?? from.duration.inMilliseconds) <=
                (prior?.entryMs ?? 0) ||
            (next?.exitMs != null && cue.entryMs >= next!.exitMs!)) {
          return 'Each song must start before its exit.';
        }
        return null;
      },
    );
    if (!mounted || result == null) return;
    await _change(() {
      if (result.$1.isDefault) {
        mix.cues.remove(key);
      } else {
        mix.cues[key] = result.$1;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final order = mix.sequence(entries);
    final editable =
        widget.playlist?.owner == widget.client.username &&
        widget.playlist?.readOnly == false;
    final selected = source;
    final links = selected == null
        ? <TrackConnection>[]
        : account.links[mixTrackId(selected)] ?? <TrackConnection>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.playlist == null
              ? 'Song Transitions'
              : '${widget.playlist!.name} mix',
        ),
      ),
      body: SafeArea(
        child: ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          itemCount: 1 + (editable && mix.strict ? order.length : 0),
          itemBuilder: (context, index) {
            if (index == 0) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.store.notice case final String notice)
                    Text(notice),
                  if (widget.playlist != null) ...[
                    const Text(
                      'Mix settings apply the next time you start this playlist on this device.',
                    ),
                    SwitchListTile(
                      title: const Text('Allow Song Transitions'),
                      value: mix.connections && !(editable && mix.strict),
                      onChanged: editable && mix.strict
                          ? null
                          : (v) => _change(() => mix.connections = v),
                    ),
                    Text(
                      'Song Transitions',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ],
                  const Text(
                    'Pair a song with what plays next anywhere in your library. Each time the first song is queued, each pairing gets one chance to play next, using its cue points and crossfade.',
                  ),
                  TextButton(
                    onPressed: () async {
                      final track = await _pick('Choose source track');
                      if (mounted && track != null) {
                        setState(() => source = track);
                      }
                    },
                    child: Text(
                      selected == null
                          ? 'Choose source track'
                          : '${selected.title} · Change source',
                    ),
                  ),
                  if (selected == null)
                    for (final entry in account.sources.entries)
                      ListTile(
                        title: Text(entry.value.title),
                        subtitle: Text(entry.value.artist),
                        onTap: () => setState(() => source = entry.value),
                      ),
                  if (selected != null) ...[
                    for (final link in links)
                      ListTile(
                        title: Text(link.target.title),
                        subtitle: Text(
                          '${link.percent}% chance · ${describeTransition(link.cue)}',
                        ),
                        onTap: () => _link(selected, link),
                        trailing: IconButton(
                          tooltip: 'Remove Song Transition',
                          icon: const Icon(Icons.close),
                          onPressed: () => _change(() {
                            links.remove(link);
                            if (links.isEmpty) {
                              final key = mixTrackId(selected);
                              account.links.remove(key);
                              account.sources.remove(key);
                            }
                          }),
                        ),
                      ),
                    TextButton(
                      onPressed: () => _link(selected),
                      child: const Text('Add Song Transition'),
                    ),
                  ],
                  if (editable)
                    SwitchListTile(
                      title: const Text('Strict manual sequence'),
                      subtitle: const Text(
                        'Keep this order on shuffle and play its Song Transitions.',
                      ),
                      value: mix.strict,
                      onChanged: (v) => _change(() => mix.strict = v),
                    ),
                ],
              );
            }
            final i = index - 1;
            final track = entries[order[i]]!;
            final key = i + 1 < order.length
                ? mix.pair(order[i], order[i + 1])
                : null;
            final cue = mix.cues[key];
            void move(int to) => _change(() {
              final item = order.removeAt(i);
              order.insert(to, item);
              mix.order = order;
            });
            return Column(
              children: [
                ListTile(
                  title: Text('${i + 1}. ${track.title}'),
                  subtitle: Text(track.artist),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Move up',
                        onPressed: i > 0 ? () => move(i - 1) : null,
                        icon: const Icon(Icons.arrow_upward),
                      ),
                      IconButton(
                        tooltip: 'Move down',
                        onPressed: i + 1 < order.length
                            ? () => move(i + 1)
                            : null,
                        icon: const Icon(Icons.arrow_downward),
                      ),
                    ],
                  ),
                ),
                if (key != null)
                  ListTile(
                    title: Text(
                      'Transition to ${entries[order[i + 1]]!.title}',
                    ),
                    subtitle: Text(describeTransition(cue)),
                    onTap: () => _cue(order, i),
                    trailing: cue == null
                        ? null
                        : IconButton(
                            tooltip: 'Clear transition',
                            icon: const Icon(Icons.close),
                            onPressed: () =>
                                _change(() => mix.cues.remove(key)),
                          ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class PlaylistConnectionsSwitch extends StatelessWidget {
  const PlaylistConnectionsSwitch({
    super.key,
    required this.client,
    required this.store,
    required this.mixKey,
  });
  final NavidromeClient client;
  final MixStore store;
  final String mixKey;

  @override
  Widget build(BuildContext context) {
    final mix = store.forClient(client).playlist(mixKey);
    return StatefulBuilder(
      builder: (context, refresh) => SwitchListTile(
        title: const Text('Allow Song Transitions'),
        value: mix.connections,
        onChanged: (value) async {
          refresh(() => mix.connections = value);
          await store.save();
          if (context.mounted && store.notice != null) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(store.notice!)));
          }
        },
      ),
    );
  }
}

class _TrackPicker extends SearchDelegate<Track?> {
  _TrackPicker(this.client, this.tracks, String label)
    : super(searchFieldLabel: label);
  final NavidromeClient client;
  final List<Track> tracks;
  String? previous;
  Future<LibrarySearchResults>? request;
  @override
  List<Widget> buildActions(BuildContext context) => [
    IconButton(
      tooltip: 'Search library',
      icon: const Icon(Icons.search),
      onPressed: () => showResults(context),
    ),
  ];
  @override
  Widget buildLeading(BuildContext context) =>
      BackButton(onPressed: () => close(context, null));
  Widget _list(List<Track> values) => ListView.builder(
    itemCount: values.length,
    itemBuilder: (context, i) => ListTile(
      title: Text(values[i].title),
      subtitle: Text(values[i].artist),
      onTap: () => close(context, values[i]),
    ),
  );
  @override
  Widget buildSuggestions(BuildContext context) {
    final term = query.toLowerCase();
    return _list(
      tracks
          .where((t) => '${t.title} ${t.artist}'.toLowerCase().contains(term))
          .toList(),
    );
  }

  @override
  Widget buildResults(BuildContext context) {
    if (query.trim().isEmpty) return buildSuggestions(context);
    if (previous != query) {
      previous = query;
      request = client.search(query, albumCount: 0, songCount: 100);
    }
    return FutureBuilder<LibrarySearchResults>(
      future: request,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return const Center(child: Text('Library search failed.'));
        }
        final songs = snapshot.data?.tracks ?? [];
        if (songs.isEmpty) {
          return const Center(child: Text('No matching tracks.'));
        }
        return _list(songs);
      },
    );
  }
}
