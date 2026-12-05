import 'package:hyperstream_client/widgets/app_icon.dart';

import 'dart:async';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app_theme.dart';
import '../../models/library.dart';
import '../../models/source_reference.dart';
import '../../services/library_collections.dart';
import '../../services/navidrome_client.dart';
import '../../services/playback_service.dart';
import '../../services/camera_service.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/music_source_icon.dart';
import '../library/collection_actions.dart';
import '../library/cover_art.dart';
import '../playlists/playlist_mix_editor.dart';
import 'volume_button.dart';
import 'playback_settings_group.dart';
import 'recording_choice_sheet.dart';
import 'player_actions.dart';
import '../../services/music_provider.dart';
import 'audio_share_dialog.dart';
import '../../widgets/glass_overlays.dart';
import '../../widgets/edge_back_gesture.dart';
import '../playlists/playlist_dialogs.dart';
import '../search/source_import_action.dart';
import '../../services/player_snapshot.dart';
import 'output_button.dart';
import 'tempo_button.dart';
import 'remote_send_action.dart';
import 'e3/album_palette.dart';
import 'e3/aurora_background.dart';
import 'e3/controls.dart';
import 'e3/player_artwork.dart';

part 'now_playing_part.dart';
part 'e3_now_playing_part.dart';
part 'camera_page.dart';

Future<void> _showPlaybackDiagnostics(
  BuildContext context,
  PlaybackService playback,
) {
  final report = playback.diagnostics.report(
    appVersion: const String.fromEnvironment('HYPERSTREAM_VERSION'),
    platform: Theme.of(context).platform.name.toLowerCase(),
  );
  return showGlassSheet<void>(
    context: context,
    builder: (context) => FractionallySizedBox(
      heightFactor: .7,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Playback diagnostics',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 12),
            const Text(
              'Recent playback stages and safe error codes. No accounts, song names, addresses, or stream links. Nothing is sent automatically.',
            ),
            const SizedBox(height: 12),
            Expanded(
              child: SingleChildScrollView(child: SelectableText(report)),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Done'),
                ),
                TextButton(
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: report));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Playback diagnostics copied'),
                        ),
                      );
                    }
                  },
                  child: const Text('Copy diagnostics'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

String _time(Duration value) =>
    '${value.inMinutes}:${(value.inSeconds % 60).toString().padLeft(2, '0')}';

Future<void> _showNowPlaying(
  BuildContext context, {
  required PlaybackService playback,
  required NavidromeClient client,
  LibraryCollections? collections,
  ValueChanged<Album>? onAlbum,
  ValueChanged<Artist>? onArtist,
  bool showCamera = true,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: false,
    backgroundColor: Colors.transparent,
    showDragHandle: false,
    constraints: const BoxConstraints(maxWidth: 1100),
    builder: (sheetContext) => MediaQuery(
      // The modal removes top padding; restore that inset from the live view,
      // while keeping accessibility and rotation updates from its MediaQuery.
      data: MediaQuery.of(sheetContext).copyWith(
        padding: MediaQuery.paddingOf(sheetContext).copyWith(
          top:
              View.of(sheetContext).padding.top /
              View.of(sheetContext).devicePixelRatio,
        ),
      ),
      child: _NowPlaying(
        playback: playback,
        client: client,
        collections: collections,
        onAlbum: onAlbum,
        onArtist: onArtist,
        showCamera: showCamera,
      ),
    ),
  );
}

class PlayerControls extends StatelessWidget {
  const PlayerControls({
    super.key,
    required this.playback,
    required this.client,
    this.collections,
    this.compact = false,
    this.onAlbum,
    this.onArtist,
  });
  final PlaybackService playback;
  final NavidromeClient client;
  final LibraryCollections? collections;
  final bool compact;
  final ValueChanged<Album>? onAlbum;
  final ValueChanged<Artist>? onArtist;

  @override
  Widget build(BuildContext context) => _PlaybackView(
    playback: playback,
    builder: (context, item, state) {
      if (item == null && state.processingState != AudioProcessingState.error) {
        return compact
            ? const GlassSurface(
                radius: 28,
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Not playing', maxLines: 1),
                ),
              )
            : const SizedBox.shrink();
      }
      final labels = InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _showNowPlaying(
          context,
          playback: playback,
          client: client,
          collections: collections,
          onAlbum: onAlbum,
          onArtist: onArtist,
        ),
        child: Semantics(
          button: true,
          label: 'Open now playing',
          child: Row(
            children: [
              if (!compact)
                SizedBox(
                  width: 42,
                  height: 42,
                  child: CoverArt(
                    client: client,
                    id: item?.extras?['coverArtId'] as String?,
                    externalUri: publicArtwork(item?.extras?['sourceArtwork']),
                    sourceId: item?.extras?['sourceId'] as String?,
                    radius: 12,
                  ),
                ),
              if (!compact) const SizedBox(width: 10),
              Expanded(child: _TrackLabels(item: item)),
            ],
          ),
        ),
      );
      final controls = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Previous(playback: playback, state: state),
          _PlayButton(playback: playback, item: item, state: state),
          _Next(playback: playback, state: state),
          if (!compact) VolumeButton(playback: playback),
        ],
      );
      return Padding(
        padding: compact
            ? EdgeInsets.zero
            : const EdgeInsets.fromLTRB(12, 6, 12, 8),
        child: GlassSurface(
          radius: 28,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(compact ? 18 : 12, 8, 12, 8),
                child: LayoutBuilder(
                  builder: (context, bounds) {
                    final narrow =
                        !compact &&
                        (bounds.maxWidth < 330 ||
                            MediaQuery.textScalerOf(context).scale(1) > 1.2);
                    return IconButtonTheme(
                      data: IconButtonThemeData(
                        style: IconButton.styleFrom(
                          minimumSize: const Size(44, 44),
                          maximumSize: const Size(44, 44),
                          padding: EdgeInsets.zero,
                        ),
                      ),
                      child: narrow
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                labels,
                                const SizedBox(height: 4),
                                controls,
                              ],
                            )
                          : Row(
                              children: [
                                Expanded(child: labels),
                                const SizedBox(width: 4),
                                controls,
                              ],
                            ),
                    );
                  },
                ),
              ),
              _PlayerErrors(playback: playback, state: state),
              StreamBuilder<Duration>(
                stream: playback.positionStream,
                initialData: playback.position,
                builder: (context, snapshot) {
                  final duration = item?.duration?.inMilliseconds ?? 0;
                  final busy =
                      state.processingState == AudioProcessingState.loading ||
                      state.processingState == AudioProcessingState.buffering;
                  return LinearProgressIndicator(
                    minHeight: 1.5,
                    color: Theme.of(context).colorScheme.onSurface
                        .withValues(alpha: .6),
                    value: busy
                        ? null
                        : duration <= 0
                        ? 0
                        : ((snapshot.data?.inMilliseconds ?? 0) / duration)
                              .clamp(0, 1),
                    backgroundColor: Colors.transparent,
                  );
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _TrackLabels extends StatelessWidget {
  const _TrackLabels({required this.item});
  final MediaItem? item;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        item?.title ?? 'Nothing playing',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.titleSmall,
      ),
      Text(
        item?.artist ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    ],
  );
}

