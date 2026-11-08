import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/library_providers.dart';
import 'genius_service.dart';

/// Per-song Genius annotations, cached on disk (stable content, no
/// expiry). Token-gated inside the service: no token, no calls,
/// empty list, never an error. Keyed by song id; the lane identity
/// is title + artist, so re-pulls resolve identically.
final songAnnotationsProvider =
    FutureProvider.family<List<SongAnnotation>, int>((ref, songId) async {
  final songs = ref.watch(songsProvider).value ?? [];
  final song = [
    for (final s in songs)
      if (s.id == songId) s,
  ].firstOrNull;
  if (song == null) return const [];
  final key = geniusCacheKey(song.title, song.artist);
  final cached = await readGeniusCache(key);
  if (cached.isNotEmpty) return cached;
  final items = await geniusAnnotationsFor(
    title: song.title,
    artist: song.artist,
    durationSecs: song.duration.inSeconds,
  );
  if (items.isNotEmpty) await writeGeniusCache(key, items);
  return items;
});
