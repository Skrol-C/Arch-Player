import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models.dart';

import '../../library/data/art_previews.dart';
import '../../library/library_providers.dart';
import '../../metadata/metadata_providers.dart';
import '../../needle/catalog_store.dart';
import '../../player/player_providers.dart';

/// The picture the update dialog grows from.
///
/// The updater has no artwork of its own, and a dialog without art in
/// this app reads as somebody else's software. So the hero is borrowed
/// from what you actually own, in the order that matters: album art,
/// then the artist's portrait, then a bare track cover. Only a library
/// with nothing in it at all falls back to the brand gradient.
class UpdateHero {
  /// What this art is, for the small label on the band: an album, an
  /// artist, a track.
  final String label;

  /// Remote cover (catalog ledger, provider portrait).
  final String url;

  /// Local artwork already extracted for a file.
  final String path;

  const UpdateHero({required this.label, this.url = '', this.path = ''});

  bool get isRemote => url.isNotEmpty;
}

final updateHeroProvider = FutureProvider<UpdateHero?>((ref) async {
  final songs = ref.watch(songsProvider).value ?? const <Song>[];

  // 1. Album art from what is playing, then from the newest files with
  // an album - the same art the catalog shows for those rows.
  final playing = ref.watch(currentSongProvider).value;
  final ordered = [?playing, ...songs];

  for (final song in ordered.take(8)) {
    if (song.album.isEmpty) continue;
    final local = await _local(song.path);
    if (local != null) return UpdateHero(label: song.album, path: local);
    final remote = _ledgerArt(ref, song);
    if (remote != null) return UpdateHero(label: song.album, url: remote);
  }

  // 2. The artist's portrait: the artist pages' own picture lane.
  for (final song in ordered.take(4)) {
    if (song.artist.trim().isEmpty) continue;
    try {
      final pic = await ref.read(artistPicProvider(song.artist).future);
      if (pic != null && pic.isNotEmpty) {
        return UpdateHero(label: song.artist, url: pic);
      }
    } catch (_) {
      // a dead lane just means try the next one
    }
  }

  // 3. A track cover with no album to its name.
  for (final song in ordered.take(8)) {
    final local = await _local(song.path);
    if (local != null) return UpdateHero(label: song.title, path: local);
    final remote = _ledgerArt(ref, song);
    if (remote != null) return UpdateHero(label: song.title, url: remote);
  }

  return null;
});

Future<String?> _local(String path) async {
  if (path.isEmpty) return null;
  try {
    return await ArtPreviews.previewFor(path);
  } catch (_) {
    return null;
  }
}

/// The cover the catalog ledger remembers for this recording, if any.
String? _ledgerArt(Ref ref, Song song) {
  for (final e in ref.read(catalogProvider)) {
    if (e.art.isEmpty) continue;
    if (e.sameTrackAs(song.title, song.artist)) return e.art;
  }
  return null;
}