class _Previous extends StatelessWidget {
  const _Previous({
    required this.playback,
    required this.state,
    this.large = false,
  });
  final PlaybackService playback;
  final PlaybackState state;
  final bool large;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Previous track',
    color: Theme.of(context).colorScheme.onSurface,
    iconSize: large ? 38 : 24,
    onPressed:
        state.controls.contains(MediaControl.skipToPrevious) &&
            state.processingState != AudioProcessingState.error
        ? playback.skipToPrevious
        : null,
    icon: const AppIcon(Icons.skip_previous_rounded),
  );
}

class _Next extends StatelessWidget {
  const _Next({
    required this.playback,
    required this.state,
    this.large = false,
  });
  final PlaybackService playback;
  final PlaybackState state;
  final bool large;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Next track',
    color: Theme.of(context).colorScheme.onSurface,
    iconSize: large ? 38 : 24,
    onPressed:
        state.controls.contains(MediaControl.skipToNext) &&
            state.processingState != AudioProcessingState.error
        ? playback.skipToNext
        : null,
    icon: const AppIcon(Icons.skip_next_rounded),
  );
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({
    required this.playback,
    required this.item,
    required this.state,
  });
  final PlaybackService playback;
  final MediaItem? item;
  final PlaybackState state;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: state.playing ? 'Pause' : 'Play',
    color: Theme.of(context).colorScheme.onSurface,
    iconSize: 28,
    onPressed: item == null && !playback.canRetryPlayback
        ? null
        : state.playing
        ? playback.pause
        : playback.play,
    icon: AppIcon(
      state.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
    ),
  );
}

