import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../log.dart';
import '../nav.dart';

/// App notifications, Level 1 (app alive): an ongoing progress
/// row while Needle pulls run, plus a summary when the queue
/// drains. No headless/workmanager path: swiped-away execution
/// is out of scope by design, and the queue persists so reopening
/// resumes where it left off.
///
/// POST_NOTIFICATIONS is already in the manifest; the runtime
/// grant is asked here on 33+. Everything is best-effort and
/// never throws: a dead notifier silences badges, never pulls.
abstract final class ArchNotify {
  static const int queueId = 1001;

  static const AndroidNotificationChannel _progressChannel =
      AndroidNotificationChannel(
    'arch_queue',
    'Downloads',
    description: 'Needle pull progress',
    importance: Importance.low,
    showBadge: true,
  );

  static const AndroidNotificationChannel _doneChannel =
      AndroidNotificationChannel(
    'arch_done',
    'Completed',
    description: 'Finished pulls and job summaries',
    importance: Importance.defaultImportance,
    showBadge: true,
  );

  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  static bool _ready = false;
  static DateTime _lastProgress = DateTime.fromMillisecondsSinceEpoch(0);
  static double _lastFraction = -1;

  /// Payload carried by both queue notifications: taps route to
  /// the Needle tab (see Nav + the shell's route gate).
  static const String needlePayload = 'needle';

  /// Init once from main, after ArchLog. Never throws.
  static Future<void> init() async {
    try {
      const settings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      );
      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: _onTap,
      );
      // Cold start: the tap that launched the app arrives here,
      // before any widget exists. Stash it; the gate consumes.
      final launch = await _plugin.getNotificationAppLaunchDetails();
      if ((launch?.didNotificationLaunchApp ?? false) &&
          launch?.notificationResponse?.payload == needlePayload) {
        Nav.go('needle');
      }
      final android =
          _plugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await android?.createNotificationChannel(_progressChannel);
      await android?.createNotificationChannel(_doneChannel);
      await android?.requestNotificationsPermission();
      _ready = true;
      ArchLog.i('notify', 'ready');
    } catch (e) {
      ArchLog.w('notify', 'init failed: $e');
    }
  }

  /// Shade tap: jobs rows open the Needle tab immediately, even
  /// mid-download. Unknown payloads are ignored, never crash.
  static void _onTap(NotificationResponse response) {
    try {
      if (response.payload == needlePayload) {
        ArchLog.i('notify', 'tap -> needle');
        Nav.go('needle');
      }
    } catch (e) {
      ArchLog.w('notify', 'tap failed: $e');
    }
  }

  /// Ongoing queue progress. Throttled to one update per second
  /// (or a 5% jump): the runner calls this on every phase tick
  /// and the notifier decides what the shade actually shows.
  /// `headline` overrides the computed title (album pulls name the
  /// album there); `body` is the detail line. `artPath` is a local
  /// file (see JobArt): shown as the row's large icon when present,
  /// text-only otherwise. An album batch shows the album's own art,
  /// not the current track's, so the row stays stable.
  static Future<void> queueProgress({
    required String body,
    required int position,
    required int total,
    required double fraction,
    String? headline,
    String? artPath,
  }) async {
    if (!_ready) return;
    final now = DateTime.now();
    final clamped = fraction.clamp(0.0, 1.0);
    final jumped = (clamped - _lastFraction).abs() >= 0.05;
    if (now.difference(_lastProgress).inMilliseconds < 1000 && !jumped) {
      return;
    }
    _lastProgress = now;
    _lastFraction = clamped;
    try {
      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          _progressChannel.id,
          _progressChannel.name,
          channelDescription: _progressChannel.description,
          ongoing: true,
          onlyAlertOnce: true,
          // Taps route to Needle but must never dismiss the row:
          // re-posts only happen on phase ticks, and indeterminate
          // stretches would leave the shade empty.
          autoCancel: false,
          showProgress: true,
          maxProgress: 100,
          progress: (clamped * 100).round(),
          largeIcon: artPath == null
              ? null
              : FilePathAndroidBitmap(artPath),
        ),
      );
      final label = headline != null && headline.trim().isNotEmpty
          ? headline.trim()
          : (total > 1 ? 'Pulling $position of $total' : 'Pulling');
      await _plugin.show(
        id: queueId,
        title: label,
        body: body,
        notificationDetails: details,
        payload: needlePayload,
      );
    } catch (e) {
      ArchLog.w('notify', 'progress failed: $e');
    }
  }

  /// Queue drained this run: how many landed, how many failed.
  /// Silent when nothing finished (a no-op kick posts nothing).
  static Future<void> queueSummary({
    required int landed,
    required int failed,
  }) async {
    await dismissQueue();
    if (!_ready || (landed == 0 && failed == 0)) return;
    try {
      final body = failed == 0
          ? (landed == 1 ? '1 track landed' : '$landed tracks landed')
          : (landed == 0
              ? (failed == 1
                  ? '1 pull needs attention'
                  : '$failed pulls need attention')
              : '$landed landed, $failed failed');
      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'arch_done',
          'Completed',
          channelDescription: 'Finished pulls and job summaries',
        ),
      );
      await _plugin.show(
        id: 1002,
        title: failed == 0 ? 'Needle done' : 'Needle finished with errors',
        body: body,
        notificationDetails: details,
        payload: needlePayload,
      );
      ArchLog.i('notify', 'summary: $body');
    } catch (e) {
      ArchLog.w('notify', 'summary failed: $e');
    }
  }

  /// Remove the ongoing row (drain end, queue cleared, app exit).
  /// Never throws.
  static Future<void> dismissQueue() async {
    _lastFraction = -1;
    if (!_ready) return;
    try {
      await _plugin.cancel(id: queueId);
    } catch (e) {
      ArchLog.w('notify', 'dismiss failed: $e');
    }
  }
}
