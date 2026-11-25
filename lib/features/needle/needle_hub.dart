import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../library/library_providers.dart';
import '../library/song_row.dart' show FileArtImage;
import 'extension.dart';
import 'needle_store.dart';
import 'queue_runner.dart';
import 'queue_store.dart';
import 'session_grant.dart';
import 'verify_sheet.dart';

/// Needle hub: downloads queue. Catalog moved to the library index.
/// Search finds; this manages.
class NeedleHubPage extends ConsumerWidget {
  const NeedleHubPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return const Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: Text(
                'Needle',
                style: TextStyle(
                  fontFamily: 'ArchSerif',
                  fontSize: 32,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                ),
              ),
            ),
            SizedBox(height: 8),
            Expanded(
              child: _QueuePane(),
            ),
          ],
        ),
      ),
    );
  }
}

class _QueuePane extends ConsumerWidget {
  const _QueuePane();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(downloadQueueProvider);
    if (jobs.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 48),
        children: [
          const FocalEntrance(
            child: Text(
              'Nothing queued.',
              style: TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 24,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Pull a track from Search or a song page and it lands here with live progress.',
            style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                height: 1.5),
          ),
        ],
      );
    }
    // Album batches collapse into one heading with their tracks
    // underneath; standalone pulls stay exactly as they were.
    final entries = _groupEntries(jobs);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 48),
      itemCount: entries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (_, i) {
        final e = entries[i];
        if (e.batchId.isEmpty) return _JobRow(job: jobs[e.start]);
        return _AlbumGroup(
          batchId: e.batchId,
          jobs: jobs.sublist(e.start, e.end),
        );
      },
    );
  }

  /// Contiguous runs by batch id, in queue order. A batch keeps its
  /// tracks together even when other pulls are enqueued between
  /// them (the queue preserves insertion order).
  List<({String batchId, int start, int end})> _groupEntries(
      List<QueueJob> jobs) {
    // A batch of one is just a track: no heading for singles.
    final counts = <String, int>{};
    for (final j in jobs) {
      counts[j.batchId] = (counts[j.batchId] ?? 0) + 1;
    }
    final out = <({String batchId, int start, int end})>[];
    var i = 0;
    while (i < jobs.length) {
      final b = jobs[i].batchId;
      if ((counts[b] ?? 0) <= 1) {
        out.add((batchId: '', start: i, end: i + 1));
        i++;
        continue;
      }
      var j = i;
      while (j < jobs.length && jobs[j].batchId == b) {
        j++;
      }
      out.add((batchId: b, start: i, end: j));
      i = j;
    }
    return out;
  }
}

/// One album pull: cover, album name, done count, aggregate bar,
/// checkmark when every track landed. Expanding reveals the
/// ordinary per-track rows - the tracks themselves are unchanged
/// individual jobs.
class _AlbumGroup extends ConsumerStatefulWidget {
  final String batchId;
  final List<QueueJob> jobs;
  const _AlbumGroup({required this.batchId, required this.jobs});

  @override
  ConsumerState<_AlbumGroup> createState() => _AlbumGroupState();
}

class _AlbumGroupState extends ConsumerState<_AlbumGroup> {
  bool _expanded = true;

  int get _done => widget.jobs
      .where((j) =>
          j.state == QueueState.done || j.state == QueueState.failed)
      .length;
  int get _landed =>
      widget.jobs.where((j) => j.state == QueueState.done).length;
  int get _failed =>
      widget.jobs.where((j) => j.state == QueueState.failed).length;
  bool get _complete => _done >= widget.jobs.length;

