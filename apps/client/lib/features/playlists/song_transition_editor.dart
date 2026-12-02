import 'package:flutter/material.dart';

import '../../models/library.dart';
import '../../services/playlist_mix.dart';

/// Edits one song-pair transition: where the outgoing song leaves, where the
/// incoming song starts, and whether they overlap (crossfade) or cut.
/// Shared by Song Transitions (linked songs) and strict playlist sequences.
///
/// Returns the cue and, when [percent] is given, the edited chance.
Future<(TransitionCue, int?)?> showSongTransitionEditor(
  BuildContext context, {
  required Track from,
  required Track to,
  TransitionCue? initial,
  int? percent,
  bool crossfadeSupported = false,
  int outgoingStartMs = 0,
  int? incomingEndMs,
  String? Function(TransitionCue cue)? validate,
}) => showDialog<(TransitionCue, int?)>(
  context: context,
  builder: (_) => _SongTransitionDialog(
    from: from,
    to: to,
    initial: initial,
    percent: percent,
    crossfadeSupported: crossfadeSupported,
    outgoingStartMs: outgoingStartMs,
    incomingEndMs: incomingEndMs,
    validate: validate,
  ),
);

/// Short summary used in lists, e.g. "Out 3:12.0 · In 0:08.0 · Crossfade 6 s".
String describeTransition(TransitionCue? cue) {
  if (cue == null || cue.isDefault) return 'At song end · Hard cut';
  return [
    cue.exitMs == null ? 'At song end' : 'Out ${formatCue(cue.exitMs!)}',
    if (cue.entryMs > 0) 'In ${formatCue(cue.entryMs)}',
    cue.fadeMs > 0 ? 'Crossfade ${_fadeLabel(cue.fadeMs)}' : 'Hard cut',
  ].join(' · ');
}

/// Minutes and seconds, exact to the millisecond so [parseCue] returns [ms]
/// unchanged. Trailing zeros are dropped down to one decimal: "0:59.975",
/// "3:12.0". Built from integers so seconds can never round up to 60.
String formatCue(int ms) {
  final minutes = ms ~/ 60000;
  final seconds = (ms % 60000 ~/ 1000).toString().padLeft(2, '0');
  final fraction = (ms % 1000)
      .toString()
      .padLeft(3, '0')
      .replaceFirst(RegExp(r'0{1,2}$'), '');
  return '$minutes:$seconds.$fraction';
}

String _fadeLabel(int ms) =>
    '${(ms / 1000).toStringAsFixed(ms % 1000 == 0 ? 0 : 1)} s';

/// Accepts seconds ("75.5") or minutes and seconds ("1:15.5").
int? parseCue(String text) {
  final parts = text.trim().split(':');
  if (parts.isEmpty || parts.length > 2) return null;
  final seconds = double.tryParse(parts.last);
  final minutes = parts.length == 2 ? int.tryParse(parts.first) : 0;
  if (seconds == null ||
      minutes == null ||
      !seconds.isFinite ||
      seconds < 0 ||
      minutes < 0 ||
      (parts.length == 2 && seconds >= 60)) {
    return null;
  }
  final total = minutes * 60 + seconds;
  if (total > 31536000) return null;
  return (total * 1000).round();
}

class _SongTransitionDialog extends StatefulWidget {
  const _SongTransitionDialog({
    required this.from,
    required this.to,
    required this.initial,
    required this.percent,
    required this.crossfadeSupported,
    required this.outgoingStartMs,
    required this.incomingEndMs,
    required this.validate,
  });
  final Track from;
  final Track to;
  final TransitionCue? initial;
  final int? percent;
  final bool crossfadeSupported;
  final int outgoingStartMs;
  final int? incomingEndMs;
  final String? Function(TransitionCue cue)? validate;

  @override
  State<_SongTransitionDialog> createState() => _SongTransitionDialogState();
}

class _SongTransitionDialogState extends State<_SongTransitionDialog> {
  late final int fromMs = widget.from.duration.inMilliseconds;
  late final int toMs = widget.to.duration.inMilliseconds;
  late bool toEnd = widget.initial?.exitMs == null;
  late final exitText = TextEditingController(
    text: formatCue(widget.initial?.exitMs ?? fromMs),
  );
  late final entryText = TextEditingController(
    text: formatCue(widget.initial?.entryMs ?? 0),
  );
  late final chanceText = TextEditingController(
    text: widget.percent?.toString() ?? '',
  );
  late int fadeMs = widget.initial?.fadeMs ?? 0;
  String? error;

