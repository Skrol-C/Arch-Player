import 'dart:convert';

import 'package:arch_player/features/jobs/jobs_providers.dart';
import 'package:arch_player/features/needle/extension.dart';
import 'package:arch_player/features/needle/needle_store.dart';
import 'package:arch_player/features/needle/queue_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Queue contract under lanes: claiming, pausing a batch, cancelling a
/// batch, clearing landed work, and the restore merge that keeps a
/// pull enqueued during a cold start from being overwritten.
InstalledExtension _provider(String id) => InstalledExtension(
      id: id,
      displayName: id,
      version: '1',
      description: '',
      roles: const ['download'],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<ProviderContainer> boot() async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(downloadQueueProvider.notifier).restored;
    return container;
  }

  String enqueue(
    ProviderContainer c,
    String title, {
    String batchId = '',
    String artist = 'Artist',
  }) =>
      c.read(downloadQueueProvider.notifier).enqueue(
            title: title,
            artist: artist,
            album: 'Album',
            batchId: batchId,
            providers: [_provider('deezer')],
          );

  test('a repeated pull is deduped, not queued twice', () async {
    final c = await boot();
    final first = enqueue(c, 'One More Time');
    final second = enqueue(c, 'one more time');
    expect(second, first);
    expect(c.read(downloadQueueProvider), hasLength(1));
  });

  test('pausing a batch holds its rows and resume releases them', () async {
    final c = await boot();
    enqueue(c, 'A', batchId: 'b1');
    enqueue(c, 'B', batchId: 'b1');
    enqueue(c, 'C', batchId: 'b2');
    final queue = c.read(downloadQueueProvider.notifier);

    queue.setBatchPaused('b1', true);
    final afterPause = c.read(downloadQueueProvider);
    expect(
      afterPause.where((j) => j.state == QueueState.paused).map((j) => j.title),
      ['A', 'B'],
    );
    // The other batch is untouched.
    expect(
      afterPause.firstWhere((j) => j.title == 'C').state,
      QueueState.queued,
    );

    queue.setBatchPaused('b1', false);
    expect(
      c.read(downloadQueueProvider).every((j) => j.state == QueueState.queued),
      isTrue,
    );
  });

  test('cancelling a batch leaves other batches alone', () async {
    final c = await boot();
    enqueue(c, 'A', batchId: 'b1');
    enqueue(c, 'B', batchId: 'b1');
    enqueue(c, 'C', batchId: 'b2');
    c.read(downloadQueueProvider.notifier).cancelBatch('b1');
    final rows = c.read(downloadQueueProvider);
    expect(rows, hasLength(1));
    expect(rows.single.title, 'C');
  });

  test('clearing landed rows keeps the ones that still need work', () async {
    final c = await boot();
    final done = enqueue(c, 'Landed');
    final failed = enqueue(c, 'Failed');
    final queue = c.read(downloadQueueProvider.notifier);
    queue.update(done, state: QueueState.done, progress: 1);
    queue.update(failed, state: QueueState.failed, error: 'nope');

    queue.clearDone();
    final rows = c.read(downloadQueueProvider);
    expect(rows, hasLength(1));
    expect(rows.single.title, 'Failed');
  });

  test('landing stamps a time, retry clears it', () async {
    final c = await boot();
    final id = enqueue(c, 'Stamped');
    final queue = c.read(downloadQueueProvider.notifier);
    queue.update(id, state: QueueState.done, progress: 1);
    expect(c.read(downloadQueueProvider).single.landedMs, greaterThan(0));

    queue.retry(id);
    final row = c.read(downloadQueueProvider).single;
    expect(row.state, QueueState.queued);
    expect(row.landedMs, 0);
  });

  test('restore merges with a pull enqueued before it landed', () async {
    final persisted = QueueJob(
      id: 'old-1',
      title: 'Restored',
      artist: 'Artist',
      album: 'Album',
      batchId: 'b-old',
      providers: const [(id: 'deezer', name: 'deezer')],
      quality: 'lossless',
    );
    SharedPreferences.setMockInitialValues({
      'arch.queue': jsonEncode([persisted.toJson()]),
    });
    // Build first (the restore starts), enqueue synchronously, then let
    // the restore finish: the old row must not replace the new one.
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(downloadQueueProvider.notifier);
    final fresh = enqueue(container, 'Fresh');
    await notifier.restored;

    final rows = container.read(downloadQueueProvider);
    expect(rows, hasLength(2));
    expect(rows.first.title, 'Restored');
    expect(rows.map((j) => j.id), contains(fresh));
  });

  test('lane count clamps to its floor and ceiling', () async {
    final c = await boot();
    final lanes = c.read(downloadLanesProvider.notifier);
    await lanes.set(9);
    expect(c.read(downloadLanesProvider), DownloadLanesNotifier.max);
    await lanes.set(0);
    expect(c.read(downloadLanesProvider), DownloadLanesNotifier.min);
  });

  group('finished row time', () {
    test('reads as a 12-hour clock with a meridiem', () {
      expect(jobTimeLabel(DateTime(2026, 12, 7, 20, 30).millisecondsSinceEpoch),
          '8:30 pm');
      expect(jobTimeLabel(DateTime(2026, 12, 7, 0, 5).millisecondsSinceEpoch),
          '12:05 am');
      expect(jobTimeLabel(DateTime(2026, 12, 7, 12, 0).millisecondsSinceEpoch),
          '12:00 pm');
    });
  });
}