class _PlayerErrors extends StatelessWidget {
  const _PlayerErrors({required this.playback, required this.state});
  final PlaybackService playback;
  final PlaybackState state;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (state.processingState == AudioProcessingState.error)
        Padding(
          padding: const EdgeInsets.all(12),
          child: Text(state.errorMessage ?? 'Playback failed.'),
        ),
      if (playback.reconnecting)
        TextButton(
          onPressed: playback.pause,
          child: const Text('Stop retrying'),
        ),
      if (state.processingState == AudioProcessingState.error)
        if (playback.recordingChoice case final choice?)
          TextButton(
            onPressed: () async {
              final selected = await chooseSpotifyRecording(context, choice);
              if (selected == null || !context.mounted) return;
              try {
                await playback.playRecordingChoice(choice, selected);
              } on SourceException catch (failure) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(failure.message)));
                }
              }
            },
            child: const Text('Choose recording'),
          ),
      if (state.processingState == AudioProcessingState.error)
        TextButton(
          onPressed: () => _showPlaybackDiagnostics(context, playback),
          child: const Text('Playback details'),
        ),
      ValueListenableBuilder<String?>(
        valueListenable: playback.settingsError,
        builder: (context, error, _) => error == null
            ? const SizedBox.shrink()
            : Padding(padding: const EdgeInsets.all(12), child: Text(error)),
      ),
      ValueListenableBuilder<String?>(
        valueListenable: playback.continuityNotice,
        builder: (context, notice, _) => notice == null
            ? const SizedBox.shrink()
            : Padding(padding: const EdgeInsets.all(12), child: Text(notice)),
      ),
    ],
  );
}

class _SeekBar extends StatefulWidget {
  const _SeekBar({
    required this.playback,
    required this.item,
    required this.state,
  });
  final PlaybackService playback;
  final MediaItem? item;
  final PlaybackState state;
  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  double? _drag;
  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    stream: widget.playback.positionStream,
    initialData: widget.playback.position,
    builder: (context, snapshot) {
      final duration = widget.item?.duration ?? Duration.zero;
      final max = duration.inMilliseconds.toDouble();
      final position =
          (_drag ?? (snapshot.data ?? Duration.zero).inMilliseconds.toDouble())
              .clamp(0.0, max > 0 ? max : 1.0);
      final enabled =
          max > 0 && widget.state.processingState == AudioProcessingState.ready;
      return Column(
        children: [
          Slider(
            value: position,
            max: max > 0 ? max : 1,
            semanticFormatterCallback: (value) =>
                '${_time(Duration(milliseconds: value.round()))} of ${_time(duration)}',
            onChanged: enabled
                ? (value) => setState(() => _drag = value)
                : null,
            onChangeEnd: enabled
                ? (value) async {
                    await widget.playback.seek(
                      Duration(milliseconds: value.round()),
                    );
                    if (mounted) setState(() => _drag = null);
                  }
                : null,
          ),
          DefaultTextStyle(
            style: Theme.of(context).textTheme.bodySmall!.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_time(Duration(milliseconds: position.round()))),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: _AudioDetails(item: widget.item),
                  ),
                ),
                Text(
                  '-${_time(duration - Duration(milliseconds: position.round()))}',
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

class _AudioDetails extends StatelessWidget {
  const _AudioDetails({required this.item, this.plain = false});
  final MediaItem? item;

  /// E3 Now Playing: quiet, left-aligned caption text beside the title with
  /// no tooltip, gesture or button semantics. One static readout for
  /// assistive technology, including the approximate-bitrate explanation.
  final bool plain;

  @override
  Widget build(BuildContext context) {
    if (item == null) return const SizedBox.shrink();
    final id =
        item!.extras?['playbackSourceId'] as String? ??
        item!.extras?['sourceId'] as String? ??
        'navidrome';
    final details = item!.extras?['audioDetails'] as String? ?? '';
    final label = id == 'navidrome'
        ? ['Navidrome', if (details.isNotEmpty) details].join(' · ')
        : details;
    const approximateNote =
        'Approximate file bitrate, including container overhead.';
    final approximate = label.contains('≈');
    if (plain) {
      if (label.isEmpty) return const SizedBox.shrink();
      return IgnorePointer(
        child: Semantics(
          key: const ValueKey('now-playing-audio-details'),
          container: true,
          label: approximate ? '$label. $approximateNote' : label,
          excludeSemantics: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              MusicSourceIcon(
                sourceId: id,
                name: musicSourceName(id),
                size: 13,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Tooltip(
      message: approximate ? '$label\n$approximateNote' : label,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          MusicSourceIcon(sourceId: id, name: musicSourceName(id), size: 16),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
  }
}

class _PlaybackView extends StatelessWidget {
  const _PlaybackView({required this.playback, required this.builder});
  final PlaybackService playback;
  final Widget Function(BuildContext, MediaItem?, PlaybackState) builder;
  @override
  Widget build(BuildContext context) => StreamBuilder<MediaItem?>(
    stream: playback.mediaItem,
    initialData: playback.mediaItem.value,
    builder: (context, item) => StreamBuilder<PlaybackState>(
      stream: playback.playbackState,
      initialData: playback.playbackState.value,
      builder: (context, state) => builder(context, item.data, state.data!),
    ),
  );
}
