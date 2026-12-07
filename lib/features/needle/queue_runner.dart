import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/jobs/job_art.dart';
import '../../core/jobs/notify.dart';
import '../../core/log.dart';
import '../library/library_providers.dart';
import 'catalog_store.dart';
import 'extension.dart';
import 'needle_store.dart';
import 'pull.dart';
import 'queue_store.dart';
import 'sandbox.dart';

/// Queue runner: executes queued jobs through pullTrack with phase
/// progress, several at a time. Failures fall through the job's
/// ordered providers (smart router) before surfacing.
///
/// Lanes (see [downloadLanesProvider]): one scheduler owns N workers,
/// each of which claims the next queued row and runs it to a verdict.
/// Every extension call builds its own QuickJS runtime, so parallel
/// pulls into one provider are safe; the lane count exists because
/// they all share one radio. One lane is the old serial behaviour.
///
/// Takes a [ProviderContainer], never a WidgetRef: the pull
/// awaits for many seconds, and touching a widget-owned ref
/// after an await throws once that widget is gone (the runner
/// outlives the sheet/hub that started it). The container
/// lives as long as the app scope, so it is always safe.
///
/// Honest limits: an in-flight extension call cannot be aborted
/// (cancel of an active job removes the row; the phase finishes
/// and the track still lands). Verify-gated pulls fail with the
/// auth URL in the error; the user completes verification from
/// search, then retries.
bool _running = false;

/// Landed/failed across a drain, shared by every lane.
class _Tally {
  int landed = 0;
  int failed = 0;
}

Future<void> runQueue(ProviderContainer container) async {
  if (_running) return;
  _running = true;
  final tally = _Tally();
  try {
    // A job enqueued in the instant the last lane empties would be
    // stranded behind the re-entry guard, so drain until the queue is
    // honestly empty. The pass cap only stops a pathological loop.
    for (var pass = 0; pass < 8; pass++) {
      await _drain(container, tally);
      final queued = container
          .read(downloadQueueProvider)
          .any((j) => j.state == QueueState.queued);
      if (!queued) break;
    }
  } finally {
    _running = false;
    await ArchNotify.queueSummary(landed: tally.landed, failed: tally.failed);
    await JobArt.prune();
  }
}

/// Library refresh after a landing, coalesced: three lanes landing
/// together must not run three MediaStore scans at once.
Timer? _songsRefresh;

void _refreshSongsSoon(ProviderContainer container) {
  _songsRefresh?.cancel();
  _songsRefresh = Timer(const Duration(milliseconds: 700), () {
    _songsRefresh = null;
    container.invalidate(songsProvider);
  });
}

Future<void> _drain(ProviderContainer container, _Tally tally) async {
  final queue = container.read(downloadQueueProvider.notifier);
  final lanes = container.read(downloadLanesProvider).clamp(1, 8);
  await Future.wait([
    for (var i = 0; i < lanes; i++) _lane(container, queue, tally),
  ]);
}

/// One lane: claim the next queued job, run it, repeat until the
/// queue is empty.
Future<void> _lane(
  ProviderContainer container,
  DownloadQueueNotifier queue,
  _Tally tally,
) async {
  while (true) {
    final next = _claimNext(container, queue);
    if (next == null) return;
    try {
      await _runJob(container, queue, next);
    } catch (e, stack) {
      // _runJob handles provider failures itself; anything reaching
      // here is a defect in the lane's own bookkeeping. Swallow it
      // into the row and keep the lane alive: one escaped error would
      // reject Future.wait, clear the running flag while sibling
      // lanes were still pulling, and let a second drain start on top
      // of them.
      ArchLog.e('queue', 'lane crashed on ${next.title}: $e', stack);
      queue.update(
        next.id,
        state: QueueState.failed,
        error: 'Pull failed: $e',
        progress: 0,
      );
    }
    final row = [
      for (final j in container.read(downloadQueueProvider))
        if (j.id == next.id) j,
    ].firstOrNull;
    if (row == null) continue;
    if (row.state == QueueState.done) tally.landed++;
    if (row.state == QueueState.failed) tally.failed++;
  }
}

/// Claim synchronously: the row flips to active before the first
/// await, so two lanes can never take the same job.
QueueJob? _claimNext(
  ProviderContainer container,
  DownloadQueueNotifier queue,
) {
  for (final j in container.read(downloadQueueProvider)) {
    if (j.state != QueueState.queued) continue;
    queue.update(
      j.id,
      state: QueueState.active,
      phase: QueuePhase.resolving,
      progress: 0.02,
      clearError: true,
    );
    return j;
  }
  return null;
}

/// Shade progress across lanes: one ongoing row, positioned by the
/// whole queue, captioned by whichever lane just ticked. Other lanes
/// are named as a count so the row never flickers between tracks.
void _notifyLane(
  ProviderContainer container,
  QueueJob job,
  double progress,
  String? artPath,
  String? batchArt,
) {
  final rows = container.read(downloadQueueProvider);
  final total = rows.length.clamp(1, 999);
  var landed = 0;
  var pulling = 0;
  var units = 0.0;
  for (final r in rows) {
    if (r.state == QueueState.done || r.state == QueueState.failed) {
      landed++;
      units += 1;
    } else if (r.state == QueueState.active) {
      pulling++;
      units += (r.id == job.id ? progress : r.progress).clamp(0.0, 0.95);
    }
  }
  final fraction = (units / total).clamp(0.0, 1.0);
  final others = pulling > 1 ? ' +${pulling - 1} more' : '';
  final album = job.album.isNotEmpty;
  unawaited(ArchNotify.queueProgress(
    headline: album
        ? job.album
        : (pulling > 1 ? 'Pulling $pulling at once' : 'Pulling'),
    body: album
        ? '$landed of $total · ${job.title}$others'
        : '${job.title}$others',
    position: (landed + 1).clamp(1, total),
    total: total,
    fraction: fraction,
    artPath: album ? batchArt : artPath,
  ));
}

