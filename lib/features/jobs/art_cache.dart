import 'dart:async';
import 'dart:convert';

import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/log.dart';
import '../../core/models.dart';
import '../library/library_providers.dart';
import '../metadata/metadata_providers.dart';

/// Art cache job: one portrait per credited artist, fetched once and
/// written into the same disk cache `CachedNetworkImage` paints from,
/// so an artist page never waits on a round trip for a face.
///
/// Why a job and not a silent warm-up: a library carries hundreds of
/// credits, the lookups are network-bound, and the user should see
/// them working in Jobs and be able to stop them. Outcomes are kept
/// on disk, so a later run only retries what never resolved.
enum ArtCacheStatus { idle, running, done }

class ArtCacheChildView {
  final String name;
  final String note;
  const ArtCacheChildView(this.name, {this.note = ''});
}

class ArtCacheRun {
  final ArtCacheStatus status;
  final int total;
  final int done;
  final int cached;
  final int failed;

  /// Tail of finished lookups, newest last. The tree shows a window:
  /// hundreds of rows belong behind a count, not in the layout.
  final List<ArtCacheChildView> recent;
  final ArtCacheChildView? active;

  /// Why the run stopped early, when it did.
  final String note;

  /// When the pass ended, epoch ms (0 while running or before it
  /// ever ran). Finished rows are dated, same as a landed pull.
  final int endedMs;

  const ArtCacheRun({
    this.status = ArtCacheStatus.idle,
    this.total = 0,
    this.done = 0,
    this.cached = 0,
    this.failed = 0,
    this.recent = const [],
    this.active,
    this.note = '',
    this.endedMs = 0,
  });

  static const idle = ArtCacheRun();

  double get progress =>
      total <= 0 ? 0 : (done / total).clamp(0.0, 1.0).toDouble();

  int get remaining => (total - done).clamp(0, total);

  /// Worth a row once it has something to say: running now, or
  /// finished with work behind it.
  bool get visible => status != ArtCacheStatus.idle && total > 0;

  ArtCacheRun copyWith({
    ArtCacheStatus? status,
    int? total,
    int? done,
    int? cached,
    int? failed,
    List<ArtCacheChildView>? recent,
    ArtCacheChildView? active,
    bool clearActive = false,
    String? note,
    int? endedMs,
  }) =>
      ArtCacheRun(
        status: status ?? this.status,
        total: total ?? this.total,
        done: done ?? this.done,
        cached: cached ?? this.cached,
        failed: failed ?? this.failed,
        recent: recent ?? this.recent,
        active: clearActive ? null : (active ?? this.active),
        note: note ?? this.note,
        endedMs: endedMs ?? this.endedMs,
      );
}

final artCacheProvider =
    NotifierProvider<ArtCacheNotifier, ArtCacheRun>(ArtCacheNotifier.new);

/// Whether the portrait pass may start itself. The pass is a network
/// sweep of the whole library, so it earns an off switch: off means
/// it only runs when asked from Jobs.
final artCacheAutoProvider =
    NotifierProvider<ArtCacheAutoNotifier, bool>(ArtCacheAutoNotifier.new);

class ArtCacheAutoNotifier extends Notifier<bool> {
  static const prefKey = 'arch.artcache.auto';

  @override
  bool build() {
    _sync();
    return true;
  }

  Future<void> _sync() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getBool(prefKey);
      if (v != null) state = v;
    } catch (_) {}
  }

  Future<void> set(bool on) async {
    if (state == on) return;
    state = on;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefKey, on);
    } catch (e) {
      ArchLog.w('artcache', 'auto pref save failed: $e');
    }
  }
}

class ArtCacheNotifier extends Notifier<ArtCacheRun> {
  /// Outcome per artist, lowercased name -> cached | blank | failed.
  static const _knownKey = 'arch.artcache.known';
  static const _stampKey = 'arch.artcache.stamp';

