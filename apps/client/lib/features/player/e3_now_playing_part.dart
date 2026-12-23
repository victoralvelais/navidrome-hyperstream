part of 'player_controls.dart';

/// E3's presentation wired directly to Hyperstream's single playback service.
/// No demo player, timers, volume or queue state is duplicated here.
class _NowPlaying extends StatefulWidget {
  const _NowPlaying({
    required this.playback,
    required this.client,
    this.collections,
    this.onAlbum,
    this.onArtist,
    this.showCamera = true,
  });
  final PlaybackService playback;
  final NavidromeClient client;
  final LibraryCollections? collections;
  final ValueChanged<Album>? onAlbum;
  final ValueChanged<Artist>? onArtist;
  final bool showCamera;
  @override
  State<_NowPlaying> createState() => _NowPlayingState();
}

class _NowPlayingState extends State<_NowPlaying> {
  PlaybackService get playback => widget.playback;
  final _snapshotKey = GlobalKey();
  final _coverKey = GlobalKey();
  AlbumPalette _palette = AlbumPalette.fallback;
  bool _sharing = false;

  /// True only while the snapshot is captured: the AirPlay control shows its
  /// Flutter placeholder instead of the native view for that frame.
  bool _capturing = false;

  void _visitLibrary(VoidCallback action) {
    final route = ModalRoute.of(context);
    Navigator.of(context).popUntil((candidate) => candidate == route);
    Navigator.pop(context);
    action();
  }

  Widget _actions(Track track) => NowPlayingTrackActions(
    song: track,
    playback: playback,
    collections: widget.collections!,
    onAlbum: widget.onAlbum == null
        ? null
        : (album) => _visitLibrary(() => widget.onAlbum!(album)),
    onArtist: widget.onArtist == null
        ? null
        : (artist) => _visitLibrary(() => widget.onArtist!(artist)),
  );

  void _queue(BuildContext context) => showGlassSheet<void>(
    context: context,
    pullFromList: true,
    padBottomSafeArea: false,
    builder: (_) => _QueuePage(
      playback: playback,
      client: widget.client,
      collections: widget.collections,
      trackActions: _actions,
    ),
  );