  @override
  void dispose() {
    exitText.dispose();
    entryText.dispose();
    chanceText.dispose();
    super.dispose();
  }

  void _save() {
    int? chance;
    if (widget.percent != null) {
      chance = int.tryParse(chanceText.text.trim());
      if (chance == null || chance < 0 || chance > 100) {
        setState(() => error = 'Enter a whole number from 0 to 100.');
        return;
      }
    }
    final exit = toEnd ? null : parseCue(exitText.text);
    final entry = parseCue(entryText.text);
    if ((!toEnd && exit == null) || entry == null) {
      setState(() => error = 'Enter times as seconds or minutes:seconds.');
      return;
    }
    final cue = TransitionCue(exit, entry, fadeMs);
    if (!cue.fits(widget.from, widget.to)) {
      setState(
        () => error = 'Use times within both song durations. The exit must be after zero.',
      );
      return;
    }
    final outgoing = (exit ?? fromMs) - widget.outgoingStartMs;
    final incoming = (widget.incomingEndMs ?? toMs) - entry;
    if (fadeMs > 0 && (fadeMs * 2 > outgoing || fadeMs * 2 > incoming)) {
      setState(
        () => error = 'The crossfade can use at most half of each song\'s playing time. Shorten it or move the cue points.',
      );
      return;
    }
    final message = widget.validate?.call(cue);
    if (message != null) {
      setState(() => error = message);
      return;
    }
    Navigator.pop(context, (cue, chance));
  }

  Widget _cue({
    required String label,
    required TextEditingController text,
    required int max,
    bool enabled = true,
  }) {
    final value = (parseCue(text.text) ?? 0).clamp(0, max).toDouble();
    void nudge(int delta) => setState(
      () => text.text = formatCue(
        ((parseCue(text.text) ?? 0) + delta).clamp(0, max),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: text,
                enabled: enabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: label,
                  helperText: 'of ${formatCue(max)}',
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            IconButton(
              tooltip: '$label: back 1 second',
              onPressed: enabled ? () => nudge(-1000) : null,
              icon: const Icon(Icons.remove),
            ),
            IconButton(
              tooltip: '$label: forward 1 second',
              onPressed: enabled ? () => nudge(1000) : null,
              icon: const Icon(Icons.add),
            ),
          ],
        ),
        if (max > 0)
          Slider(
            value: value,
            max: max.toDouble(),
            label: formatCue(value.round()),
            onChanged: enabled
                ? (v) => setState(() => text.text = formatCue(v.round()))
                : null,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final crossfade = fadeMs > 0;
    return AlertDialog(
      title: const Text('Song Transition'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${widget.from.title} → ${widget.to.title}',
                style: theme.textTheme.titleSmall,
              ),
              if (widget.percent != null)
                TextField(
                  controller: chanceText,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Chance (%)',
                    helperText:
                        'Drawn once each time the first song is queued.',
                  ),
                ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Play ${widget.from.title} to the end'),
                value: toEnd,
                onChanged: (v) => setState(() => toEnd = v),
              ),
              if (!toEnd)
                _cue(
                  label: 'Leave ${widget.from.title} at',
                  text: exitText,
                  max: fromMs,
                ),
              _cue(
                label: 'Start ${widget.to.title} at',
                text: entryText,
                max: toMs,
              ),
              const SizedBox(height: 12),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Hard cut')),
                  ButtonSegment(value: true, label: Text('Crossfade')),
                ],
                selected: {crossfade},
                onSelectionChanged: (v) =>
                    setState(() => fadeMs = v.first ? kDefaultCrossfadeMs : 0),
              ),
              if (crossfade) ...[
                Text('Overlap ${_fadeLabel(fadeMs)}, ending at the exit'),
                Slider(
                  value: fadeMs.toDouble().clamp(
                    500.0,
                    kMaxCrossfadeMs.toDouble(),
                  ),
                  min: 500,
                  max: kMaxCrossfadeMs.toDouble(),
                  divisions: (kMaxCrossfadeMs - 500) ~/ 500,
                  label: _fadeLabel(fadeMs),
                  onChanged: (v) => setState(() => fadeMs = v.round()),
                ),
                if (!widget.crossfadeSupported)
                  const Text(
                    'This device plays one song at a time, so this transition will cut at the cue points. Crossfades play on iPhone, iPad and Windows.',
                  )
                else if (widget.to.source != null)
                  const Text(
                    'Crossfades play for songs in your library. Songs from other sources cut at the cue points.',
                  ),
              ],
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    error!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