  /// Auto runs are a background nicety, not a sync: one sweep a day
  /// keeps a library warm, and every run resumes where it stopped.
  static const _autoEvery = Duration(hours: 12);

  /// A dead radio must not burn an hour of timeouts.
  static const _failureFloor = 8;
  static const _recentCap = 5;

  final Map<String, String> _known = {};
  bool _running = false;
  bool _starting = false;
  bool _stop = false;

  @override
  ArtCacheRun build() {
    ref.listen(songsProvider, (_, next) {
      final songs = next.value;
      if (songs == null || songs.isEmpty) return;
      unawaited(_maybeAutoStart());
    });
    // The library may already be resolved by the time Jobs is first
    // watched; the listener above would never fire for it.
    Future<void>.microtask(() {
      try {
        if ((ref.read(songsProvider).value ?? const []).isNotEmpty) {
          unawaited(_maybeAutoStart());
        }
      } catch (_) {}
    });
    return ArtCacheRun.idle;
  }

  /// Portrait lookup for one artist, then the file itself. Never
  /// throws: every outcome is a recorded state.
  Future<String> _cacheOne(String name) async {
    try {
      final url = await ref
          .read(artistPicProvider(name).future)
          .timeout(const Duration(seconds: 30));
      if (url == null || url.trim().isEmpty) return 'blank';
      await DefaultCacheManager()
          .getSingleFile(url)
          .timeout(const Duration(seconds: 20));
      return 'cached';
    } catch (e) {
      ArchLog.w('artcache', 'portrait missed for $name: $e');
      return 'failed';
    }
  }

  /// Every credited name in the library. A raw credit appears in many
  /// spellings; the most common one is what artist pages already use.
  List<String> _artistNames(List<Song> songs) {
    final counts = <String, Map<String, int>>{};
    for (final s in songs) {
      for (final raw in splitArtists(s.artist)) {
        final name = raw.trim();
        final key = name.toLowerCase();
        if (key.isEmpty) continue;
        final variants = counts.putIfAbsent(key, () => {});
        variants[name] = (variants[name] ?? 0) + 1;
      }
    }
    final out = <String>[];
    for (final variants in counts.values) {
      var label = '';
      var best = 0;
      for (final v in variants.entries) {
        if (v.value > best) {
          best = v.value;
          label = v.key;
        }
      }
      if (label.isNotEmpty) out.add(label);
    }
    out.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return out;
  }

