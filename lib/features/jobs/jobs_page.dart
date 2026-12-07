import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_easy/liquid_glass_easy.dart';

import '../../core/glass.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../needle/extension.dart';
import '../needle/needle_store.dart';
import '../needle/queue_runner.dart';
import '../needle/queue_store.dart';
import '../needle/session_grant.dart';
import '../needle/verify_sheet.dart';
import '../shell/dock.dart';
import 'analysis_job.dart';
import 'art_cache.dart';
import 'job_model.dart';
import 'jobs_providers.dart';

/// The Catalog | Jobs switch. Lives on both pages so the control never
/// moves while the pager does; the count is the pending-job badge.
class CatalogJobsSwitch extends ConsumerWidget {
  final int index;
  final ValueChanged<int> onTap;

  const CatalogJobsSwitch({
    super.key,
    required this.index,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    // The badge counts work, not just pulls: a portrait sweep or an
    // analysis pass is running background work too, and a Jobs tab
    // that reads zero while one is visibly working is a lie.
    final pending = ref.watch(jobsProvider).where((j) => j.isRunning).length;
    Widget seg(String label, int i, {Widget? badge}) => Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onTap(i),
            child: AnimatedContainer(
              duration: Motion.reduced(context)
                  ? Duration.zero
                  : Motion.stateChange,
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(vertical: 9),
              decoration: BoxDecoration(
                color: index == i ? scheme.surface : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
                border: index == i
                    ? Border.all(
                        color: scheme.onSurface.withValues(alpha: 0.10),
                      )
                    : null,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: index == i
                          ? scheme.onSurface
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                  if (badge != null) ...[
                    const SizedBox(width: 6),
                    badge,
                  ],
                ],
              ),
            ),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          children: [
            seg('Catalog', 0),
            seg(
              'Jobs',
              1,
              badge: pending == 0
                  ? null
                  : Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: archPink.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '$pending',
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: archPink,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The Jobs page: running work first, finished work folded to one line.
/// Same task-tree reading as the design-studio cut
/// (`docs/design-studio/catalog-jobs.html`).
class CatalogJobsPage extends ConsumerWidget {
  final int index;
  final ValueChanged<int> onTap;

  const CatalogJobsPage({
    super.key,
    required this.index,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final jobs = ref.watch(jobsProvider);
    final running = [for (final j in jobs) if (j.isRunning) j];
    final finished = [for (final j in jobs) if (!j.isRunning) j];

    return DockScrollReporter(
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverToBoxAdapter(child: SizedBox(height: 64)),
          SliverToBoxAdapter(child: _header(context, ref)),
          SliverToBoxAdapter(child: CatalogJobsSwitch(index: index, onTap: onTap)),
          if (jobs.isEmpty)
            SliverToBoxAdapter(child: _empty(context))
          else ...[
            if (running.isNotEmpty) ...[
              SliverToBoxAdapter(child: _sectionLabel(context, 'Running')),
              for (final job in running)
                SliverToBoxAdapter(
                  child: _JobCard(
                    job: job,
                    scheme: scheme,
                    onVerify: (id) => _verify(context, ref, id),
                    onRetry: (id) => _retry(context, ref, id),
                  ),
                ),
            ],
            if (finished.isNotEmpty) ...[
              SliverToBoxAdapter(
                child: _sectionLabel(
                  context,
                  'Finished',
                  trailing: finished.any((j) => j.state == JobState.done)
                      ? TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: const Size(0, 28),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () {
                            ref
                                .read(downloadQueueProvider.notifier)
                                .clearDone();
                            ref.read(artCacheProvider.notifier).dismiss();
                            ref.read(analysisJobProvider.notifier).dismiss();
                          },
                          child: const Text(
                            'Clear',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: archPink,
                            ),
                          ),
                        )
                      : null,
                ),
              ),
              for (final job in finished)
                SliverToBoxAdapter(
                  child: _JobCard(
                    job: job,
                    scheme: scheme,
                    onVerify: (id) => _verify(context, ref, id),
                    onRetry: (id) => _retry(context, ref, id),
                  ),
                ),
            ],
          ],
          const SliverToBoxAdapter(child: SizedBox(height: 170)),
        ],
      ),
    );
  }

  /// Verify-gated pull: run the provider's grant flow, then resume the
  /// job. Same contract as the Needle hub's Verify button.
  Future<void> _verify(
    BuildContext context,
    WidgetRef ref,
    String jobId,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final queue = ref.read(downloadQueueProvider.notifier);
    QueueJob? job;
    for (final j in ref.read(downloadQueueProvider)) {
      if (j.id == jobId) job = j;
    }
    if (job == null) return;
    const prefix = 'Needs verification: ';
    final err = job.error ?? '';
    if (!err.startsWith(prefix)) return;
    final rest = err.substring(prefix.length);
    final inlineUrl =
        rest.startsWith('auth_url=') ? rest.substring('auth_url='.length) : '';
    InstalledExtension? provider;
    for (final p in ref.read(installedExtensionsProvider)) {
      if (p.id == job.providerId) {
        provider = p;
        break;
      }
    }
    if (provider == null) return;
    final url = await SessionGrant.resolveAuthUrl(provider.id, inlineUrl);
    if (url == null || url.isEmpty || !context.mounted) return;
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
  }

  void _retry(BuildContext context, WidgetRef ref, String jobId) {
    final container = ProviderScope.containerOf(context, listen: false);
    ref.read(downloadQueueProvider.notifier).retry(jobId);
    runQueue(container);
  }

  Widget _header(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final dark = isDarkGlass(context);
    final art = ref.watch(artCacheProvider);
    final artRunning = art.status == ArtCacheStatus.running;
    final analysis = ref.watch(analysisJobProvider);
    final analysisRunning = analysis.status == AnalysisStatus.running;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          GestureDetector(
            onTap: () => Navigator.of(context).maybePop(),
            child: LiquidGlassLens(
              style: ArchGlass.circle(radius: 22, dark: dark),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(
                    Icons.chevron_left_rounded,
                    color: scheme.onSurface,
                    size: 22,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Jobs',
              style: TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 28,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
                color: scheme.onSurface,
              ),
            ),
          ),
          GestureDetector(
            onTap: () {
              final notifier = ref.read(artCacheProvider.notifier);
              artRunning ? notifier.stop() : notifier.start(manual: true);
            },
            child: LiquidGlassLens(
              style: ArchGlass.circle(radius: 22, dark: dark),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(
                    artRunning ? Icons.stop_rounded : Icons.brush_outlined,
                    color: artRunning ? archPink : scheme.onSurface,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () {
              final notifier = ref.read(analysisJobProvider.notifier);
              analysisRunning ? notifier.stop() : notifier.start();
            },
            child: LiquidGlassLens(
              style: ArchGlass.circle(radius: 22, dark: dark),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(
                    analysisRunning
                        ? Icons.stop_rounded
                        : Icons.graphic_eq_rounded,
                    color: analysisRunning ? archPink : scheme.onSurface,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(BuildContext context, String label, {Widget? trailing}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          ?trailing,        ],
      ),
    );
  }

  Widget _empty(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: scheme.onSurface.withValues(alpha: 0.10)),
      ),
      child: Text(
        'Nothing running. Pulls, art caching and analysis show up here '
        'as they work.',
        textAlign: TextAlign.center,
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: 13,
          height: 1.6,
        ),
      ),
    );
  }
}