  Future<void> _snapshot() async {
    if (_sharing) return;
    _sharing = true;
    // Swap the native AirPlay view for its Flutter placeholder while the
    // canvas is captured; the image is then cropped to the cover and title,
    // so controls and private provider diagnostics never appear in it.
    setState(() => _capturing = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final boundary =
          _snapshotKey.currentContext?.findRenderObject()
              as RenderRepaintBoundary?;
      final cover = _coverKey.currentContext?.findRenderObject() as RenderBox?;
      if (boundary == null || cover == null) return;
      final origin = cover.localToGlobal(Offset.zero, ancestor: boundary);
      final ratio = (1200 / cover.size.width).clamp(1.0, 3.0);
      final canvasImage = await boundary.toImage(pixelRatio: ratio);
      late final ui.Image image;
      try {
        final target = Rect.fromLTWH(
          0,
          0,
          (cover.size.width * ratio).floorToDouble(),
          (cover.size.height * ratio).floorToDouble(),
        );
        final recorder = ui.PictureRecorder();
        Canvas(recorder)
          ..drawRect(target, Paint()..color = _palette.deep)
          ..drawImageRect(
            canvasImage,
            Rect.fromLTWH(
              origin.dx * ratio,
              origin.dy * ratio,
              target.width,
              target.height,
            ),
            target,
            Paint()..filterQuality = FilterQuality.medium,
          );
        final picture = recorder.endRecording();
        try {
          image = await picture.toImage(
            target.width.toInt(),
            target.height.toInt(),
          );
        } finally {
          picture.dispose();
        }
      } finally {
        canvasImage.dispose();
      }
      if (mounted) setState(() => _capturing = false);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null || !mounted) return;
        final saved = await PlayerSnapshot.share(data.buffer.asUint8List());
        if (mounted && saved) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Snapshot saved to Downloads.')),
          );
        }
      } finally {
        image.dispose();
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not share this snapshot. Try again.'),
          ),
        );
      }
    } finally {
      _sharing = false;
      if (mounted && _capturing) setState(() => _capturing = false);
    }
  }

  /// Null when this device and track can hand a genuine audio file to the
  /// system share sheet; otherwise an honest reason that it cannot.
  String? _audioShareIssue(Track? track) {
    if (track == null) return 'Nothing is playing';
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) {
      return 'Available on iPhone and iPad';
    }
    final source = track.source;
    if (source?.allowsDownload == false) return bandcampStreamOnlyMessage;
    if (source != null && !source.available) {
      return 'This recording is unavailable from its source';
    }
    return null;
  }

  String _audioShareSource(Track track) => track.source == null
      ? 'Original file from your library'
      : 'File from ${musicSourceName(track.source!.sourceId)}';

  Future<void> _shareAudio(Track track) async {
    if (_sharing) return;
    _sharing = true;
    try {
      await shareSourceAudioFile(context, widget.client, track);
    } on NavidromeException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.message)));
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not share this audio file. Try again.'),
          ),
        );
      }
    } finally {
      _sharing = false;
    }
  }

  /// One More panel at a time: tempo, sleep and rating open as pages inside
  /// it, and anything that needs its own screen, dialog or share sheet closes
  /// More first and then runs from the player.
  Future<void> _more(BuildContext playerContext) async {
    final result = await showGlassSheet<(String, Track?)>(
      context: playerContext,
      useSafeArea: true,
      builder: (context) => ConstrainedBox(
        // Size to content; scroll only when the content outgrows the screen.
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .85,
        ),
        child: _E3MoreSheet(
          playback: playback,
          client: widget.client,
          collections: widget.collections,
          showCamera: widget.showCamera && CameraService.supported,
          canOpenAlbum: widget.onAlbum != null,
          canOpenArtist: widget.onArtist != null,
          audioShareIssue: _audioShareIssue,
          audioShareSource: _audioShareSource,
        ),
      ),
    );
    if (!mounted || result == null) return;
    final (action, track) = result;
    switch (action) {
      case 'audio':
        if (track != null) await _shareAudio(track);
      case 'snapshot':
        await _snapshot();
      case 'camera':
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => CameraPage(
              playback: playback,
              client: widget.client,
              collections: widget.collections,
            ),
          ),
        );
      case 'details':
        await _showPlaybackDiagnostics(context, playback);
      case 'connections' when track != null:
        await openTrackConnections(
          context,
          client: widget.client,
          store: playback.mixStore,
          song: track,
          suggestions: playback.queueTracks,
        );
      case 'remote' when track != null:
        await sendSongToRemote(context, widget.client, track);
      case 'copy' when track != null:
        await Clipboard.setData(
          ClipboardData(
            text: '${track.title} — ${track.artist}\n${track.album}',
          ),
        );
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('Song details copied.')));
        }
      case 'mix' || 'album' || 'artist' || 'playlist'
          when track != null && widget.collections != null:
        await runNowPlayingSongAction(
          context,
          action,
          song: track,
          playback: playback,
          collections: widget.collections!,
          onAlbum: widget.onAlbum == null
              ? null
              : (album) => _visitLibrary(() => widget.onAlbum!(album)),
          onArtist: widget.onArtist == null
              ? null
              : (artist) => _visitLibrary(() => widget.onArtist!(artist)),
        );
    }
  }

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
    heightFactor: 1,
    child: Semantics(
      label: 'Music player',
      onDismiss: () => Navigator.pop(context),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.maybePop(context),
        },
        child: Focus(
          autofocus: true,
          child: EdgeBackGesture(
            onBack: () => Navigator.pop(context),
            child: _PlaybackView(
              playback: playback,
              builder: (context, item, state) => PlayerArtwork(
                client: widget.client,
                coverArt: item?.extras?['coverArtId'] as String?,
                externalUri: publicArtwork(item?.extras?['sourceArtwork']),
                builder: (context, image, palette) {
                  final theme = Theme.of(context);
                  // This art-led canvas is intentionally dark in either app theme.
                  // Preserve the user's font and icon family, and adapt only contrast.
                  final scheme =
                      ColorScheme.fromSeed(
                        seedColor: palette.accent,
                        brightness: Brightness.dark,
                      ).copyWith(
                        primary: palette.accent,
                        surface: palette.deep,
                        onSurface: Colors.white,
                      );
                  return Theme(
                    data: hyperstreamTheme(Brightness.dark).copyWith(
                      platform: theme.platform,
                      visualDensity: theme.visualDensity,
                      colorScheme: scheme,
                      iconTheme: theme.iconTheme.copyWith(color: Colors.white),
                      iconButtonTheme: IconButtonThemeData(
                        style: IconButton.styleFrom(
                          foregroundColor: Colors.white,
                          disabledForegroundColor: Colors.white38,
                        ),
                      ),
                      textTheme: theme.textTheme.apply(
                        bodyColor: Colors.white,
                        displayColor: Colors.white,
                      ),
                    ),
                    child: Builder(
                      builder: (context) =>
                          _page(context, item, state, image, palette),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _page(
    BuildContext context,
    MediaItem? item,
    PlaybackState state,
    ImageProvider? image,
    AlbumPalette palette,
  ) {
    _palette = palette;
    final effects = GlassScope.effectsEnabled(context);
    final running =
        state.playing &&
        state.processingState == AudioProcessingState.ready &&
        !MediaQuery.disableAnimationsOf(context) &&
        effects &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.of(context)?.isCurrent != false;
    final track = playback.trackAt(state.queueIndex ?? -1);
    final favorite =
        track != null && track.source == null && widget.collections != null
        ? SizedBox.square(
            dimension: 48,
            child: FavoriteButton(
              collections: widget.collections!,
              song: track,
            ),
          )
        : null;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: palette.deep,
        body: ClipRect(
          child: Stack(
            children: [
              if (effects)
                Positioned.fill(
                  child: AuroraBackground(
                    key: const ValueKey('now-playing-aurora'),
                    palette: palette,
                    running: running,
                  ),
                ),
              LayoutBuilder(
                builder: (context, bounds) {
                  final wide = bounds.maxWidth >= 700;
                  final safe = MediaQuery.paddingOf(context);
                  final short = wide && bounds.maxHeight < 500;
                  final bottom = safe.bottom + (short ? 8 : 16);
                  final wideTop = safe.top + (short ? 8 : 24);
                  final coverSize = wide
                      ? _wideCoverSize(
                          context,
                          bounds,
                          safe,
                          wideTop,
                          bottom,
                          item,
                        )
                      : bounds.maxWidth;
                  final coverHeight = wide
                      ? coverSize
                      : _E3Cover.heightFor(context, coverSize);
                  final cover = RepaintBoundary(
                    key: _coverKey,
                    child: _E3Cover(
                      image: image,
                      palette: palette,
                      item: item,
                      size: coverSize,
                      height: coverHeight,
                      wide: wide,
                      running: running,
                      favorite: favorite,
                    ),
                  );
                  // The art, its feathered underlay and the controls share one
                  // canvas, so scrolling on small screens moves them together
                  // and there is never a seam between the cover and controls.
                  Widget canvas(Widget content) => SingleChildScrollView(
                    key: const ValueKey('now-playing-scroll'),
                    child: RepaintBoundary(
                      key: _snapshotKey,
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: _E3Underlay(
                              image: image,
                              blur: effects,
                              palette: palette,
                              tile: coverSize,
                              wide: wide,
                            ),
                          ),
                          content,
                        ],
                      ),
                    ),
                  );
                  // One compact group with fixed rhythm, centred in the spare
                  // height below the title, so tall phones never open large
                  // gaps between rows and short ones simply scroll.
                  Widget controls(double minHeight, {Widget? lead}) =>
                      ConstrainedBox(
                        constraints: BoxConstraints(minHeight: minHeight),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 22),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              lead ?? const SizedBox.shrink(),
                              Padding(
                                padding: const EdgeInsets.only(top: 14),
                                child: RepaintBoundary(
                                  child: _controlGroup(
                                    context,
                                    item,
                                    state,
                                    palette,
                                    running,
                                  ),
                                ),
                              ),
                              const SizedBox.shrink(),
                            ],
                          ),
                        ),
                      );
                  if (wide) {
                    return canvas(
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: bounds.maxHeight,
                        ),
                        child: Padding(
                          padding: EdgeInsets.only(
                            left: safe.left,
                            right: safe.right,
                            top: wideTop,
                            bottom: bottom,
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: coverSize,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    cover,
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        22,
                                        _wideCaptionGap,
                                        22,
                                        0,
                                      ),
                                      child: _audioInfo(context, item),
                                    ),
                                  ],
                                ),
                              ),
                              Expanded(child: controls(coverSize)),
                            ],
                          ),
                        ),
                      ),
                    );
                  }
                  return canvas(
                    Padding(
                      padding: EdgeInsets.only(bottom: bottom),
                      child: Column(
                        children: [
                          cover,
                          controls(
                            (bounds.maxHeight - coverHeight - bottom).clamp(
                              0.0,
                              double.infinity,
                            ),
                            lead: _audioInfo(context, item),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  static const _wideCaptionGap = 4.0;

  /// Side-by-side layouts (landscape phones, tablets, desktop): the square
  /// cover is limited by both axes so the art, its overlaid title and artist,
  /// and the caption below it all fit the first screen inside the safe area.
  /// It never shrinks below what keeps a focal area of art above two lines
  /// of title and artist; at large text or genuinely short heights the page
  /// scrolls instead of clipping.
  double _wideCoverSize(
    BuildContext context,
    BoxConstraints bounds,
    EdgeInsets safe,
    double top,
    double bottom,
    MediaItem? item,
  ) {
    final scaler = MediaQuery.textScalerOf(context);
    final caption = item == null
        ? 0.0
        : _wideCaptionGap + scaler.scale(12) * 1.5;
    // Two lines of title and artist, their spacing and the bottom inset.
    final text =
        scaler.scale(42) * 1.05 * 2 + 6 + scaler.scale(15) * 1.35 * 2 + 6;
    final minimum = (text + 96).clamp(220.0, double.infinity);
    final byWidth = ((bounds.maxWidth - safe.horizontal) * .49).clamp(
      0.0,
      520.0,
    );
    final byHeight = bounds.maxHeight - top - bottom - caption;
    final fit = byWidth < byHeight ? byWidth : byHeight;
    // Never wider than the width share, so the controls keep their column.
    final floor = minimum < byWidth ? minimum : byWidth;
    return fit < floor ? floor : fit;
  }

  /// Source, format and bitrate as a quiet caption directly under the
  /// artist: plain text, no container, gesture or button semantics.
  Widget _audioInfo(BuildContext context, MediaItem? item) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: DefaultTextStyle(
      style: Theme.of(context).textTheme.bodySmall!.copyWith(
        fontSize: 12,
        color: Colors.white.withValues(alpha: .74),
        letterSpacing: .2,
        shadows: const [Shadow(color: Colors.black38, blurRadius: 8)],
      ),
      child: _AudioDetails(item: item, plain: true),
    ),
  );

  Widget _controlGroup(
    BuildContext context,
    MediaItem? item,
    PlaybackState state,
    AlbumPalette palette,
    bool running,
  ) => Column(
    key: const ValueKey('now-playing-controls'),
    mainAxisSize: MainAxisSize.min,
    children: [
      _E3SeekBar(
        key: ValueKey(item?.id),
        playback: playback,
        item: item,
        state: state,
        palette: palette,
        running: running,
      ),
      const SizedBox(height: 4),
      _transport(state, item, palette, running),
      const SizedBox(height: 12),
      _volumeRow(palette),
      const SizedBox(height: 2),
      _actionRow(context, state, palette),
      _PlayerErrors(playback: playback, state: state),
    ],
  );

  Widget _transport(
    PlaybackState state,
    MediaItem? item,
    AlbumPalette palette,
    bool running,
  ) {
    final shuffle = state.shuffleMode != AudioServiceShuffleMode.none;
    final busy = state.processingState == AudioProcessingState.loading;
    final repeat = state.repeatMode;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        IconButton(
          tooltip: shuffle ? 'Turn shuffle off' : 'Shuffle queue',
          isSelected: shuffle,
          color: shuffle ? palette.accent : Colors.white70,
          onPressed: item == null || busy || playback.strictMix
              ? null
              : () => playback.setShuffleMode(
                  shuffle
                      ? AudioServiceShuffleMode.none
                      : AudioServiceShuffleMode.all,
                ),
          icon: const AppIcon(Icons.shuffle_rounded),
        ),
        SizedBox(
          width: 52,
          height: 56,
          child: _Previous(playback: playback, state: state, large: true),
        ),
        PulsePlayButton(
          playing: state.playing,
          running: running,
          palette: palette,
          busy:
              !MediaQuery.disableAnimationsOf(context) &&
              [
                AudioProcessingState.loading,
                AudioProcessingState.buffering,
              ].contains(state.processingState),
          onPressed: item == null && !playback.canRetryPlayback
              ? null
              : state.playing
              ? playback.pause
              : playback.play,
        ),
        SizedBox(
          width: 52,
          height: 56,
          child: _Next(playback: playback, state: state, large: true),
        ),
        IconButton(
          tooltip: switch (repeat) {
            AudioServiceRepeatMode.none => 'Repeat off',
            AudioServiceRepeatMode.one => 'Repeat one',
            _ => 'Repeat all',
          },
          isSelected: repeat != AudioServiceRepeatMode.none,
          color: repeat == AudioServiceRepeatMode.none
              ? Colors.white70
              : palette.accent,
          onPressed: item == null || busy
              ? null
              : () => playback.setRepeatMode(switch (repeat) {
                  AudioServiceRepeatMode.none => AudioServiceRepeatMode.all,
                  AudioServiceRepeatMode.all => AudioServiceRepeatMode.one,
                  _ => AudioServiceRepeatMode.none,
                }),
          icon: Stack(
            clipBehavior: Clip.none,
            children: [
              const AppIcon(Icons.repeat_rounded),
              if (repeat == AudioServiceRepeatMode.one)
                Positioned(
                  right: -5,
                  top: -7,
                  child: Text(
                    '1',
                    style: TextStyle(
                      fontSize: 10,
                      color: palette.accent,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// Volume spans the width on its own line, directly on the art underlay.
  Widget _volumeRow(AlbumPalette palette) => ListenableBuilder(
    listenable: playback.preferences,
    builder: (context, _) {
      final muted = playback.preferences.volume == 0;
      return Row(
        children: [
          IconButton(
            tooltip: muted ? 'Unmute music' : 'Mute music',
            color: Colors.white70,
            onPressed: playback.toggleMute,
            icon: AppIcon(
              muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
              size: 20,
            ),
          ),
          Expanded(
            child: GlowSlider(
              key: const ValueKey('now-playing-volume'),
              value: playback.preferences.volume,
              onChanged: playback.setAppVolume,
              palette: palette,
              label: 'Music volume',
            ),
          ),
          const SizedBox(width: 8),
        ],
      );
    },
  );

  /// Close, output, queue and More: four evenly spaced 48 pt targets in the
  /// thumb zone, with no surrounding container.
  Widget _actionRow(
    BuildContext context,
    PlaybackState state,
    AlbumPalette palette,
  ) => Row(
    key: const ValueKey('now-playing-actions'),
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      IconButton(
        tooltip: 'Close player',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: () => Navigator.pop(context),
        icon: const AppIcon(Icons.keyboard_arrow_down_rounded),
      ),
      SizedBox.square(
        dimension: 48,
        child: Center(child: OutputButton(obscured: _capturing)),
      ),
      IconButton(
        tooltip: 'Show queue',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: () => _queue(context),
        icon: const AppIcon(Icons.queue_music_rounded),
      ),
      Badge(
        isLabelVisible: (state.speed - 1).abs() >= .001,
        label: Text('${state.speed.toStringAsFixed(2)}×'),
        backgroundColor: palette.accent,
        textColor: Colors.black,
        child: IconButton(
          tooltip: 'More playback options',
          constraints: const BoxConstraints.tightFor(width: 48, height: 48),
          onPressed: () => _more(context),
          icon: const AppIcon(Icons.more_horiz_rounded),
        ),
      ),
    ],
  );
}

class _E3Cover extends StatelessWidget {
  const _E3Cover({
    required this.image,
    required this.palette,
    required this.item,
    required this.size,
    required this.height,
    required this.running,
    this.wide = false,
    this.favorite,
  });
  final ImageProvider? image;
  final AlbumPalette palette;
  final MediaItem? item;
  final double size;
  final double height;
  final bool running;
  final bool wide;
  final Widget? favorite;

  /// No controls float over the art; reserve only the status bar plus a
  /// little air so large text never pushes the title under it.
  static double heightFor(BuildContext context, double size) {
    final scaler = MediaQuery.textScalerOf(context);
    return (MediaQuery.paddingOf(context).top +
            24 +
            scaler.scale(42) * 2.1 +
            scaler.scale(15) * 2 +
            30)
        .clamp(size, double.infinity);
  }

  /// Portrait art keeps its full top and sides, then dissolves into the
  /// underlay over its lower third. Side-by-side layouts soften every edge.
  Shader _feather(Rect rect) => wide
      ? const RadialGradient(
          radius: .64,
          colors: [Colors.black, Colors.black, Colors.transparent],
          stops: [0, .68, 1],
        ).createShader(rect)
      : const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.black, Colors.black, Colors.transparent],
          stops: [0, .6, 1],
        ).createShader(rect);

  @override
  Widget build(BuildContext context) {
    Widget placeholder() => ColoredBox(
      color: palette.deep,
      child: Center(
        child: AppIcon(
          Icons.album_outlined,
          size: size * .25,
          color: palette.accent.withValues(alpha: .5),
        ),
      ),
    );
    return SizedBox(
      width: size,
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: 0,
            left: 0,
            width: size,
            height: size,
            child: ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: _feather,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  AnimatedSwitcher(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 450),
                    child: image == null
                        ? placeholder()
                        : Image(
                            key: ValueKey(image),
                            image: image!,
                            fit: BoxFit.cover,
                            width: size,
                            height: size,
                            excludeFromSemantics: true,
                            errorBuilder: (_, _, _) => placeholder(),
                          ),
                  ),
                  // Shade behind the title. It is feathered with the art,
                  // so it hands over to the underlay's scrim without a band.
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Color(0xB3000000)],
                        stops: [.4, 1],
                      ),
                    ),
                  ),
                  ClipRect(child: SheenSweep(running: running)),
                ],
              ),
            ),
          ),
          // A light top scrim keeps the status bar legible over bright art.
          const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x4D000000), Colors.transparent],
                  stops: [0, .16],
                ),
              ),
            ),
          ),
          Positioned(
            left: 22,
            right: 12,
            bottom: 6,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item?.title ?? 'Not playing',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 42,
                          height: 1.05,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -1.3,
                          color: Colors.white,
                          shadows: [
                            Shadow(
                              color: Colors.black54,
                              blurRadius: 18,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        item?.artist ?? '',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          color: Colors.white.withValues(alpha: .86),
                          shadows: const [
                            Shadow(color: Colors.black45, blurRadius: 10),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                ?favorite,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The artwork continued down the whole canvas: the same image, heavily
/// blurred and mirrored tile by tile so colours flow out of the cover's
/// feathered edge, then shaded with the album's deep tone so controls keep
/// their contrast over light, dark or missing art.
class _E3Underlay extends StatelessWidget {
  const _E3Underlay({
    required this.image,
    required this.blur,
    required this.palette,
    required this.tile,
    required this.wide,
  });

  final ImageProvider? image;

  /// Visual effects on: blurred art, or the aurora behind when there is no
  /// art. Off: the palette's own gradient carries the page.
  final bool blur;
  final AlbumPalette palette;
  final double tile;
  final bool wide;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ExcludeSemantics(
      child: LayoutBuilder(
        builder: (context, bounds) {
          final height = bounds.maxHeight;
          final shade = Color.lerp(palette.deep, Colors.black, .3)!;
          double at(double y) => (y / height).clamp(0.0, 1.0);
          final scrim = wide
              ? LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    shade.withValues(alpha: .62),
                    shade.withValues(alpha: .7),
                  ],
                )
              : LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    shade.withValues(alpha: 0),
                    shade.withValues(alpha: .56),
                    shade.withValues(alpha: .72),
                    shade.withValues(alpha: .82),
                  ],
                  stops: [at(tile * .38), at(tile * .8), at(tile), 1],
                );
          return RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (!blur)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color.lerp(palette.deep, palette.blob1, .28)!,
                          palette.deep,
                        ],
                      ),
                    ),
                  )
                else if (image != null)
                  ClipRect(
                    child: Opacity(
                      opacity: .9,
                      child: ImageFiltered(
                        imageFilter: ui.ImageFilter.blur(
                          sigmaX: 36,
                          sigmaY: 36,
                          tileMode: TileMode.mirror,
                        ),
                        child: wide
                            ? Image(
                                image: image!,
                                fit: BoxFit.cover,
                                excludeFromSemantics: true,
                                errorBuilder: (_, _, _) =>
                                    ColoredBox(color: palette.deep),
                              )
                            : OverflowBox(
                                alignment: Alignment.topCenter,
                                minHeight: 0,
                                maxHeight: double.infinity,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    // Alternate tiles are mirrored so each
                                    // joins the previous one edge to edge.
                                    for (
                                      var i = 0;
                                      i <= (height / tile).ceil();
                                      i++
                                    )
                                      Transform.flip(
                                        flipY: i.isOdd,
                                        child: Image(
                                          image: image!,
                                          fit: BoxFit.cover,
                                          width: tile,
                                          height: tile,
                                          excludeFromSemantics: true,
                                          errorBuilder: (_, _, _) =>
                                              ColoredBox(color: palette.deep),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                      ),
                    ),
                  ),
                DecoratedBox(decoration: BoxDecoration(gradient: scrim)),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class _E3SeekBar extends StatefulWidget {
  const _E3SeekBar({
    super.key,
    required this.playback,
    required this.item,
    required this.state,
    required this.palette,
    required this.running,
  });
  final PlaybackService playback;
  final MediaItem? item;
  final PlaybackState state;
  final AlbumPalette palette;
  final bool running;
  @override
  State<_E3SeekBar> createState() => _E3SeekBarState();
}

class _E3SeekBarState extends State<_E3SeekBar> {
  double? _drag;
  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
    stream: widget.playback.positionStream,
    initialData: widget.playback.position,
    builder: (context, snapshot) {
      final duration = widget.item?.duration ?? Duration.zero;
      final max = duration.inMilliseconds.toDouble();
      final value =
          (_drag ?? (snapshot.data ?? Duration.zero).inMilliseconds.toDouble())
              .clamp(0.0, max > 0 ? max : 1.0);
      final enabled =
          max > 0 && widget.state.processingState == AudioProcessingState.ready;
      return Column(
        children: [
          GlowSlider(
            value: max > 0 ? value / max : 0,
            palette: widget.palette,
            label: 'Song position',
            shimmer: true,
            running: widget.running,
            semanticFormatter: (fraction) =>
                '${_time(Duration(milliseconds: (fraction * max).round()))} of ${_time(duration)}',
            onChanged: enabled
                ? (fraction) => setState(() => _drag = fraction * max)
                : null,
            onChangeEnd: enabled
                ? (fraction) async {
                    await widget.playback.seek(
                      Duration(milliseconds: (fraction * max).round()),
                    );
                    if (mounted) setState(() => _drag = null);
                  }
                : null,
          ),
          DefaultTextStyle(
            style: Theme.of(context).textTheme.labelMedium!.copyWith(
              fontSize: 12,
              color: Colors.white60,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_time(Duration(milliseconds: value.round()))),
                Text(
                  '-${_time(duration - Duration(milliseconds: value.round()))}',
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

enum _MorePage { root, tempo, sleep, rating }

/// Now Playing's More panel. Exactly one surface is visible at a time: the
/// action list, or one detail page (tempo, sleep timer, rating) that replaces
/// it in place with a Back control. System back and Escape return to the
/// list before they close the panel. Actions that open their own screen,
/// dialog or share sheet pop with `(action, track)` for the player to run.
class _E3MoreSheet extends StatefulWidget {
  const _E3MoreSheet({
    required this.playback,
    required this.client,
    required this.collections,
    required this.showCamera,
    required this.canOpenAlbum,
    required this.canOpenArtist,
    required this.audioShareIssue,
    required this.audioShareSource,
  });
  final PlaybackService playback;
  final NavidromeClient client;
  final LibraryCollections? collections;
  final bool showCamera;
  final bool canOpenAlbum;
  final bool canOpenArtist;
  final String? Function(Track?) audioShareIssue;
  final String Function(Track) audioShareSource;
  @override
  State<_E3MoreSheet> createState() => _E3MoreSheetState();
}

class _E3MoreSheetState extends State<_E3MoreSheet> {
  _MorePage _page = _MorePage.root;
  PlaybackService get playback => widget.playback;

  void _go(_MorePage page) => setState(() => _page = page);
  void _finish(String action, [Track? track]) =>
      Navigator.pop(context, (action, track));

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _page == _MorePage.root,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _go(_MorePage.root);
    },
    child: _PlaybackView(
      playback: playback,
      builder: (context, item, state) {
        final track = playback.trackAt(state.queueIndex ?? -1);
        final library =
            track != null && track.source == null && widget.collections != null;
        // The rating page only exists for library songs; fall back if the
        // queue moves on to another source while it is open.
        final page = _page == _MorePage.rating && !library
            ? _MorePage.root
            : _page;
        return AnimatedSwitcher(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 200),
          layoutBuilder: (current, previous) => Stack(
            alignment: Alignment.topCenter,
            children: [...previous, ?current],
          ),
          child: KeyedSubtree(
            key: ValueKey(page),
            child: switch (page) {
              _MorePage.root => _root(context, item, state, track, library),
              _MorePage.tempo => _detail(
                context,
                'Tempo & pitch',
                TempoControls(playback: playback, compact: true),
              ),
              _MorePage.sleep => _detail(context, 'Sleep timer', _sleep()),
              _MorePage.rating => _detail(context, 'Rating', _rating(track!)),
            },
          ),
        );
      },
    ),
  );

  Widget _header(BuildContext context, String title, {bool back = false}) =>
      Padding(
        padding: EdgeInsets.only(left: back ? 4 : 16),
        child: Row(
          children: [
            if (back)
              IconButton(
                key: const ValueKey('more-back'),
                tooltip: 'Back to more options',
                autofocus: true,
                onPressed: () => _go(_MorePage.root),
                icon: const AppIcon(Icons.arrow_back_rounded),
              ),
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Close more',
              onPressed: () => Navigator.pop(context),
              icon: const AppIcon(Icons.close_rounded),
            ),
          ],
        ),
      );

  Widget _detail(BuildContext context, String title, Widget body) =>
      SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [_header(context, title, back: true), body],
        ),
      );

  Widget _tile({
    Key? key,
    required IconData icon,
    required String title,
    Widget? subtitle,
    Widget? trailing,
    bool opensPage = false,
    VoidCallback? onTap,
  }) => ListTile(
    key: key,
    dense: true,
    visualDensity: VisualDensity.compact,
    minTileHeight: 48,
    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    leading: AppIcon(icon, size: 22),
    title: Text(title),
    subtitle: subtitle,
    trailing:
        trailing ??
        (opensPage
            ? const AppIcon(Icons.chevron_right_rounded, size: 20)
            : null),
    onTap: onTap,
  );

  Widget _section(BuildContext context, String label) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
    child: Semantics(
      header: true,
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelMedium
            ?.copyWith(color: Colors.white70, letterSpacing: .4),
      ),
    ),
  );

  Widget _root(
    BuildContext context,
    MediaItem? item,
    PlaybackState state,
    Track? track,
    bool library,
  ) {
    final collections = widget.collections;
    final audioIssue = widget.audioShareIssue(track);
    final speed = state.speed.clamp(.5, 2.0);
    return ListenableBuilder(
      listenable: Listenable.merge([?collections]),
      builder: (context, _) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(context, 'Playback & song'),
            // Tempo details live on their own page; the list shows only the
            // current value and pitch handling.
            ValueListenableBuilder(
              valueListenable: playback.songPlaybackSettings,
              builder: (context, songSettings, _) => _tile(
                key: const ValueKey('more-tempo'),
                icon: Icons.speed_rounded,
                title: 'Tempo',
                subtitle: Text(
                  [
                    '${speed.toStringAsFixed(2)}×',
                    if (!playback.supportsPitchControl ||
                        songSettings.keepPitch)
                      'Pitch kept'
                    else
                      'Pitch follows speed',
                  ].join(' · '),
                ),
                opensPage: true,
                onTap: item == null ? null : () => _go(_MorePage.tempo),
              ),
            ),
            ValueListenableBuilder<SleepTimerState?>(
              valueListenable: playback.sleepTimer,
              builder: (context, timer, _) => _tile(
                icon: Icons.bedtime_outlined,
                title: 'Sleep timer',
                subtitle: timer == null
                    ? const Text('Off')
                    : _SleepStatus(playback: playback, inline: true),
                opensPage: true,
                onTap: item == null ? null : () => _go(_MorePage.sleep),
              ),
            ),
            if (track != null) ...[
              _section(context, 'Song'),
              if (library) ...[
                _tile(
                  icon: Icons.auto_awesome_rounded,
                  title: 'Instant Mix',
                  onTap: () => _finish('mix', track),
                ),
                _tile(
                  icon: Icons.link_rounded,
                  title: 'Song Transitions',
                  onTap: () => _finish('connections', track),
                ),
                _tile(
                  icon: Icons.album_outlined,
                  title: 'Show album',
                  onTap: widget.canOpenAlbum
                      ? () => _finish('album', track)
                      : null,
                ),
                _tile(
                  icon: Icons.person_outline_rounded,
                  title: 'Show artist',
                  onTap: widget.canOpenArtist
                      ? () => _finish('artist', track)
                      : null,
                ),
                _tile(
                  icon: Icons.star_outline_rounded,
                  title: 'Rating',
                  subtitle: Text(
                    collections!.rating(track) == 0
                        ? 'Not rated'
                        : '${collections.rating(track)} of 5 stars',
                  ),
                  opensPage: true,
                  onTap: collections.ratingPending(track)
                      ? null
                      : () => _go(_MorePage.rating),
                ),
                _tile(
                  icon: Icons.playlist_add_rounded,
                  title: 'Add to playlist',
                  onTap: () => _finish('playlist', track),
                ),
              ] else
                _tile(
                  icon: Icons.link_rounded,
                  title: 'Song Transitions',
                  onTap: () => _finish('connections', track),
                ),
              _tile(
                key: const ValueKey('more-remote-folder'),
                icon: Icons.drive_folder_upload_outlined,
                title: 'Save to remote folder',
                subtitle: Text(
                  track.source == null
                      ? 'Send this library song'
                      : 'Download or view save status',
                ),
                // Source downloads keep their inline progress and status.
                trailing: track.source != null
                    ? SourceDownloadButton(
                        key: ValueKey(track.id),
                        client: widget.client,
                        tracks: [track],
                      )
                    : null,
                onTap: track.source == null
                    ? () => _finish('remote', track)
                    : null,
              ),
            ],
            _section(context, 'Share'),
            // Primary: the actual recording. Secondary: a picture only.
            _tile(
              key: const ValueKey('share-audio-file'),
              icon: Icons.ios_share_rounded,
              title: 'Share audio file',
              subtitle: Text(audioIssue ?? widget.audioShareSource(track!)),
              onTap: audioIssue != null ? null : () => _finish('audio', track),
            ),
            if (PlayerSnapshot.supported)
              _tile(
                key: const ValueKey('share-cover-image'),
                icon: Icons.image_outlined,
                title: 'Share cover image',
                subtitle: const Text(
                  'Picture of the artwork and title · no audio',
                ),
                onTap: item == null ? null : () => _finish('snapshot'),
              ),
            if (library &&
                (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS))
              _tile(
                key: const ValueKey('copy-song-details'),
                icon: Icons.copy_rounded,
                title: 'Copy song details',
                subtitle: const Text('Title, artist and album'),
                onTap: () => _finish('copy', track),
              ),
            _section(context, 'More'),
            if (widget.showCamera)
              _tile(
                icon: Icons.photo_camera_outlined,
                title: 'Camera',
                onTap: () => _finish('camera'),
              ),
            _tile(
              icon: Icons.info_outline_rounded,
              title: 'Playback details',
              onTap: () => _finish('details'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sleep() {
    void set({Duration? duration, bool endOfTrack = false}) {
      playback.setSleepTimer(duration: duration, endOfTrack: endOfTrack);
      _go(_MorePage.root);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final minutes in [15, 30, 45, 60, 90])
          _tile(
            icon: Icons.bedtime_outlined,
            title: '$minutes minutes',
            onTap: () => set(duration: Duration(minutes: minutes)),
          ),
        _tile(
          icon: Icons.music_note_rounded,
          title: 'End of current track',
          onTap: () => set(endOfTrack: true),
        ),
        if (playback.sleepTimer.value != null)
          _tile(
            icon: Icons.timer_off_outlined,
            title: 'Cancel sleep timer',
            onTap: () {
              playback.cancelSleepTimer();
              _go(_MorePage.root);
            },
          ),
      ],
    );
  }

  Widget _rating(Track track) {
    final collections = widget.collections!;
    final current = collections.rating(track);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var rating = 5; rating >= 0; rating--)
          ListTile(
            minTileHeight: 48,
            selected: current == rating,
            leading: AppIcon(
              rating == 0 ? Icons.star_border_rounded : Icons.star_rounded,
            ),
            title: Text(
              rating == 0
                  ? 'No rating'
                  : '$rating ${rating == 1 ? 'star' : 'stars'}',
            ),
            trailing: current == rating
                ? const AppIcon(Icons.check_rounded)
                : null,
            onTap: () {
              _go(_MorePage.root);
              if (rating != current) {
                collectionAction(
                  context,
                  () => collections.rate(track, rating),
                );
              }
            },
          ),
      ],
    );
  }
}