  Future<void> _loadKnown() async {
    if (_known.isNotEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_knownKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final e in decoded.entries) {
        final k = e.key.toString();
        if (k.isNotEmpty) _known[k] = e.value.toString();
      }
    } catch (e) {
      ArchLog.w('artcache', 'known load failed: $e');
    }
  }

  Future<void> _saveKnown() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_knownKey, jsonEncode(_known));
    } catch (e) {
      ArchLog.w('artcache', 'known save failed: $e');
    }
  }

  Future<void> _maybeAutoStart() async {
    if (_running || _starting) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      // Read the switch straight from prefs: the notifier's own sync
      // is async, and a launch that arrives first must not sweep a
      // library the user turned the sweep off for.
      if (prefs.getBool(ArtCacheAutoNotifier.prefKey) == false) return;
      final last = prefs.getInt(_stampKey) ?? 0;
      if (last != 0 &&
          DateTime.now().millisecondsSinceEpoch - last <
              _autoEvery.inMilliseconds) {
        return;
      }
      await start();
    } catch (e) {
      ArchLog.w('artcache', 'auto start failed: $e');
    }
  }

  /// Walk the library's artists and cache what has no portrait yet.
  /// No-op while a run is live; safe to cancel. The boot listener and
  /// a tap can arrive together, so starting is single-flight.
  Future<void> start({bool manual = false}) async {
    if (_running || _starting) return;
    _starting = true;
    try {
      await _start(manual: manual);
    } finally {
      _starting = false;
    }
  }

  Future<void> _start({required bool manual}) async {
    if (_running) return;
    final List<Song> songs;
    try {
      songs = await ref.read(songsProvider.future);
    } catch (e) {
      ArchLog.w('artcache', 'library unavailable: $e');
      return;
    }
    if (songs.isEmpty) return;
    await _loadKnown();

    final names = _artistNames(songs);
    if (names.isEmpty) return;
    final todo = [
      for (final n in names)
        if (_known[n.toLowerCase()] == null ||
            _known[n.toLowerCase()] == 'failed')
          n,
    ];
    var done = 0;
    var cached = 0;
    var failed = 0;
    for (final n in names) {
      final v = _known[n.toLowerCase()];
      // Misses are retried this run; anything settled counts now.
      if (v == null || v == 'failed') continue;
      done++;
      if (v == 'cached') cached++;
    }

    if (todo.isEmpty) {
      state = ArtCacheRun(
        status: ArtCacheStatus.done,
        total: names.length,
        done: names.length,
        cached: cached,
        failed: failed,
        note: 'every portrait is cached',
        endedMs: DateTime.now().millisecondsSinceEpoch,
      );
      await _stamp();
      return;
    }

    _running = true;
    _stop = false;
    var recent = <ArtCacheChildView>[];
    state = ArtCacheRun(
      status: ArtCacheStatus.running,
      total: names.length,
      done: done,
      cached: cached,
      failed: failed,
      note: manual ? '' : 'background pass',
    );
    ArchLog.i('artcache',
        'run start: ${todo.length} of ${names.length} portraits to look up');

    var streak = 0;
    var stopped = '';
    var unsaved = 0;
    for (final name in todo) {
      if (_stop) {
        stopped = 'stopped';
        break;
      }
      state = state.copyWith(active: ArtCacheChildView(name, note: 'fetching'));
      final outcome = await _cacheOne(name);
      _known[name.toLowerCase()] = outcome;
      unsaved++;
      if (outcome == 'cached') {
        done++;
        cached++;
        streak = 0;
      } else if (outcome == 'failed') {
        failed++;
        streak++;
      } else {
        done++;
        streak = 0;
      }
      recent = [
        ...recent,
        ArtCacheChildView(
          name,
          note: switch (outcome) {
            'cached' => 'cached',
            'blank' => 'no portrait',
            _ => 'missed',
          },
        ),
      ];
      if (recent.length > _recentCap) {
        recent = recent.sublist(recent.length - _recentCap);
      }
      state = state.copyWith(
        done: done,
        cached: cached,
        failed: failed,
        recent: recent,
        clearActive: true,
      );
      // The known map grows with the library, so rewriting it per
      // artist would re-encode tens of KB hundreds of times a pass.
      // Batch it; the run always saves on the way out.
      if (unsaved >= 10) {
        unsaved = 0;
        await _saveKnown();
      }
      // Rate limits and a dead radio look the same from here: stop
      // honestly instead of grinding through the rest of the library.
      if (streak >= _failureFloor) {
        stopped = 'network looks down, stopped early';
        break;
      }
    }
    await _saveKnown();

    _running = false;
    state = state.copyWith(
      status: ArtCacheStatus.done,
      clearActive: true,
      recent: recent,
      note: stopped,
      endedMs: DateTime.now().millisecondsSinceEpoch,
    );
    await _stamp();
    ArchLog.i('artcache',
        'run end: ${state.cached} cached, ${state.failed} missed, '
        '${state.done}/${state.total}');
  }

  /// Ask the run to stop after the portrait in flight.
  void stop() {
    if (!_running) return;
    _stop = true;
    state = state.copyWith(note: 'stopping');
  }

  /// Drop the finished row. The cached files and the known-outcome
  /// map stay: this only forgets that the pass ran.
  void dismiss() {
    if (_running) return;
    state = ArtCacheRun.idle;
  }

  Future<void> _stamp() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_stampKey, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }
}
