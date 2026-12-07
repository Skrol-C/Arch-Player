import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/log.dart';
import 'extension.dart';
import 'needle_store.dart';

/// Download queue: every pull enqueues here instead of firing
/// ad-hoc. Extension pulls are phase-based (availability ->
/// download -> decrypt -> publish) with no byte stream, so
/// progress is phase-mapped and honest about it: determinate
/// only where measured, indeterminate inside extension calls.
///
/// States: queued -> active -> done | failed (+ paused holds a
/// queued job; cancel is cooperative between phases). Failures
/// fall through the ordered provider list (smart router) before
/// surfacing.
enum QueueState { queued, active, paused, done, failed }

enum QueuePhase { resolving, downloading, decrypting, publishing }

class QueueJob {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String art;
  final String isrc;

  /// Album-batch identity. Every job belongs to a batch: a multi-track
  /// album pull shares one id, a single pull is a batch of one. Needle
  /// renders a heading only when a batch holds more than one track.
  final String batchId;

  final List<({String id, String name})> providers;
  final int attempt;
  final String quality;
  final String releaseType;
  final QueueState state;
  final QueuePhase phase;
  final double progress;
  final String? error;

  /// When the pull landed (epoch ms, 0 while unfinished). The Jobs
  /// page dates a finished row with it; the design collapses finished
  /// work to one line whose only fact is the time.
  final int landedMs;

  const QueueJob({
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    this.art = '',
    this.isrc = '',
    this.batchId = '',
    required this.providers,
    this.attempt = 0,
    required this.quality,
    this.releaseType = '',
    this.state = QueueState.queued,
    this.phase = QueuePhase.resolving,
    this.progress = 0,
    this.error,
    this.landedMs = 0,
  });

  String get providerId =>
      attempt < providers.length ? providers[attempt].id : '';
  String get providerName =>
      attempt < providers.length ? providers[attempt].name : '';

  QueueJob copyWith({
    int? attempt,
    QueueState? state,
    QueuePhase? phase,
    double? progress,
    String? error,
    int? landedMs,
  }) =>
      QueueJob(
        id: id,
        title: title,
        artist: artist,
        album: album,
        art: art,
        isrc: isrc,
        batchId: batchId,
        providers: providers,
        attempt: attempt ?? this.attempt,
        quality: quality,
        releaseType: releaseType,
        state: state ?? this.state,
        phase: phase ?? this.phase,
        progress: progress ?? this.progress,
        error: error,
        landedMs: landedMs ?? this.landedMs,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'album': album,
        'art': art,
        'isrc': isrc,
        if (batchId.isNotEmpty) 'batch': batchId,
        'providers': [
          for (final p in providers) {'id': p.id, 'name': p.name},
        ],
        'attempt': attempt,
        'quality': quality,
        'releaseType': releaseType,
        'state': state.name,
        'phase': phase.name,
        'progress': progress,
        'error': error,
        if (landedMs > 0) 'landedMs': landedMs,
      };