Future<void> _runJob(
  ProviderContainer container,
  DownloadQueueNotifier queue,
  QueueJob job,
) async {
  // Job may have been cancelled while waiting.
  if (!container.read(downloadQueueProvider).any((j) => j.id == job.id)) {
    return;
  }
  final installed = container.read(installedExtensionsProvider);
  InstalledExtension? providerFor(String id) {
    for (final p in installed) {
      if (p.id == id) return p;
    }
    return null;
  }

  var attempt = job.attempt;
  // Shade art, resolved once per job (not per progress tick):
  // remote cover downloads here, then every progress update
  // reuses the local file. Null stays text-only, never blocks.
  final artPath = await JobArt.resolve(job.art, job.id);
  // Album batches keep one art row: the album cover, resolved by
  // its own batch id so it survives per-track art being empty.
  final batchArt = job.batchId.isEmpty
      ? null
      : await JobArt.resolve(job.art, job.batchId);
  while (true) {
    if (!container.read(downloadQueueProvider).any((j) => j.id == job.id)) {
      return;
    }
    final providers = container
        .read(downloadQueueProvider)
        .firstWhere((j) => j.id == job.id)
        .providers;
    if (attempt >= providers.length) {
      queue.update(job.id,
          state: QueueState.failed,
          error: 'No provider could pull it',
          progress: 0);
      return;
    }
    final meta = providers[attempt];
    final provider = providerFor(meta.id);
    if (provider == null || !provider.enabled) {
      attempt++;
      queue.update(job.id, attempt: attempt);
      continue;
    }
    queue.update(job.id,
        state: QueueState.active,
        attempt: attempt,
        phase: QueuePhase.resolving,
        progress: 0.05,
        clearError: true);
    String landedPath = '';
    String landedFormat = '';
    try {
      final pulled = await pullTrack(
        provider: provider,
        title: job.title,
        artist: job.artist,
        isrc: job.isrc,
        quality: job.quality,
        album: job.album.isEmpty ? null : job.album,
        artUrl: job.art,
        releaseType: job.releaseType,
        onPhase: (phase, progress) {
          queue.update(job.id, phase: phase, progress: progress);
          // Shade progress, throttled inside the notifier: the
          // runner ticks fast and the shade updates at most 1Hz.
          _notifyLane(container, job, progress, artPath, batchArt);
        },
      );
      landedPath = pulled.path;
      landedFormat = pulled.format;
      if (!container.read(downloadQueueProvider).any((j) => j.id == job.id)) {
        // Cancelled mid-flight: row gone, track still landed.
        _refreshSongsSoon(container);
        return;
      }
      // Adopted credit: the provider's own artists win; the queue
      // artist (search-hit level, or page level from artist pages)
      // is fallback. Filenames and dedup stay on job.artist.
      final credit =
          pulled.artists.trim().isNotEmpty ? pulled.artists.trim() : job.artist;
      queue.update(job.id,
          state: QueueState.done, phase: QueuePhase.publishing, progress: 1);
      ArchLog.i('queue', 'landed ${job.title} via ${provider.id}');
      final catalog = container.read(catalogProvider.notifier);
      // Re-pull replaces: one entry per recording. Match on BOTH
      // the adopted credit and the queue artist: older entries were
      // filed under page context, and exact-match identity would
      // otherwise let them pile up as numbered duplicates. The file
      // itself survives for now — Dart has no write access under
      // scoped storage — and this is the single place native delete
      // plugs in later.
      final priorIds = {
        for (final p in catalog.priorFor(job.title, credit)) p.id,
        for (final p in catalog.priorFor(job.title, job.artist)) p.id,
      };
      if (priorIds.isNotEmpty) {
        await catalog.removeIds(priorIds);
        ArchLog.i('queue', 'replaced ${priorIds.length} earlier ${job.title}');
      }
      await catalog.record(CatalogEntry(
            id: 'c${DateTime.now().millisecondsSinceEpoch}',
            title: job.title,
            artist: credit,
            album: job.album,
            art: job.art,
            provider: provider.displayName,
            quality: job.quality,
            landedMs: DateTime.now().millisecondsSinceEpoch,
            path: landedPath,
            format: landedFormat,
            releaseType: job.releaseType,
            bytes: pulled.bytes,
          ));
      container.read(needleGlowProvider.notifier).state = true;
      // Short hold: with lanes running, a long pause here costs the
      // whole queue a slot, and the glow itself survives until the
      // pill is opened.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      _refreshSongsSoon(container);
      return;
    } on NeedleException catch (e) {
      if (e.code == 'verify-required') {
        queue.update(job.id,
            state: QueueState.failed,
            error: 'Needs verification: ${e.message}',
            progress: 0);
        ArchLog.w('queue', 'verify required for ${job.title}');
        return;
      }
      attempt++;
      ArchLog.w('queue',
          'attempt $attempt/${providers.length} failed for ${job.title}: ${e.code}');
      if (attempt >= providers.length) {
        queue.update(job.id,
            state: QueueState.failed,
            error: switch (e.code) {
              'unavailable' => 'Not available from ${meta.name}',
              _ => 'Pull failed: ${e.code}',
            },
            progress: 0);
        return;
      }
      queue.update(job.id, attempt: attempt);
    }
  }
}