/// Parent job row. Running jobs open by default; finished ones are a
/// single checked line with the time they landed.
class _JobCard extends StatefulWidget {
  final JobItem job;
  final ColorScheme scheme;
  final void Function(String id) onVerify;
  final void Function(String id) onRetry;

  const _JobCard({
    required this.job,
    required this.scheme,
    required this.onVerify,
    required this.onRetry,
  });

  @override
  State<_JobCard> createState() => _JobCardState();
}

class _JobCardState extends State<_JobCard> {
  late bool _open = widget.job.isRunning && widget.job.isBatch;

  @override
  Widget build(BuildContext context) {
    final scheme = widget.scheme;
    final job = widget.job;
    final done = job.state == JobState.done;
    final failed = job.state == JobState.failed;
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      decoration: BoxDecoration(
        color: done ? Colors.transparent : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(18),
        border: done || failed
            ? Border.all(color: scheme.onSurface.withValues(alpha: 0.10))
            : null,
      ),
      child: Column(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: job.isBatch
                ? () => setState(() => _open = !_open)
                : null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
              child: Row(
                children: [
                  _art(job, scheme),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          job.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          job.meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (job.isRunning)
                    Text(
                      '${(job.progress * 100).round()}%',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: archPink,
                      ),
                    )
                  else ...[
                    if (job.landedMs > 0 && !failed)
                      Text(
                        jobTimeLabel(job.landedMs),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    const SizedBox(width: 6),
                    Icon(
                      failed
                          ? Icons.error_outline_rounded
                          : Icons.check_circle_rounded,
                      size: 20,
                      color: failed ? scheme.onSurfaceVariant : archPink,
                    ),
                  ],
                  if (job.isBatch && job.isRunning) ...[
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      turns: _open ? 0.25 : 0,
                      duration: Motion.reduced(context) ? Duration.zero : Motion.stateChange,
                      child: Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (job.isRunning && !job.isBatch)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: _bar(job.progress),
            ),
          if (job.isRunning && job.isBatch)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: _bar(job.progress),
            ),
          if (_open && job.isBatch && job.isRunning)
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 0, 12, 12),
              child: Container(
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(
                      color: scheme.onSurface.withValues(alpha: 0.10),
                    ),
                  ),
                ),
                padding: const EdgeInsets.only(left: 12),
                child: Column(
                  children: [
                    for (final child in job.children) _child(child, scheme),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _bar(double value) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: LinearProgressIndicator(
        value: value,
        minHeight: 3,
        backgroundColor:
            widget.scheme.onSurface.withValues(alpha: 0.08),
        valueColor: const AlwaysStoppedAnimation(archPink),
      ),
    );
  }

  Widget _art(JobItem job, ColorScheme scheme) {
    if (job.art.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: CachedNetworkImage(
          imageUrl: job.art,
          width: 42,
          height: 42,
          fit: BoxFit.cover,
          memCacheWidth: 84,
          errorWidget: (ctx, _, _) => _artFallback(job.kind, scheme),
        ),
      );
    }
    return _artFallback(job.kind, scheme);
  }

