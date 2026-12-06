import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../needle/queue_store.dart';
import 'job_model.dart';

/// Running and finished work, one list for the Jobs page.
/// Downloads are the first adapter onto [JobItem]; art caching and
/// analysis join here as their queues land, same shape.
final jobsProvider = Provider<List<JobItem>>((ref) {
  final rows = ref.watch(downloadQueueProvider);
  return _fromQueue(rows);
});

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
      ));
      continue;
    }

    final album = first.album.isEmpty ? 'Album pull' : first.album;
    jobs.add(JobItem(
      id: batchId,
      kind: JobKind.download,
      title: album,
      meta: state == JobState.active && active.isNotEmpty
          ? '$done of ${batch.length} · ${active.first.title}'
          : '$done of ${batch.length} landed',
      art: first.art,
      progress: _fractionOf(batch),
      state: state,
      children: [for (final j in batch) _childOf(j)],
    ));
  }
  return jobs;
}
