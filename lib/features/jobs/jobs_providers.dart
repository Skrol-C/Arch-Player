import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../needle/queue_store.dart';
import 'analysis_job.dart';
import 'art_cache.dart';
import 'job_model.dart';

/// Running and finished work, one list for the Jobs page.
/// Downloads, the art cache and the analysis pass are all adapters
/// onto [JobItem]; anything new joins here with the same shape.
final jobsProvider = Provider<List<JobItem>>((ref) {
  final rows = ref.watch(downloadQueueProvider);
  final art = ref.watch(artCacheProvider);
  final analysis = ref.watch(analysisJobProvider);
  return [
    ..._fromQueue(rows),
    if (art.visible) _fromArtCache(art),
    if (analysis.visible) _fromAnalysis(analysis),
  ];
});

/// The tempo/key pass as a job: real CPU per child, so it only ever
/// runs when asked.
JobItem _fromAnalysis(AnalysisRun run) {
  final children = <JobChild>[
    for (final c in run.recent)
      JobChild(
        id: 'analysis:${c.title}',
        label: c.title,
        detail: c.note,
        progress: 1,
        state: JobState.done,
      ),
    if (run.active != null)
      JobChild(
        id: 'analysis:${run.active!.title}',
        label: run.active!.title,
        detail: run.active!.note,
        progress: 0.5,
        state: JobState.active,
      ),
    if (run.status == AnalysisStatus.running && run.remaining > 0)
      JobChild(
        id: 'analysis:more',
        label: '${run.remaining} more',
        detail: 'queued',
        state: JobState.queued,
      ),
  ];
  return JobItem(
    id: 'analysis',
    kind: JobKind.analysis,
    title: 'Automix analysis',
    meta: [
      'Music analysis',
      '${run.done} of ${run.total}',
      '${run.found} resolved',
      if (run.note.isNotEmpty && run.status != AnalysisStatus.running) run.note,
    ].join(' · '),
    progress: run.progress,
    state: switch (run.status) {
      AnalysisStatus.running => JobState.active,
      AnalysisStatus.done => JobState.done,
      AnalysisStatus.idle => JobState.queued,
    },
    children: children,
    landedMs: run.endedMs,
  );
}

/// 8:30 pm, the one fact a finished row keeps.
String jobTimeLabel(int epochMs) {
  final t = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final minute = t.minute.toString().padLeft(2, '0');
  return '$hour:$minute ${t.hour < 12 ? 'am' : 'pm'}';
}

/// The portrait pass as a job: one child per artist, windowed so a
/// library of hundreds stays a tree and not a scroll.
JobItem _fromArtCache(ArtCacheRun run) {
  final children = <JobChild>[
    for (final c in run.recent)
      JobChild(
        id: 'art:${c.name}',
        label: c.name,
        detail: c.note,
        progress: 1,
        state: JobState.done,
      ),
    if (run.active != null)
      JobChild(
        id: 'art:${run.active!.name}',
        label: run.active!.name,
        detail: run.active!.note,
        progress: 0.5,
        state: JobState.active,
      ),
    if (run.status == ArtCacheStatus.running && run.remaining > 0)
      JobChild(
        id: 'art:more',
        label: '${run.remaining} more',
        detail: 'queued',
        state: JobState.queued,
      ),
  ];
  return JobItem(
    id: 'art-cache',
    kind: JobKind.art,
    title: 'Artist portraits',
    meta: [
      'Art cache',
      '${run.done} of ${run.total}',
      if (run.failed > 0) '${run.failed} missed' else '${run.cached} cached',
      if (run.note.isNotEmpty && run.status != ArtCacheStatus.running) run.note,
    ].join(' · '),
    progress: run.progress,
    state: switch (run.status) {
      ArtCacheStatus.running => JobState.active,
      ArtCacheStatus.done => JobState.done,
      ArtCacheStatus.idle => JobState.queued,
    },
    children: children,
    landedMs: run.endedMs,
  );
}

final _phaseLabel = {
  QueuePhase.resolving: 'Finding',
  QueuePhase.downloading: 'Pulling',
  QueuePhase.decrypting: 'Unlocking',
  QueuePhase.publishing: 'Landing',
};

JobState _stateOf(QueueState s) => switch (s) {
      QueueState.queued => JobState.queued,
      QueueState.active => JobState.active,
      QueueState.paused => JobState.paused,
      QueueState.done => JobState.done,
      QueueState.failed => JobState.failed,
    };

