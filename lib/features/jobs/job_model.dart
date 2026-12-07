/// A job is one piece of background work: an album pull, an art cache
/// pass, a music analysis run. Children are the units of that work
/// (tracks, artists, songs); steps are the phase trace of the one child
/// currently running. The UI renders this like a task tree, not a list
/// of downloads.
library;

enum JobKind { download, art, analysis }

enum JobState { queued, active, paused, done, failed }

class JobStep {
  final String label;
  final String detail;
  final JobState state;

  const JobStep(this.label, {this.detail = '', this.state = JobState.queued});
}

class JobChild {
  /// Queue job id: the handle for Verify and Retry actions.
  final String id;
  final String label;
  final String detail;
  final double progress;
  final JobState state;
  final bool needsVerify;
  final List<JobStep> steps;

  const JobChild({
    required this.id,
    required this.label,
    this.detail = '',
    this.progress = 0,
    this.state = JobState.queued,
    this.needsVerify = false,
    this.steps = const [],
  });
}

class JobItem {
  final String id;
  final JobKind kind;
  final String title;
  final String meta;
  final String art;
  final double progress;
  final JobState state;
  final List<JobChild> children;

  /// When the work finished, epoch ms (0 while unfinished). A finished
  /// row carries the time instead of a progress bar.
  final int landedMs;

  const JobItem({
    required this.id,
    required this.kind,
    required this.title,
    this.meta = '',
    this.art = '',
    this.progress = 0,
    this.state = JobState.queued,
    this.children = const [],
    this.landedMs = 0,
  });

  bool get isRunning =>
      state == JobState.active ||
      state == JobState.queued ||
      state == JobState.paused;

  /// A batch of one is just a row: no heading, no children list.
  bool get isBatch => children.length > 1;
}