  double get _fraction {
    if (widget.jobs.isEmpty) return 0;
    var sum = 0.0;
    for (final j in widget.jobs) {
      if (j.state == QueueState.done) {
        sum += 1;
      } else if (j.state == QueueState.active) {
        sum += j.progress.clamp(0.0, 0.95);
      }
    }
    return (sum / widget.jobs.length).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final first = widget.jobs.first;
    final album = first.album.isEmpty ? 'Album' : first.album;
    final art = [
      for (final j in widget.jobs)
        if (j.art.isNotEmpty) j.art,
    ].firstOrNull;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: art != null
                        ? CachedNetworkImage(
                            imageUrl: art,
                            width: 56,
                            height: 56,
                            fit: BoxFit.cover,
                            memCacheWidth: 112,
                            errorWidget: (ctx, _, _) =>
                                _groupArtFallback(ctx),
                          )
                        : _groupArtFallback(context),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          album,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _complete
                              ? (_failed == 0
                                  ? '${widget.jobs.length} of ${widget.jobs.length} landed'
                                  : '$_landed of ${widget.jobs.length} landed, $_failed failed')
                              : '$_done of ${widget.jobs.length} · ${first.artist}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: scheme.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: _complete ? 1 : _fraction,
                            minHeight: 5,
                            backgroundColor:
                                scheme.onSurface.withValues(alpha: 0.08),
                            valueColor: AlwaysStoppedAnimation(
                              _complete && _failed > 0
                                  ? scheme.onSurfaceVariant
                                  : archPink,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (_complete)
                    Icon(
                      _failed == 0
                          ? Icons.check_circle_rounded
                          : Icons.error_outline_rounded,
                      color: _failed == 0 ? archPink : scheme.onSurfaceVariant,
                      size: 22,
                    ),
                  IconButton(
                    onPressed: () =>
                        setState(() => _expanded = !_expanded),
                    icon: Icon(
                      _expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Column(
                children: [
                  for (final j in widget.jobs) ...[
                    _JobRow(job: j, compact: true),
                    if (j != widget.jobs.last) const SizedBox(height: 6),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _groupArtFallback(BuildContext context) {
    return Container(
      width: 56,
      height: 56,
      color: Theme.of(context).colorScheme.surface,
      child: Icon(Icons.album_outlined,
          color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }
}

class _JobRow extends ConsumerWidget {
  final QueueJob job;

  /// Inside an album group: tighter padding, smaller art, and the
  /// row does not need to repeat the album context its heading
  /// already carries.
  final bool compact;
  const _JobRow({required this.job, this.compact = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.read(downloadQueueProvider.notifier);
    final pct = job.progress <= 0
        ? ''
        : '  ${(job.progress * 100).round()}%';
    final phase = switch (job.phase) {
      QueuePhase.resolving => 'Finding',
      QueuePhase.downloading => 'Pulling',
      QueuePhase.decrypting => 'Unlocking',
      QueuePhase.publishing => 'Landing',
    };
    final needsVerify = job.state == QueueState.failed &&
        (job.error ?? '').startsWith('Needs verification: ');
    final status = needsVerify
        ? 'Verification needed'
        : switch (job.state) {
            QueueState.queued => 'Queued',
            QueueState.active => '$phase$pct',
            QueueState.paused => 'Paused',
            QueueState.done => 'Landed',
            QueueState.failed => job.error ?? 'Failed',
          };
    return Container(
      decoration: BoxDecoration(
        color: compact
            ? Colors.transparent
            : Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(compact ? 14 : 18),
      ),
      // Own transparent Material (invisible-splash exceptions).
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
        contentPadding: EdgeInsets.fromLTRB(
            compact ? 6 : 10, compact ? 2 : 6, 6, compact ? 2 : 6),
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(compact ? 9 : 12),
          child: job.art.isNotEmpty
              ? CachedNetworkImage(
            memCacheWidth: 112,
            memCacheHeight: 112,
            maxWidthDiskCache: 512,
            maxHeightDiskCache: 512,
                  imageUrl: job.art,
                  width: compact ? 40 : 56,
                  height: compact ? 40 : 56,
                  fit: BoxFit.cover,
                  errorWidget: (ctx, _, _) => _fallbackArt(ctx, ref),
                )
              : _fallbackArt(context, ref),
        ),
        title: Text(
          job.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: compact ? 14 : 16),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              [job.artist, job.providerName]
                  .where((s) => s.isNotEmpty)
                  .join('  |  '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: compact ? 12 : 13),
            ),
            SizedBox(height: compact ? 3 : 6),
            if (job.state == QueueState.active) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: job.progress > 0 ? job.progress : null,
                  minHeight: 5,
                  backgroundColor: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.08),
                  valueColor: const AlwaysStoppedAnimation(archPink),
                ),
              ),
              const SizedBox(height: 4),
            ],
            Text(
              status,
              style: TextStyle(
                color: job.state == QueueState.failed
                    ? archPink
                    : Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        trailing: _trailing(context, ref, queue),
        ),
      ),
    );
  }

  /// Queue art fallback: a job enqueued without a URL (album hub whose
  /// provider returned no art, playlist pending rows) still shows the
  /// real album cover once a matching file is in the library.
  Widget _fallbackArt(BuildContext context, WidgetRef ref) {
    final songs = ref.watch(songsProvider).value ?? const <Song>[];
    for (final s in songs) {
      if (normTitle(s.title) != normTitle(job.title)) continue;
      if (!artistsOverlap(s.artist, job.artist)) continue;
      return FileArtImage(
        path: s.path,
        albumId: s.albumId,
        size: 56,
        radius: 12,
      );
    }
    return Container(
      width: 56,
      height: 56,
      color: Theme.of(context).colorScheme.surface,
      child: Icon(Icons.music_note_rounded,
          color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }

  Future<void> _retry(
    BuildContext context, WidgetRef ref, DownloadQueueNotifier queue) async {
    // Capture the container while the widget is certainly mounted:
    // the verification flow awaits, and this BuildContext may be
    // gone by the time the pull starts.
    final container = ProviderScope.containerOf(context, listen: false);
    const prefix = 'Needs verification: ';
    final err = job.error ?? '';
    if (err.startsWith(prefix)) {
      final rest = err.substring(prefix.length);
      final inlineUrl = rest.startsWith('auth_url=')
          ? rest.substring('auth_url='.length)
          : '';
      InstalledExtension? provider;
      for (final p in ref.read(installedExtensionsProvider)) {
        if (p.id == job.providerId) {
          provider = p;
          break;
        }
      }
      if (provider != null) {
        final url = await SessionGrant.resolveAuthUrl(
            provider.id, inlineUrl);
        if (url != null && url.isNotEmpty && context.mounted) {
          final granted = await handleVerifyRequired(
            context,
            extId: provider.id,
            displayName: provider.displayName,
            authUrl: url,
          );
          if (granted) {
            queue.retry(job.id);
            runQueue(container);
          }
          return;
        }
      }
    }
    queue.retry(job.id);
    runQueue(container);
  }

  Widget _trailing(
      BuildContext context, WidgetRef ref, DownloadQueueNotifier queue) {
    switch (job.state) {
      case QueueState.done:
        return const Padding(
          padding: EdgeInsets.only(right: 8),
          child: Icon(Icons.check_circle_rounded, color: archPink),
        );
      case QueueState.failed:
        // Verify-gated pulls are not a dead end: name the action and
        // run the grant flow inline, then resume the pull.
        if ((job.error ?? '').startsWith('Needs verification: ')) {
          return TextButton(
            onPressed: () => _retry(context, ref, queue),
            child: const Text(
              'Verify',
              style: TextStyle(
                color: archPink,
                fontWeight: FontWeight.w700,
              ),
            ),
          );
        }
        return IconButton(
          tooltip: 'Retry',
          onPressed: () => _retry(context, ref, queue),
          icon: const Icon(Icons.refresh_rounded, color: archPink),
        );
      case QueueState.active:
        return IconButton(
          tooltip: 'Cancel',
          onPressed: () => queue.cancel(job.id),
          icon: Icon(Icons.close_rounded,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        );
      case QueueState.queued:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Pause',
              onPressed: () => queue.setPaused(job.id, true),
              icon: Icon(Icons.pause_rounded,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
            IconButton(
              tooltip: 'Remove',
              onPressed: () => queue.cancel(job.id),
              icon: Icon(Icons.close_rounded,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ],
        );
      case QueueState.paused:
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Resume',
              onPressed: () => queue.setPaused(job.id, false),
              icon: const Icon(Icons.play_arrow_rounded, color: archPink),
            ),
            IconButton(
              tooltip: 'Remove',
              onPressed: () => queue.cancel(job.id),
              icon: Icon(Icons.close_rounded,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ],
        );
    }
  }
}
