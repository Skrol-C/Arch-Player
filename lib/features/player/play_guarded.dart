import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/log.dart';
import 'player_providers.dart';
import 'player_screen.dart';

/// Every play tap funnels here: failures become a snackbar, never a
/// wedged player or a red screen. playSong throws by design (timeouts).
Future<void> playGuarded(
  BuildContext context,
  Future<void> Function() play,
) async {
  try {
    await play();
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not play this track')),
      );
    }
  }
}

/// One open path for every surface (mini bars, pills, search hits,
/// guarded plays). The player overlay lives in the shell stack,
/// which pushed pages cover — so above the shell the player goes
/// out as a fullscreen route instead of opening invisibly
/// underneath (the old bug: docks hid, no player appeared).
/// Fire-and-forget by design: callers never await the player's
/// lifetime. Mounted routes collapse into one.
///
/// Double-push guard reads the MOUNTED route count, not a latched
/// bool: a push that throws (or a pop whose .then never lands) used
/// to wedge a static flag true forever, arming the overlay invisibly
/// under pushed pages (audio with no player until backs revealed
/// it). Mounts never lie.
int _playerRoutes = 0;

/// The mounted player route, if any. Lets a preview tap surface
/// the existing player instead of stacking a second copy.
ModalRoute<dynamic>? _playerRoute;

void openPlayer(WidgetRef ref, BuildContext context) {
  if (!ref.read(playerOpenProvider)) {
    ref.read(playerOpenProvider.notifier).state = true;
  }
  final route = ModalRoute.of(context);
  if (route == null || route.isFirst) {
    // Overlay path: no pushed player route is involved, so a stale
    // route flag would hide the overlay AND the dock with no player
    // anywhere (the stuck-pill state). Heal it here, loudly.
    if (ref.read(playerRouteOpenProvider)) {
      ArchLog.i('player', 'openPlayer: stale route flag cleared');
      ref.read(playerRouteOpenProvider.notifier).state = false;
    }
    ArchLog.i('player',
        'openPlayer overlay path (route=${route == null ? 'null' : 'first'})');
    return;
  }
  if (_playerRoutes > 0) {
    ArchLog.i('player', 'openPlayer early return (route mounted)');
    _surfacePlayer(context);
    return;
  }
  if (!context.mounted) return;
  ArchLog.i('player', 'openPlayer push path');
  ref.read(playerRouteOpenProvider.notifier).state = true;
  unawaited(
    Navigator.of(context)
        .push<bool>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => const _PlayerRouteMarker(),
          ),
        )
        .then((_) {
      // The route may outlive the widget that opened it (dispose
      // during playback): ref reads then throw. Guard, don't crash.
      try {
        ref.read(playerRouteOpenProvider.notifier).state = false;
        ref.read(playerOpenProvider.notifier).state = false;
      } catch (_) {}
    }),
  );
}

/// Marks the pushed player route: mounts count, pops uncount.
/// The guard above reads this, never a latched flag.
class _PlayerRouteMarker extends StatefulWidget {
  const _PlayerRouteMarker();

  @override
  State<_PlayerRouteMarker> createState() => _PlayerRouteMarkerState();
}

class _PlayerRouteMarkerState extends State<_PlayerRouteMarker> {
  bool _counted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_counted) {
      _counted = true;
      _playerRoutes++;
      _playerRoute = ModalRoute.of(context);
    }
  }

  @override
  void dispose() {
    _playerRoutes--;
    _playerRoute = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const PlayerScreen();
}

/// Bring the mounted player route to the front: pop everything
/// above it (artist pages pushed from inside the player), stop at
/// the shell if it is somehow gone. A preview tap always answers
/// with the player visible, never audio behind a buried route.
void _surfacePlayer(BuildContext context) {
  final pr = _playerRoute;
  if (pr == null) return;
  try {
    Navigator.of(context).popUntil((r) => r == pr || r.isFirst);
    ArchLog.i('player', 'openPlayer surfaced mounted route');
  } catch (e) {
    ArchLog.w('player', 'surface failed: $e');
  }
}

/// Crash-card escape: clears both flags when a route push/pop dies
/// mid-flight and leaves the dock hidden with no player on top.
/// The mounted-route count maintains itself via dispose.
void resetPlayerFlags(WidgetRef ref) {
  ref.read(playerRouteOpenProvider.notifier).state = false;
  ref.read(playerOpenProvider.notifier).state = false;
}

/// One close path: flag off everywhere, pop only when the player is
/// out as a route. The shell overlay IS the first route, so it
/// needs no pop — popping there would kill the app.
void closePlayer(WidgetRef ref, BuildContext context) {
  // Eager clear: the push-.then clears these on pop, but a pop that
  // never completes its future would wedge the dock hidden. Clearing
  // up front keeps every close self-healing; the .then repeats it.
  // The mounted count drops in the marker's dispose on pop.
  ref.read(playerOpenProvider.notifier).state = false;
  ref.read(playerRouteOpenProvider.notifier).state = false;
  final route = ModalRoute.of(context);
  if (route != null && !route.isFirst) {
    Navigator.of(context).pop();
  }
}

/// The single play entry for the whole app: the player screen opens
/// FIRST so every tap answers instantly, and the (possibly slow) queue
/// swap resolves behind it. Never await play before opening - a tap
/// that answers seconds later reads as broken.
Future<void> playAndOpen(
  WidgetRef ref,
  BuildContext context,
  Future<void> Function() play,
) async {
  openPlayer(ref, context);
  unawaited(_ensureNotification(context));
  await playGuarded(context, play);
}

bool _notifChecked = false;

/// Once per session: if notifications are denied, playback controls
/// can never appear - say so with a way out, not silence.
Future<void> _ensureNotification(BuildContext context) async {
  if (_notifChecked) return;
  _notifChecked = true;
  try {
    final s = await Permission.notification.status;
    if (!s.isGranted && context.mounted) {
      ArchLog.w(
        'player',
        'notification permission denied - controls cannot post',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Allow notifications for playback controls'),
          action: SnackBarAction(
            label: 'Settings',
            onPressed: () => openAppSettings(),
          ),
        ),
      );
    }
  } catch (_) {}
}
