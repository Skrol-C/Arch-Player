import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'play_source.dart';
import 'player_providers.dart';

/// Where this sound is playing from, and your place in it:
/// `▦ Currents · 7 of 12`.
///
/// The label is the context the queue was built out of, and the two
/// numbers are the live queue's own, so the player and the queue sheet
/// can never disagree. Silent when there is nothing to name (a preview)
/// and when the context is a single track: "1 of 1" is noise.
class SourceLine extends ConsumerWidget {
  const SourceLine({super.key});

  static IconData _glyph(PlaySourceKind kind) => switch (kind) {
        PlaySourceKind.album => Icons.grid_view_rounded,
        PlaySourceKind.playlist => Icons.subject_rounded,
        PlaySourceKind.artist => Icons.album_outlined,
        PlaySourceKind.catalog => Icons.library_music_outlined,
        PlaySourceKind.search => Icons.search_rounded,
        PlaySourceKind.library => Icons.folder_outlined,
        PlaySourceKind.recent => Icons.schedule_rounded,
        PlaySourceKind.home => Icons.home_outlined,
        PlaySourceKind.queue => Icons.queue_music_rounded,
      };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = ref.watch(playSourceProvider).value;
    final place = ref.watch(playPlaceProvider);
    if (source == null || place.total <= 1) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final dim = scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(_glyph(source.kind), size: 13, color: dim),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              source.label.isEmpty ? source.kindWord : source.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '·',
            style: TextStyle(fontSize: 11, color: dim.withValues(alpha: 0.6)),
          ),
          const SizedBox(width: 5),
          Text(
            '${place.index} of ${place.total}',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.2,
              color: dim,
            ),
          ),
        ],
      ),
    );
  }
}
