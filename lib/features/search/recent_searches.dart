import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/log.dart';

/// One remembered search: what was asked, under which filter, and what
/// the top hit looked like — enough for the deck to wear a face.
///
/// Art and the note come from the best hit the search actually found,
/// so a card is never decorated with something unrelated: no hit, no
/// picture, and the card falls back to its type mark.
class RecentSearch {
  final String query;

  /// SearchFilter.name at the time: all, songs, artists, albums,
  /// playlists. This is the card's type.
  final String filter;

  final String art;
  final String kind;
  final String note;
  final int atMs;

  const RecentSearch({
    required this.query,
    this.filter = 'all',
    this.art = '',
    this.kind = '',
    this.note = '',
    this.atMs = 0,
  });

  RecentSearch copyWith({int? atMs}) => RecentSearch(
        query: query,
        filter: filter,
        art: art,
        kind: kind,
        note: note,
        atMs: atMs ?? this.atMs,
      );

  Map<String, dynamic> toJson() => {
        'q': query,
        'f': filter,
        if (art.isNotEmpty) 'a': art,
        if (kind.isNotEmpty) 'k': kind,
        if (note.isNotEmpty) 'n': note,
        't': atMs,
      };

  static RecentSearch? fromJson(dynamic e) {
    if (e is String) {
      // Pre-type installs stored bare queries.
      return e.trim().isEmpty ? null : RecentSearch(query: e.trim());
    }
    if (e is! Map) return null;
    final q = (e['q'] as String?)?.trim() ?? '';
    if (q.isEmpty) return null;
    return RecentSearch(
      query: q,
      filter: (e['f'] as String?) ?? 'all',
      art: (e['a'] as String?) ?? '',
      kind: (e['k'] as String?) ?? '',
      note: (e['n'] as String?) ?? '',
      atMs: (e['t'] as num?)?.toInt() ?? 0,
    );
  }

  /// '2h', 'yesterday', '3d', '2w' — the one fact a row keeps.
  String get age {
    if (atMs <= 0) return '';
    final d = DateTime.now().difference(
      DateTime.fromMillisecondsSinceEpoch(atMs),
    );
    if (d.inMinutes < 60) return '${d.inMinutes.clamp(1, 59)}m';
    if (d.inHours < 24) return '${d.inHours}h';
    if (d.inDays == 1) return 'yesterday';
    if (d.inDays < 14) return '${d.inDays}d';
    return '${(d.inDays / 7).floor()}w';
  }
}

final recentSearchesProvider =
    NotifierProvider<RecentSearchesNotifier, List<RecentSearch>>(
        RecentSearchesNotifier.new);

class RecentSearchesNotifier extends Notifier<List<RecentSearch>> {
  static const _key = 'arch.search.recent.v2';
  static const _legacyKey = 'arch.search.recent';
  static const cap = 8;

  @override
  List<RecentSearch> build() {
    _sync();
    return const [];
  }

  Future<void> _sync() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final list = jsonDecode(raw);
        if (list is List) {
          state = [
            for (final e in list) ?RecentSearch.fromJson(e),
          ].take(cap).toList();
          return;
        }
      }
      // Carry the old bare-query list forward once.
      final legacy = prefs.getStringList(_legacyKey);
      if (legacy != null && legacy.isNotEmpty) {
        state = [
          for (final q in legacy)
            RecentSearch(query: q),
        ].take(cap).toList();
        await _save();
      }
    } catch (e) {
      ArchLog.w('search', 'recent load failed: $e');
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key,
        jsonEncode([for (final r in state) r.toJson()]),
      );
    } catch (e) {
      ArchLog.w('search', 'recent save failed: $e');
    }
  }

  /// Record a search, newest first. Links pasted into the bar are not
  /// queries: they resolve to a card and would just fill the deck with
  /// URLs. Repeat of the same query moves it up and keeps its face.
  Future<void> add(RecentSearch entry) async {
    final q = entry.query.trim();
    if (q.isEmpty || q.length > 80) return;
    if (q.startsWith('http://') || q.startsWith('https://')) return;
    final lower = q.toLowerCase();
    final stamped = entry.copyWith(
      atMs: DateTime.now().millisecondsSinceEpoch,
    );
    state = [
      stamped,
      for (final e in state)
        if (e.query.toLowerCase() != lower) e,
    ].take(cap).toList();
    await _save();
  }

  Future<void> remove(String query) async {
    final lower = query.toLowerCase();
    final next = [
      for (final e in state)
        if (e.query.toLowerCase() != lower) e,
    ];
    if (next.length == state.length) return;
    state = next;
    await _save();
  }

  Future<void> clear() async {
    if (state.isEmpty) return;
    state = const [];
    await _save();
  }
}
