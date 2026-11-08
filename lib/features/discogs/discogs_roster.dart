import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../core/log.dart';
import 'discogs_service.dart';

/// A label's artist roster, scanned progressively and persisted.
///
/// Rosters are uncapped by design ("artists on this label"), but an
/// exhaustive scan of a major is hundreds of API pages, so the scan
/// runs page by page with a per-open budget and records what it
/// finds under app documents. Open the label again later and the
/// scan continues where it stopped; small labels finish on the
/// first visit, majors fill in over visits. The section always
/// states how much of the catalogue was scanned, so a partial
/// roster is never dressed up as a full one.
class DiscogsRoster {
  static const budgetPages = 12;
  static const perPage = 100;

  /// `_persistArtists` becomes the roster key so scans survive
  /// restarts without keeping the page alive.
  String artistsKey(int labelId) => 'disk.$labelId';

  Future<Directory> _dir() async {
    final base = await getApplicationDocumentsDirectory();
    return _ensure(Directory('${base.path}/discogs_roster'));
  }

  Future<Directory> _ensure(Directory dir) async {
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  File _file(Directory dir, int labelId) =>
      File('${dir.path}/label_$labelId.json');

  /// Load the scan state for a label. Never throws.
  Future<RosterState?> load(int labelId) async {
    try {
      final dir = await _dir();
      final file = _file(dir, labelId);
      if (!await file.exists()) return null;
      final m = jsonDecode(await file.readAsString());
      if (m is! Map) return null;
      if ((m['v'] as num?)?.toInt() != 1) return null;
      final artists = [
        for (final a in (m['artists'] as List?) ?? const [])
          if (a is String && a.trim().isNotEmpty) a.trim(),
      ];
      return RosterState(
        artists: artists,
        scannedPages: (m['scannedPages'] as num?)?.toInt() ?? 0,
        totalItems: (m['totalItems'] as num?)?.toInt() ?? 0,
        totalOnline: (m['totalOnline'] as num?)?.toInt() ?? 0,
      );
    } catch (e) {
      ArchLog.w('discogs', 'roster load failed: $e');
      return null;
    }
  }

  /// Scan up to [budgetPages] more pages. Pages are fetched in
  /// year-descending order, so early sheets of a partial roster are
  /// the label's recent artists. Never throws.
  Future<RosterState?> scan(int labelId,
      {RosterState? existing, int budgetPages = budgetPages}) async {
    final dir = await _dir();
    final file = _file(dir, labelId);
    final state = existing ?? await load(labelId);
    RosterState cur = state ??
        const RosterState(artists: [], scannedPages: 0);
    if (cur.scannedPages >= cur.totalOnline &&
        cur.totalOnline > 0) {
      return cur;
    }
    RosterState next = cur;
    for (var p = cur.scannedPages + 1; p <= maxGoal(cur); p++) {
      if (p > cur.scannedPages + budgetPages) break;
      final page = await Discogs.labelReleases(labelId,
          page: p, perPage: perPage, newestFirst: true);
      if (page == null) break;
      final seen = next.artists.toSet();
      for (final r in page.releases) {
        seen.add(r.artist);
      }
      next = RosterState(
        artists: seen.toList(growable: false)..sort(),
        scannedPages: p,
        totalItems: page.totalItems,
        totalOnline: page.totalItems,
      );
      await _save(file, next);
      if (p >= page.pages) break;
    }
    return next;
  }

  int maxGoal(RosterState cur) =>
      (cur.totalOnline / perPage).ceil();

  Future<void> _save(File file, RosterState s) async {
    try {
      await file.writeAsString(jsonEncode({
        'v': 1,
        'artists': s.artists,
        'scannedPages': s.scannedPages,
        'totalItems': s.totalItems,
        'totalOnline': s.totalOnline,
      }));
    } catch (_) {}
  }
}

/// What is known about one label's roster right now.
class RosterState {
  final List<String> artists;
  final int scannedPages;
  final int totalItems;
  final int totalOnline;
  const RosterState({
    required this.artists,
    required this.scannedPages,
    this.totalItems = 0,
    this.totalOnline = 0,
  });

  bool get complete =>
      totalOnline > 0 && scannedPages >= (totalOnline / 100).ceil();
}
