import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/log.dart';
import '../../core/models.dart';
import '../library/library_providers.dart';
import 'needle_store.dart';

/// Catalog: every landed pull filed with its date, provider, and
/// quality. Written at publish time by the queue runner.
///
/// This record is a LEDGER, not the catalog itself. It lives in app
/// data, so wiping the app used to wipe the catalog while the files
/// stayed in shared Music. The catalog you see is
/// [catalogViewProvider]: MediaStore under the Needle root, with the
/// ledger layered on for what a file cannot tell us (provider,
/// quality, pull time). Wipe the app and the catalog rebuilds from
/// disk; the ledger only adds detail where it survived.
class CatalogEntry {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String art;
  final String provider;
  final String quality;
  final int landedMs;
  final String path;
  final String format;

  /// Release type as routed at pull time ('', 'single', 'ep').
  /// Stored because the tag alone lies: a single carries an album
  /// name, and without this the catalog files it as an album while
  /// the file itself sits in Songs/.
  final String releaseType;

  /// Bytes written, captured before the staged file is published.
  /// 0 on entries filed before this was kept (and on any pull whose
  /// size could not be read). Drives the on-disk total.
  final int bytes;

  const CatalogEntry({
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    this.art = '',
    required this.provider,
    required this.quality,
    required this.landedMs,
    this.path = '',
    this.format = '',
    this.releaseType = '',
    this.bytes = 0,
  });

  /// Albums group; everything else is a track. Mirrors the routing
  /// in `_needleRelPath`: singles and EPs are tracks even when they
  /// name an album, because that is where they actually landed.
  bool get isAlbum {
    final rt = releaseType.trim().toLowerCase();
    if (rt == 'single' || rt == 'ep') return false;
    return album.trim().isNotEmpty;
  }