/// The phase ladder for one track. Completed phases read done, the
/// current one is active, later ones are queued. Only the child that
/// is actually running gets a trace.
List<JobStep> _stepsFor(QueueJob j) {
  if (j.state != QueueState.active) return const [];
  const order = [
    QueuePhase.resolving,
    QueuePhase.downloading,
    QueuePhase.decrypting,
    QueuePhase.publishing,
  ];
  final at = order.indexOf(j.phase);
  return [
    for (var i = 0; i < order.length; i++)
      JobStep(
        _phaseLabel[order[i]]!,
        detail: switch (order[i]) {
          QueuePhase.downloading when i == at =>
            '${(j.progress * 100).round()}%',
          _ => '',
        },
        state: i < at
            ? JobState.done
            : i == at
                ? JobState.active
                : JobState.queued,
      ),
  ];
}

JobChild _childOf(QueueJob j) {
  final pct = j.progress <= 0 ? '' : '${(j.progress * 100).round()}%';
  return JobChild(
    id: j.id,
    needsVerify: (j.error ?? '').startsWith('Needs verification: '),
    label: j.title,
    detail: switch (j.state) {
      QueueState.active =>
        '${j.providerName.isEmpty ? j.phase.name : j.providerName}'
            '${pct.isEmpty ? '' : ' · $pct'}',
      QueueState.done => 'landed',
      QueueState.failed =>
        (j.error ?? 'failed').replaceFirst('Needs verification: ', ''),
      QueueState.paused => 'paused',
      QueueState.queued => 'queued',
    },
    progress: j.progress,
    state: _stateOf(j.state),
    steps: _stepsFor(j),
  );
}

JobState _aggregate(List<QueueJob> batch) {
  final finished = batch.where((j) =>
      j.state == QueueState.done || j.state == QueueState.failed);
  if (finished.length == batch.length) {
    return batch.every((j) => j.state == QueueState.done)
        ? JobState.done
        : JobState.failed;
  }
  if (batch.any((j) => j.state == QueueState.active)) return JobState.active;
  if (batch.any((j) => j.state == QueueState.paused)) return JobState.paused;
  return JobState.queued;
}

double _fractionOf(List<QueueJob> batch) {
  if (batch.isEmpty) return 0;
  var sum = 0.0;
  for (final j in batch) {
    if (j.state == QueueState.done) {
      sum += 1;
    } else if (j.state == QueueState.active) {
      sum += j.progress.clamp(0.0, 0.95);
    }
  }
  return (sum / batch.length).clamp(0.0, 1.0);
}

List<JobItem> _fromQueue(List<QueueJob> rows) {
  final jobs = <JobItem>[];
  var i = 0;
  while (i < rows.length) {
    final batchId = rows[i].batchId;
    var end = i;
    while (end < rows.length && rows[end].batchId == batchId) {
      end++;
    }
    final batch = rows.sublist(i, end);
    i = end;

    final first = batch.first;
    final state = _aggregate(batch);
    final done = batch
        .where((j) =>
            j.state == QueueState.done || j.state == QueueState.failed)
        .length;
    final active = batch.where((j) => j.state == QueueState.active).toList();

    if (batch.length == 1) {
      jobs.add(JobItem(
        id: first.id,
        kind: JobKind.download,
        title: first.title,
        meta: [
          if (first.artist.isNotEmpty) first.artist,
          if (first.providerName.isNotEmpty) first.providerName,
        ].join(' · '),
        art: first.art,
        progress: _fractionOf(batch),
        state: state,
        children: const [],
        landedMs: first.landedMs,
      ));
      continue;
    }

    final album = first.album.isEmpty ? 'Album pull' : first.album;
    jobs.add(JobItem(
      id: batchId,
      kind: JobKind.download,
      title: album,
      meta: state == JobState.active && active.isNotEmpty
          ? (active.length > 1
              ? '$done of ${batch.length} · ${active.length} pulling'
              : '$done of ${batch.length} · ${active.first.title}')
          : '$done of ${batch.length} landed',
      art: first.art,
      progress: _fractionOf(batch),
      state: state,
      children: [for (final j in batch) _childOf(j)],
      // A batch is finished when its last track lands.
      landedMs: batch.map((j) => j.landedMs).reduce(
            (a, b) => a > b ? a : b,
          ),
    ));
  }
  return jobs;
}
