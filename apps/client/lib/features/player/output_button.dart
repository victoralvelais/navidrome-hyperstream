import 'package:hyperstream_client/widgets/app_icon.dart';

import '../../widgets/glass_overlays.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../widgets/pull_to_refresh.dart';

/// iOS owns its route sheet; Windows changes only this app's MediaPlayer output.
class OutputButton extends StatelessWidget {
  const OutputButton({super.key, this.obscured = false});
  // Also covers local overlays, such as the expanded volume control, which
  // don't push a route but can overlap part of the native view.
  final bool obscured;
  @override
  Widget build(BuildContext context) {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      final scheme = Theme.of(context).colorScheme;
      final dark = scheme.brightness == Brightness.dark;
      final route = ModalRoute.of(context);
      final coveringAnimation =
          route?.secondaryAnimation ?? kAlwaysDismissedAnimation;
      return SizedBox(
        width: 44,
        height: 44,
        child: AnimatedBuilder(
          animation: coveringAnimation,
          builder: (context, _) {
            // Native views cannot participate reliably in a Flutter sheet's
            // backdrop filter. Unmount this one while covered, including the
            // outgoing transition, instead of leaving an invisible UIKit view.
            if (obscured ||
                route?.isCurrent == false ||
                !coveringAnimation.isDismissed) {
              return ExcludeSemantics(
                child: Center(
                  key: const ValueKey('covered-airplay-placeholder'),
                  child: AppIcon(
                    Icons.airplay_rounded,
                    color: scheme.onSurface,
                  ),
                ),
              );
            }
            return _RoutePicker(
              dark: dark,
              tint: scheme.onSurface.toARGB32(),
              activeTint: scheme.primary.toARGB32(),
            );
          },
        ),
      );
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      return IconButton(
        tooltip: 'Choose audio output',
        icon: const AppIcon(Icons.speaker_group_outlined),
        onPressed: () => showGlassSheet<void>(
          context: context,
          useSafeArea: true,
          isScrollControlled: true,
          constraints: const BoxConstraints(maxWidth: 560),
          builder: (_) => const AudioOutputsSheet(),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

/// Keeps one AVRoutePickerView alive while its colors change. The artwork
/// palette tweens on track changes, so colors must never determine the native
/// view's identity: recreating a UIKit view visibly flickers.
class _RoutePicker extends StatefulWidget {
  const _RoutePicker({
    required this.dark,
    required this.tint,
    required this.activeTint,
  });
  final bool dark;
  final int tint, activeTint;
  @override
  State<_RoutePicker> createState() => _RoutePickerState();
}

class _RoutePickerState extends State<_RoutePicker> {
  static const _viewType = 'dev.hyperstream/audio_route_picker';
  MethodChannel? _channel;

  Map<String, Object> get _appearance => {
    'dark': widget.dark,
    'tint': widget.tint,
    'activeTint': widget.activeTint,
  };

  void _created(int id) {
    _channel = MethodChannel('$_viewType/$id');
    // Colors may have changed while UIKit was still creating the view.
    _update();
  }

  @override
  void didUpdateWidget(_RoutePicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dark != widget.dark ||
        oldWidget.tint != widget.tint ||
        oldWidget.activeTint != widget.activeTint) {
      _update();
    }
  }

  // Messages are delivered in send order, so the latest colors win.
  Future<void> _update() async {
    try {
      await _channel?.invokeMethod<void>('update', _appearance);
    } on PlatformException {
      // A tint refresh is cosmetic; the picker remains usable.
    } on MissingPluginException {
      // The native view can leave while an update is in flight.
    }
  }

  @override
  Widget build(BuildContext context) => UiKitView(
    viewType: _viewType,
    onPlatformViewCreated: _created,
    creationParams: _appearance,
    creationParamsCodec: const StandardMessageCodec(),
  );
}

class AudioOutputsSheet extends StatefulWidget {
  const AudioOutputsSheet({super.key});
  @override
  State<AudioOutputsSheet> createState() => _AudioOutputsSheetState();
}

class _AudioOutputsSheetState extends State<AudioOutputsSheet> {
  static const _channel = MethodChannel('dev.hyperstream/audio_outputs');
  List<Map<Object?, Object?>> _outputs = [];
  String? _error;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final outputs = await _channel.invokeListMethod<Object?>('getOutputs');
      if (mounted) {
        setState(
          () => _outputs = (outputs ?? []).cast<Map<Object?, Object?>>(),
        );
      }
    } on Object {
      if (mounted) {
        setState(
          () => _error = 'Could not read audio outputs. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _select(String id) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _channel.invokeMethod<void>('setOutput', id);
      if (!mounted) return;
      setState(() => _busy = false);
      await _load();
    } on Object {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Could not use that output. It may have disconnected.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
    heightFactor: .6,
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 12, 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Audio output',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              ),
              IconButton(
                tooltip: 'Close audio outputs',
                onPressed: () => Navigator.pop(context),
                icon: const AppIcon(Icons.close_rounded),
              ),
            ],
          ),
        ),
        if (_busy) const LinearProgressIndicator(),
        Expanded(
          child: PullToRefresh(
            onRefresh: _load,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                for (final output in _outputs)
                  ListTile(
                    leading: const AppIcon(Icons.speaker_outlined),
                    title: Text(output['name'] as String),
                    selected: output['selected'] == true,
                    trailing: output['selected'] == true
                        ? const AppIcon(Icons.check_rounded)
                        : null,
                    onTap: _busy ? null : () => _select(output['id'] as String),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      children: [
                        Text(_error!),
                        TextButton(
                          onPressed: _busy ? null : _load,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