  /// Same recording identity, for re-pull replacement.
  bool sameTrackAs(String otherTitle, String otherArtist) =>
      title.trim().toLowerCase() == otherTitle.trim().toLowerCase() &&
      artist.trim().toLowerCase() == otherArtist.trim().toLowerCase();

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'album': album,
        'art': art,
        'provider': provider,
        'quality': quality,
        'landedMs': landedMs,
        'path': path,
        'format': format,
        'releaseType': releaseType,
        'bytes': bytes,
      };

  static CatalogEntry? fromJson(Map m) {
    try {
      return CatalogEntry(
        id: (m['id'] as String?) ?? '',
        title: (m['title'] as String?) ?? '',
        artist: (m['artist'] as String?) ?? '',
        album: (m['album'] as String?) ?? '',
        art: (m['art'] as String?) ?? '',
        provider: (m['provider'] as String?) ?? '',
        quality: (m['quality'] as String?) ?? '',
        landedMs: (m['landedMs'] as num?)?.toInt() ?? 0,
        path: (m['path'] as String?) ?? '',
        format: (m['format'] as String?) ?? '',
        // Absent on entries filed before release types were kept.
        releaseType: (m['releaseType'] as String?) ?? '',
        bytes: (m['bytes'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// One catalog row: a pull record joined to the file that is actually
/// on disk. [song] is null only while the library is still scanning,
/// or when the ledger knows a pull whose file is gone.
class CatalogItem {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String art;
  final String provider;
  final String quality;
  final int landedMs;
  final String path;
  final String format;
  final bool isAlbum;
  final int bytes;
  final Song? song;

  /// True when the row came from the disk scan, not a pull record:
  /// provider and quality are unknown, and the row says so.
  final bool fromDisk;

  const CatalogItem({
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    this.art = '',
    this.provider = '',
    this.quality = '',
    required this.landedMs,
    this.path = '',
    this.format = '',
    this.isAlbum = false,
    this.bytes = 0,
    this.song,
    this.fromDisk = false,
  });

  bool get playable => song != null;

  /// Grouping key for crates. Empty album names fall back to a
  /// single bucket rather than inventing a title.
  String get albumKey {
    final a = album.trim();
    return a.isEmpty ? 'Singles' : a;
  }

  /// What the row shows on the right: the quality tier when the
  /// ledger knows it, else the container. Never a guess.
  String get badge {
    final q = quality.trim();
    if (q.isNotEmpty) return q.toUpperCase();
    final f = format.trim();
    return f.isEmpty ? '' : f.toUpperCase();
  }
}

/// The catalog as the page sees it: disk truth plus ledger detail.
class CatalogView {
  final List<CatalogItem> items;
  final bool loading;
  final Object? error;
  final int hidden;

  const CatalogView({
    required this.items,
    this.loading = false,
    this.error,
    this.hidden = 0,
  });

  List<CatalogItem> get albums =>
      [for (final i in items) if (i.isAlbum) i];

  List<CatalogItem> get tracks =>
      [for (final i in items) if (!i.isAlbum) i];

  int get pulls => items.length;

  int get albumCount =>
      {for (final i in albums) i.albumKey.toLowerCase()}.length;

  int get trackCount => tracks.length;

  int get providerCount =>
      {for (final i in items) if (i.provider.isNotEmpty) i.provider.toLowerCase()}
          .length;

  /// Crates in newest-first order, each with its tracks newest first.
  List<({String album, List<CatalogItem> tracks})> get crates {
    final byAlbum = <String, List<CatalogItem>>{};
    for (final i in albums) {
      byAlbum.putIfAbsent(i.albumKey, () => []).add(i);
    }
    final out = [
      for (final e in byAlbum.entries)
        (album: e.key, tracks: e.value),
    ];
    out.sort((a, b) {
      final at = a.tracks.isEmpty ? 0 : a.tracks.first.landedMs;
      final bt = b.tracks.isEmpty ? 0 : b.tracks.first.landedMs;
      return bt.compareTo(at);
    });
    return out;
  }
}

final catalogProvider =
    NotifierProvider<CatalogNotifier, List<CatalogEntry>>(
        CatalogNotifier.new);

class CatalogNotifier extends Notifier<List<CatalogEntry>> {
  static const _key = 'arch.catalog';
  static const _cap = 500;

  @override
  List<CatalogEntry> build() {
    _sync();
    return const [];
  }

  Future<void> _sync() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = jsonDecode(raw) as List;
      state = [
        for (final e in list)
          if (e is Map && CatalogEntry.fromJson(e) != null)
            CatalogEntry.fromJson(e)!,
      ];
    } catch (_) {}
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode([for (final e in state) e.toJson()]));
  }

  Future<void> record(CatalogEntry e) async {
    state = [
      e,
      for (final x in state)
        if (x.id != e.id) x,
    ].take(_cap).toList();
    await _save();
  }

  /// Prior copies of the same recording. Re-pulls replace rather
  /// than pile up numbered duplicates.
  List<CatalogEntry> priorFor(String title, String artist) =>
      [for (final e in state) if (e.sameTrackAs(title, artist)) e];

  /// Drop entries by id; returns what was removed so the caller can
  /// report it (and, when native delete lands, remove the files).
  Future<List<CatalogEntry>> removeIds(Set<String> ids) async {
    if (ids.isEmpty) return const [];
    final gone = [for (final e in state) if (ids.contains(e.id)) e];
    if (gone.isEmpty) return const [];
    state = [for (final e in state) if (!ids.contains(e.id)) e];
    await _save();
    ArchLog.i('catalog',
        'unfiled ${gone.length} ${gone.length == 1 ? 'entry' : 'entries'}');
    return gone;
  }
}

/// Paths hidden from the catalog. Disk-derived rows cannot be
/// "removed" by deleting a record, so hiding is the honest verb:
/// persisted, reversible, and it never touches the file.
final catalogHiddenProvider =
    NotifierProvider<CatalogHiddenNotifier, Set<String>>(
        CatalogHiddenNotifier.new);

class CatalogHiddenNotifier extends Notifier<Set<String>> {
  static const _key = 'arch.catalog.hidden';

  @override
  Set<String> build() {
    _sync();
    return const {};
  }

  Future<void> _sync() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_key);
    if (raw == null || raw.isEmpty) return;
    state = raw.toSet();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_key, state.toList());
  }

  Future<void> hide(String path) async {
    if (path.isEmpty) return;
    state = {...state, path};
    await _save();
  }

  Future<void> restoreAll() async {
    if (state.isEmpty) return;
    state = const {};
    await _save();
  }
}

String _norm(String s) =>
    s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

String _key(String title, String artist) =>
    '${_norm(title)}|${_norm(artist)}';

String _extOf(String path) {
  final clean = path.split('?').first;
  final i = clean.lastIndexOf('.');
  if (i <= 0 || i == clean.length - 1) return '';
  final ext = clean.substring(i + 1).toLowerCase();
  return ext.length > 5 ? '' : ext;
}