  Widget _artFallback(JobKind kind, ColorScheme scheme) {
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(
        switch (kind) {
          JobKind.download => Icons.arrow_downward_rounded,
          JobKind.art => Icons.brush_outlined,
          JobKind.analysis => Icons.graphic_eq_rounded,
        },
        size: 20,
        color: scheme.onSurfaceVariant,
      ),
    );
  }

  Widget _child(JobChild child, ColorScheme scheme) {
    final done = child.state == JobState.done;
    final active = child.state == JobState.active;
    final failed = child.state == JobState.failed;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 12,
                child: done
                    ? const Icon(Icons.check_rounded,
                        size: 11, color: archPink)
                    : Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: active ? archPink : scheme.onSurfaceVariant,
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  child.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: done ? scheme.onSurfaceVariant : scheme.onSurface,
                  ),
                ),
              ),
              if (active) ...[
                _miniBar(child.progress, scheme),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  child.detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: failed
                        ? archPink
                        : active
                            ? archPink
                            : scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (failed && child.needsVerify) ...[
                const SizedBox(width: 4),
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => widget.onVerify(child.id),
                  child: const Text(
                    'Verify',
                    style: TextStyle(
                      color: archPink,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ] else if (failed) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Retry',
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  onPressed: () => widget.onRetry(child.id),
                  icon: const Icon(Icons.refresh_rounded,
                      size: 15, color: archPink),
                ),
              ],
            ],
          ),
        ),
        if (child.steps.isNotEmpty) _steps(child.steps, scheme),
      ],
    );
  }

  Widget _miniBar(double value, ColorScheme scheme) {
    return SizedBox(
      width: 54,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(
          value: value,
          minHeight: 3,
          backgroundColor:
              scheme.onSurface.withValues(alpha: 0.08),
          valueColor: const AlwaysStoppedAnimation(archPink),
        ),
      ),
    );
  }

  /// The phase trace of the one running child, one level deeper.
  Widget _steps(List<JobStep> steps, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(left: 15, bottom: 2),
      child: Container(
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: scheme.onSurface.withValues(alpha: 0.10)),
          ),
        ),
        padding: const EdgeInsets.only(left: 11),
        child: Column(
          children: [
            for (final step in steps)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    SizedBox(
                      width: 13,
                      child: step.state == JobState.done
                          ? const Icon(Icons.check_rounded,
                              size: 10, color: archPink)
                          : Text(
                              '↳',
                              style: TextStyle(
                                fontSize: 11,
                                color: step.state == JobState.active
                                    ? archPink
                                    : scheme.onSurfaceVariant
                                        .withValues(alpha: 0.6),
                              ),
                            ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      step.label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: step.state == JobState.active
                            ? FontWeight.w700
                            : FontWeight.w600,
                        color: step.state == JobState.active
                            ? archPink
                            : step.state == JobState.done
                                ? scheme.onSurfaceVariant
                                : scheme.onSurfaceVariant
                                    .withValues(alpha: 0.6),
                      ),
                    ),
                    if (step.detail.isNotEmpty) ...[
                      const SizedBox(width: 7),
                      Text(
                        step.detail,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: step.state == JobState.active
                              ? archPink
                              : scheme.onSurfaceVariant
                                  .withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
