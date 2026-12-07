import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/log.dart';
import '../../core/models.dart';
import '../library/library_providers.dart';
import '../metadata/metadata_providers.dart';
import '../needle/catalog_store.dart';

/// Analysis job: tempo and key for the tracks you actually own.
///
/// The resolver (MetadataService.musicalInfoFor) runs a full decode
/// on the spot when the DSP slot is free, and sheds to the background
/// queue when playback is already analysing something. Both outcomes
/// are honest work, but only the first returns a verdict, so the job
/// waits on the service's own completion broadcast before calling a
/// track a miss. That is the difference between "no tempo in this
/// file" and "the analysis ran while we weren't looking".
///
/// Manual only: a full decode per track is real CPU and real battery,
/// so nothing here ever starts itself.
enum AnalysisStatus { idle, running, done }

class AnalysisChildView {
  final String title;
  final String note;
  const AnalysisChildView(this.title, {this.note = ''});
}

class AnalysisRun {
  final AnalysisStatus status;
  final int total;
  final int done;
  final int found;
  final int missed;

  /// Tail of finished tracks, newest last.
  final List<AnalysisChildView> recent;
  final AnalysisChildView? active;

  /// Why the pass stopped early, when it did.
  final String note;
  final int endedMs;

  const AnalysisRun({
    this.status = AnalysisStatus.idle,
    this.total = 0,
    this.done = 0,
    this.found = 0,
    this.missed = 0,
    this.recent = const [],
    this.active,
    this.note = '',
    this.endedMs = 0,
  });

  static const idle = AnalysisRun();

  double get progress =>
      total <= 0 ? 0 : (done / total).clamp(0.0, 1.0).toDouble();

  int get remaining => (total - done).clamp(0, total);

  bool get visible => status != AnalysisStatus.idle && total > 0;

  AnalysisRun copyWith({
    AnalysisStatus? status,
    int? total,
    int? done,
    int? found,
    int? missed,
    List<AnalysisChildView>? recent,
    AnalysisChildView? active,
    bool clearActive = false,
    String? note,
    int? endedMs,
  }) =>
      AnalysisRun(
        status: status ?? this.status,
        total: total ?? this.total,
        done: done ?? this.done,
        found: found ?? this.found,
        missed: missed ?? this.missed,
        recent: recent ?? this.recent,
        active: clearActive ? null : (active ?? this.active),
        note: note ?? this.note,
        endedMs: endedMs ?? this.endedMs,
      );
}

final analysisJobProvider =
    NotifierProvider<AnalysisJobNotifier, AnalysisRun>(
        AnalysisJobNotifier.new);

class AnalysisJobNotifier extends Notifier<AnalysisRun> {
  static const _recentCap = 5;

  /// One track's full decode can legitimately take a while on a phone
  /// that is also playing music; past this it is not coming back.
  static const _perTrack = Duration(seconds: 150);

  /// How long to wait for a shed track to reach the front of the DSP
  /// queue before calling it unfinished.
  static const _shedWait = Duration(seconds: 120);

  bool _running = false;
  bool _stop = false;

  @override
  AnalysisRun build() => AnalysisRun.idle;

  /// Ask the pass to stop after the track in flight.
  void stop() {
    if (!_running) return;
    _stop = true;
    state = state.copyWith(note: 'stopping');
  }

  /// Forget the finished row. Verdicts live in the service's cache;
  /// this only forgets that the pass ran.
  void dismiss() {
    if (_running) return;
    state = AnalysisRun.idle;
  }

