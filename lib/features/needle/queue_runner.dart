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

/// Queue runner: executes queued jobs sequentially through
/// pullTrack with phase progress. Failures fall through the
/// job's ordered providers (smart router) before surfacing.
/// One runner at a time; enqueue/retry/unpause kick it.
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

Future<void> runQueue(ProviderContainer container) async {
  if (_running) return;
  _running = true;
  var landed = 0;
  var failed = 0;
  try {
    final result = await _drain(container);
    landed = result.landed;
    failed = result.failed;
  } finally {
    _running = false;
    await ArchNotify.queueSummary(landed: landed, failed: failed);
    await JobArt.prune();
  }
}

Future<({int landed, int failed})> _drain(ProviderContainer container) async {
  var landed = 0;
  var failed = 0;
  final queue = container.read(downloadQueueProvider.notifier);
  while (true) {
    final jobs = container.read(downloadQueueProvider);
    QueueJob? next;
    for (final j in jobs) {
      if (j.state == QueueState.queued) {
        next = j;
        break;
      }
    }
    if (next == null) return (landed: landed, failed: failed);
    await _runJob(container, queue, next);
    final row = [
      for (final j in container.read(downloadQueueProvider))
        if (j.id == next.id) j,
    ].firstOrNull;
    if (row == null) continue;
    if (row.state == QueueState.done) landed++;
    if (row.state == QueueState.failed) failed++;
  }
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
          final rows = container.read(downloadQueueProvider);
          if (job.batchId.isNotEmpty) {
            // Album batch: the headline is the album, the body names
            // the track and its position, the bar spans the album.
            final siblings = [
              for (final r in rows)
                if (r.batchId == job.batchId) r,
            ];
            var finished = 0;
            for (final r in siblings) {
              if (r.state == QueueState.done ||
                  r.state == QueueState.failed) {
                finished++;
              }
            }
            final total = siblings.length.clamp(1, 999);
            final pos = (finished + 1).clamp(1, total);
            final fraction = ((finished + progress.clamp(0.0, 1.0)) / total)
                .clamp(0.0, 1.0);
            unawaited(ArchNotify.queueProgress(
              headline: job.album.isNotEmpty ? job.album : 'Album',
              body: '$pos of $total · ${job.title}',
              position: pos,
              total: total,
              fraction: fraction,
              artPath: batchArt,
            ));
          } else {
            var finished = 0;
            for (final r in rows) {
              if (r.state == QueueState.done ||
                  r.state == QueueState.failed) {
                finished++;
              }
            }
            unawaited(ArchNotify.queueProgress(
              body: job.title,
              position: (finished + 1).clamp(1, rows.length.clamp(1, 999)),
              total: rows.length.clamp(1, 999),
              fraction: progress,
              artPath: artPath,
            ));
          }
        },
      );
      landedPath = pulled.path;
      landedFormat = pulled.format;
      if (!container.read(downloadQueueProvider).any((j) => j.id == job.id)) {
        // Cancelled mid-flight: row gone, track still landed.
        container.invalidate(songsProvider);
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
      await Future<void>.delayed(const Duration(seconds: 2));
      container.invalidate(songsProvider);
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