/// The catalog the page renders. Disk is the source of truth: every
/// song under `Music/<root>/` is a row, whether or not this install
/// remembers pulling it. The ledger then supplies provider, quality
/// and the exact pull time where it has a matching record.
///
/// Ledger rows whose file is gone are dropped from the view but kept
/// on disk: a folder MediaStore has not indexed yet, or a file the
/// user moved, should not silently erase the record.
final catalogViewProvider = Provider<CatalogView>((ref) {
  final songsAsync = ref.watch(songsProvider);
  final ledger = ref.watch(catalogProvider);
  final root = ref.watch(needleRootProvider);
  final hidden = ref.watch(catalogHiddenProvider);

  final songs = songsAsync.value ?? const <Song>[];
  final loading = songsAsync.isLoading && !songsAsync.hasValue;
  final error = songsAsync.error;

  // Library not scanned yet: show the ledger so the page is never
  // blank, then rebuild from disk the moment songs land.
  if (loading || (error != null && songs.isEmpty)) {
    final items = <CatalogItem>[
      for (final e in ledger)
        if (!hidden.contains(e.path))
          CatalogItem(
            id: e.id,
            title: e.title,
            artist: e.artist,
            album: e.album,
            art: e.art,
            provider: e.provider,
            quality: e.quality,
            landedMs: e.landedMs,
            path: e.path,
            format: e.format,
            isAlbum: e.isAlbum,
            bytes: e.bytes,
            fromDisk: false,
          ),
    ]..sort((a, b) => b.landedMs.compareTo(a.landedMs));
    return CatalogView(
      items: items,
      loading: loading,
      error: error,
      hidden: hidden.length,
    );
  }

  final byPath = <String, Song>{};
  final byKey = <String, Song>{};
  for (final s in songs) {
    if (s.path.isNotEmpty) byPath[s.path] = s;
    byPath[s.uri.toString()] = s;
    byKey.putIfAbsent(_key(s.title, s.artist), () => s);
  }

  final items = <CatalogItem>[];
  final claimed = <String>{};

  for (final e in ledger) {
    if (hidden.contains(e.path)) continue;
    final song = byPath[e.path] ?? byKey[_key(e.title, e.artist)];
    // No file, no row: the catalog is what you have, not what you
    // once had. The record stays on disk for a later rescan.
    if (song == null) continue;
    if (song.path.isNotEmpty && !claimed.add(song.path)) continue;
    items.add(CatalogItem(
      id: e.id,
      title: e.title,
      artist: e.artist,
      album: e.album,
      art: e.art,
      provider: e.provider,
      quality: e.quality,
      landedMs: e.landedMs,
      path: song.path.isNotEmpty ? song.path : e.path,
      format: e.format,
      isAlbum: e.isAlbum,
      bytes: e.bytes,
      song: song,
      fromDisk: false,
    ));
  }

  // Disk pass: everything under the Needle root the ledger does not
  // already account for. This is what survives an app wipe.
  final needle = '/${root.trim().toLowerCase()}/';
  // Grandfathered pulls landed in Music/Arch Player before the root
  // was configurable. They are still Needle pulls, so they count.
  const legacy = '/arch player/';
  for (final s in songs) {
    if (s.path.isEmpty) continue;
    if (claimed.contains(s.path)) continue;
    if (hidden.contains(s.path)) continue;
    final lower = s.path.toLowerCase();
    if (!lower.contains(needle) && !lower.contains(legacy)) continue;
    items.add(CatalogItem(
      id: 'd${s.id}',
      title: s.title,
      artist: s.artist,
      album: s.album,
      art: '',
      landedMs: s.addedSecs * 1000,
      path: s.path,
      format: _extOf(s.path),
      // The folder layout is the routing: Albums/ vs Songs/. More
      // reliable than the tag, which lies for singles.
      isAlbum: lower.contains('/albums/'),
      song: s,
      fromDisk: true,
    ));
  }

  items.sort((a, b) => b.landedMs.compareTo(a.landedMs));
  return CatalogView(
    items: items,
    error: error,
    hidden: hidden.length,
  );
});

/// Real byte sizes for rows that have a filesystem path. Content
/// URIs are skipped (no stat without a platform call), and the
/// ledger's captured size wins where it exists. Runs off the UI
/// isolate: a few hundred stats on the main thread is a visible
/// hitch on a cold open.
///
/// Keyed on the joined path list, not the view object: the view is
/// rebuilt whenever the ledger or the library changes, and re-statting
/// every file on each of those would be wasteful.
final catalogSizesProvider = FutureProvider<Map<String, int>>((ref) async {
  final key = ref.watch(
    catalogViewProvider.select(
      (v) => v.items.map((i) => i.path).join('\u0000'),
    ),
  );
  final paths = <String>{
    for (final p in key.split('\u0000'))
      if (p.isNotEmpty && !p.startsWith('content://')) p,
  };
  if (paths.isEmpty) return const {};
  try {
    return await Isolate.run(() {
      final out = <String, int>{};
      for (final p in paths) {
        try {
          out[p] = File(p).lengthSync();
        } catch (_) {}
      }
      return out;
    });
  } catch (e) {
    ArchLog.w('catalog', 'size scan failed: $e');
    return const {};
  }
});