  /// Walk the catalog and resolve tempo/key for every track with a
  /// file. Verdicts already known come back off the disk cache, so a
  /// repeat pass is cheap and only pays for what is missing.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _stop = false;
    try {
      await _walk();
    } finally {
      _running = false;
    }
  }

  Future<void> _walk() async {
    final List<Song> songs;
    try {
      songs = await ref.read(songsProvider.future);
    } catch (e) {
      ArchLog.w('analysis', 'library unavailable: $e');
      state = AnalysisRun(
        status: AnalysisStatus.done,
        note: 'library not ready',
        endedMs: DateTime.now().millisecondsSinceEpoch,
      );
      return;
    }
    final view = ref.read(catalogViewProvider);
    final tracks = [
      for (final item in view.items)
        if (item.path.isNotEmpty) item,
    ];
    if (tracks.isEmpty || songs.isEmpty) {
      state = AnalysisRun(
        status: AnalysisStatus.done,
        note: 'nothing to analyse',
        endedMs: DateTime.now().millisecondsSinceEpoch,
      );
      return;
    }

    var done = 0;
    var found = 0;
    var missed = 0;
    var recent = <AnalysisChildView>[];
    state = AnalysisRun(
      status: AnalysisStatus.running,
      total: tracks.length,
    );
    ArchLog.i('analysis', 'pass start: ${tracks.length} tracks');

    var stopped = '';
    for (final track in tracks) {
      if (_stop) {
        stopped = 'stopped';
        break;
      }
      state = state.copyWith(
        active: AnalysisChildView(track.title, note: 'analysing'),
      );
      final note = await _analyzeOne(track);
      done++;
      final hit = note != 'no verdict';
      if (hit) {
        found++;
      } else {
        missed++;
      }
      recent = [
        ...recent,
        AnalysisChildView(track.title, note: note),
      ];
      if (recent.length > _recentCap) {
        recent = recent.sublist(recent.length - _recentCap);
      }
      state = state.copyWith(
        done: done,
        found: found,
        missed: missed,
        recent: recent,
        clearActive: true,
      );
      // A settled track resolves in one cache read; give the frame a
      // chance between tracks so a long pass never owns the isolate.
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }

    state = state.copyWith(
      status: AnalysisStatus.done,
      clearActive: true,
      recent: recent,
      note: stopped,
      endedMs: DateTime.now().millisecondsSinceEpoch,
    );
    ArchLog.i('analysis',
        'pass end: $found resolved, $missed missed, $done/${state.total}');
  }

  /// Resolve one track, waiting out a shed pass instead of guessing.
  Future<String> _analyzeOne(CatalogItem track) async {
    final svc = ref.read(metadataServiceProvider);
    final bucket =
        '${track.artist.toLowerCase()}\u0000${track.title.toLowerCase()}';
    // Subscribe first: a pass that finishes during the call below
    // would otherwise complete before anyone was listening.
    final completer = Completer<bool>();
    final sub = svc.dspDone.listen((key) {
      if (key == bucket && !completer.isCompleted) completer.complete(true);
    });
    try {
      final info = await svc
          .musicalInfoFor(
            title: track.title,
            artist: track.artist,
            path: track.path,
          )
          .timeout(_perTrack);
      final direct = _noteOf(info);
      if (direct != null) return direct;
      // Shed to the queue: wait for our bucket, then read the cache.
      final arrived = await completer.future.timeout(
        _shedWait,
        onTimeout: () => false,
      );
      if (!arrived) return 'no verdict';
      final again = await svc
          .musicalInfoFor(
            title: track.title,
            artist: track.artist,
            path: track.path,
          )
          .timeout(const Duration(seconds: 30));
      return _noteOf(again) ?? 'no verdict';
    } catch (e) {
      ArchLog.w('analysis', 'failed for ${track.title}: $e');
      return 'no verdict';
    } finally {
      await sub.cancel();
    }
  }

  /// '128 BPM · 8A', or null when the resolver learned nothing.
  static String? _noteOf(TrackMusicalInfo? info) {
    if (info == null) return null;
    final bpm = info.bpm;
    final key = info.openKey.trim().isNotEmpty
        ? info.openKey.trim()
        : info.keyOf.trim();
    if (bpm == null && key.isEmpty) return null;
    return [
      if (bpm != null) '${bpm.round()} BPM',
      if (key.isNotEmpty) key,
    ].join(' · ');
  }
}
