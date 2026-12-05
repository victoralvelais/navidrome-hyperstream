import 'package:flutter/material.dart';

import '../../models/source_reference.dart';
import '../../services/external_provider.dart';
import '../../widgets/glass_overlays.dart';

Future<SourceReference?> chooseSpotifyRecording(
  BuildContext context,
  SpotifyMatchChoiceRequired choice,
) => showGlassSheet<SourceReference>(
  context: context,
  builder: (context) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.symmetric(horizontal: 16),
    children: [
      Text('Choose a recording', style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: 4),
      const Text('Your selection will be used for this song on this device.'),
      for (final candidate in choice.candidates)
        if (candidate.source case final source?)
          ListTile(
            title: Text(candidate.title),
            subtitle: Text(
              [
                candidate.artist,
                if (candidate.album.isNotEmpty) candidate.album,
                musicSourceName(source.sourceId),
                if (candidate.duration > Duration.zero)
                  '${candidate.duration.inMinutes}:${candidate.duration.inSeconds.remainder(60).toString().padLeft(2, '0')}',
              ].join(' · '),
            ),
            onTap: () => Navigator.pop(context, source),
          ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
    ],
  ),
);