  /// Lenient decode: a corrupt row decodes to null and is skipped,
  /// never a poisoned queue. Done rows are dropped (stale); active
  /// rows died with the process and re-enter as queued.
  static QueueJob? fromJson(dynamic e) {
    try {
      if (e is! Map) return null;
      final providers = [
        for (final p in (e['providers'] as List? ?? const []))
          if (p is Map)
            (
              id: (p['id'] as String?) ?? '',
              name: (p['name'] as String?) ?? '',
            ),
      ];
      if (providers.isEmpty) return null;
      final restored = QueueState.values.asNameMap()[e['state'] as String?];
      final state = switch (restored) {
        QueueState.active => QueueState.queued,
        QueueState.done => null,
        final s? => s,
        null => QueueState.queued,
      };
      if (state == null) return null;
      return QueueJob(
        id: (e['id'] as String?) ?? '',
        title: (e['title'] as String?) ?? '',
        artist: (e['artist'] as String?) ?? '',
        album: (e['album'] as String?) ?? '',
        art: (e['art'] as String?) ?? '',
        isrc: (e['isrc'] as String?) ?? '',
        batchId: (e['batch'] as String?) ?? '',
        providers: providers,
        attempt: (e['attempt'] as num?)?.toInt() ?? 0,
        quality: (e['quality'] as String?) ?? NeedlePrefs.qualityLossless,
        releaseType: (e['releaseType'] as String?) ?? '',
        state: state,
        phase: QueuePhase.values.asNameMap()[e['phase'] as String?] ??
            QueuePhase.resolving,
        progress: (e['progress'] as num?)?.toDouble() ?? 0,
        error: e['error'] as String?,
        landedMs: (e['landedMs'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

final downloadQueueProvider =
    NotifierProvider<DownloadQueueNotifier, List<QueueJob>>(
        DownloadQueueNotifier.new);

/// Glow: set when a pull lands; cleared when the hub is opened.
/// The pill badge counts pending jobs; glow marks fresh landings.
final needleGlowProvider = StateProvider<bool>((ref) => false);

class DownloadQueueNotifier extends Notifier<List<QueueJob>> {
  static int _seq = 0;
  static const _persistKey = 'arch.queue';
  static const _persistCap = 100;
  DateTime _lastSave = DateTime.fromMillisecondsSinceEpoch(0);

  /// Fires once the persisted queue has been read (or proven absent).
  /// Boot-time resume has to wait for it: the restore is async and a
  /// kick that ran first would see an empty queue and stop.
  final Completer<void> _restored = Completer<void>();
  Future<void> get restored => _restored.future;

  // Progress coalescing: pulls tick far faster than any UI needs, and
  // every tick rebuilds every watcher (the Jobs tree included). State,
  // phase and error changes publish immediately; progress alone is
  // sampled at 5Hz.
  static const _progressEvery = Duration(milliseconds: 200);
  List<QueueJob>? _progressPending;
  Timer? _progressTimer;
  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  List<QueueJob> build() {
    ref.onDispose(() => _progressTimer?.cancel());
    _restore();
    return const [];
  }

  /// Restore across restarts: queued/paused/failed rows survive,
  /// done rows are stale and dropped, active rows died with the
  /// process and re-enter as queued. Never throws.
  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_persistKey);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw) as List;
      final restored = [
        for (final e in list)
          ?QueueJob.fromJson(e),
      ].take(_persistCap).toList();
      if (restored.isNotEmpty) {
        // Merge, never replace: a pull enqueued in the window between
        // build and this read would otherwise be wiped by the restore
        // that was already in flight. Restored rows are the older
        // ones, so they keep their place at the front.
        final restoredIds = {for (final j in restored) j.id};
        state = [
          ...restored,
          for (final j in state)
            if (!restoredIds.contains(j.id)) j,
        ];
        ArchLog.i('queue', 'restored ${restored.length} jobs');
      }
    } catch (e) {
      ArchLog.w('queue', 'restore failed: $e');
    } finally {
      if (!_restored.isCompleted) _restored.complete();
    }
  }

  Future<void> _save() async {
    try {
      // A save that lands before the restore read would serialize the
      // rows enqueued this session over the persisted queue and erase
      // everything still waiting there. Wait for the read, then write
      // the merged state.
      if (!_restored.isCompleted) await _restored.future;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_persistKey,
          jsonEncode([for (final j in state.take(_persistCap)) j.toJson()]));
      _lastSave = DateTime.now();
    } catch (e) {
      ArchLog.w('queue', 'persist failed: $e');
    }
  }

  /// Progress ticks fire fast: persist on state/phase changes and
  /// at most every 5s otherwise, so the disk never sees 60Hz.
  void _saveTick(QueueJob before, QueueJob after) {
    if (before.state != after.state ||
        before.phase != after.phase ||
        DateTime.now().difference(_lastSave).inSeconds >= 5) {
      _save();
    }
  }

  /// Enqueue a pull. Returns the job id. The runner (wired next)
  /// picks it up; until then it waits honestly as queued.
  String enqueue({
    required String title,
    required String artist,
    String album = '',
    String art = '',
    String isrc = '',
    String batchId = '',
    required List<InstalledExtension> providers,
    String? providerId,
    String? quality,
    String releaseType = '',
  }) {
    final ordered = [
      for (final p in providers)
        if (p.enabled && p.roles.contains('download')) p,
    ]..sort((a, b) => a.priority.compareTo(b.priority));
    if (providerId != null && providerId.isNotEmpty) {
      ordered.sort((a, b) {
        if (a.id == providerId) return -1;
        if (b.id == providerId) return 1;
        return 0;
      });
    }
    // In-flight duplicate guard: a double-tap, or two screens queuing
    // the same recording, must not pull it twice. Done and failed rows
    // never block (retry is explicit), and owning the file is the
    // caller's check — this only stops two live pulls of one song.
    final key = '${title.trim().toLowerCase()}\u0000'
        '${artist.trim().toLowerCase()}';
    for (final j in state) {
      final live = j.state == QueueState.queued ||
          j.state == QueueState.active ||
          j.state == QueueState.paused;
      if (!live) continue;
      final other = '${j.title.trim().toLowerCase()}\u0000'
          '${j.artist.trim().toLowerCase()}';
      if (other == key) {
        ArchLog.i('queue', 'deduped $title (live as ${j.id})');
        return j.id;
      }
    }
    final id = 'q${DateTime.now().millisecondsSinceEpoch}-${_seq++}';
    // First-class batches: every job carries an id. Callers that
    // queue an album pass one for the whole batch; a single pull
    // gets its own batch of one (rendered as a plain row).
    final bid = batchId.isEmpty ? newBatchId() : batchId;
    final job = QueueJob(
      id: id,
      title: title,
      artist: artist,
      album: album,
      art: art,
      isrc: isrc,
      batchId: bid,
      providers: [
        for (final p in ordered) (id: p.id, name: p.displayName),
      ],
      quality: quality ?? NeedlePrefs.qualityLossless,
      releaseType: releaseType,
    );
    state = [...state, job];
    ArchLog.i(
        'queue',
        'enqueued $title ($id${batchId.isEmpty ? '' : ', batch $batchId'}, '
        '${job.providers.length} providers)');
    _save();
    return id;
  }

  void update(String id,
      {QueueState? state,
      QueuePhase? phase,
      double? progress,
      String? error,
      int? attempt,
      int? landedMs,
      bool clearError = false}) {
    QueueJob? before;
    for (final j in this.state) {
      if (j.id == id) before = j;
    }
    // Landing stamps its own time; nothing else needs to know it.
    final stamp = landedMs ??
        (state == QueueState.done &&
                before != null &&
                before.state != QueueState.done
            ? DateTime.now().millisecondsSinceEpoch
            : null);
    final next = [
      for (final j in this.state)
        if (j.id == id)
          j.copyWith(
            state: state,
            phase: phase,
            progress: progress,
            error: clearError ? null : (error ?? j.error),
            attempt: attempt,
            landedMs: stamp,
          )
        else
          j,
    ];
    if (before == null) {
      this.state = next;
      return;
    }
    QueueJob? after;
    for (final j in next) {
      if (j.id == id) after = j;
    }
    final structural = after == null ||
        before.state != after.state ||
        before.phase != after.phase ||
        before.attempt != after.attempt ||
        (before.error ?? '') != (after.error ?? '');
    if (structural) {
      _progressTimer?.cancel();
      _progressTimer = null;
      _progressPending = null;
      _lastEmit = DateTime.now();
      this.state = next;
    } else {
      final now = DateTime.now();
      if (now.difference(_lastEmit) >= _progressEvery) {
        _lastEmit = now;
        this.state = next;
      } else {
        _progressPending = next;
        _progressTimer ??= Timer(_progressEvery, () {
          _progressTimer = null;
          final pending = _progressPending;
          _progressPending = null;
          if (pending != null) {
            _lastEmit = DateTime.now();
            this.state = pending;
          }
        });
      }
    }
    for (final j in this.state) {
      if (j.id == id) _saveTick(before, j);
    }
  }

  /// Pause holds a queued job; an active extension call cannot be
  /// paused mid-flight, so it finishes its phase then holds.
  void setPaused(String id, bool paused) {
    for (final j in state) {
      if (j.id != id) continue;
      if (j.state == QueueState.queued && paused) {
        update(id, state: QueueState.paused);
      } else if (j.state == QueueState.paused && !paused) {
        update(id, state: QueueState.queued);
      }
    }
    _save();
  }

  void cancel(String id) {
    state = state.where((j) => j.id != id).toList();
    ArchLog.i('queue', 'cancelled $id');
    _save();
  }

  /// Pause or resume every unfinished row of one batch. Rows already
  /// pulling finish that phase (an extension call cannot be aborted
  /// mid-flight); the rest hold until resumed.
  void setBatchPaused(String batchId, bool paused) {
    for (final j in state) {
      if (j.batchId != batchId) continue;
      if (paused) {
        if (j.state == QueueState.queued) {
          update(j.id, state: QueueState.paused);
        }
      } else if (j.state == QueueState.paused) {
        update(j.id, state: QueueState.queued);
      }
    }
    _save();
  }

  /// Drop every row of one batch, the in-flight track included: its
  /// pull still finishes and lands, but nothing else starts.
  void cancelBatch(String batchId) {
    final before = state.length;
    state = state.where((j) => j.batchId != batchId).toList();
    ArchLog.i('queue', 'cancelled batch $batchId (${before - state.length})');
    _save();
  }

  void retry(String id) {
    update(id,
        state: QueueState.queued,
        phase: QueuePhase.resolving,
        progress: 0,
        attempt: 0,
        landedMs: 0,
        clearError: true);
    _save();
  }

  /// Drop landed rows. Failures stay: they still carry a Retry or a
  /// Verify, and clearing those would hide the only way back.
  void clearDone() {
    final before = state.length;
    state = [for (final j in state) if (j.state != QueueState.done) j];
    ArchLog.i('queue', 'cleared ${before - state.length} landed rows');
    _save();
  }

  int get activeCount =>
      state.where((j) => j.state == QueueState.active).length;

  /// New album-batch id. Callers stamp every track of one album pull
  /// with it so Needle and the shade can present them together.
  String newBatchId() =>
      'b${DateTime.now().millisecondsSinceEpoch}-${_seq++}';
  int get pendingCount => state
      .where((j) =>
          j.state == QueueState.queued || j.state == QueueState.active)
      .length;
}
