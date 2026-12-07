import 'package:flutter/material.dart';

/// Cross-entry routing: notification taps (jobs shade rows,
/// media notification) land here from handlers that own no
/// WidgetRef, and the shell's route gate applies them with one.
///
/// Two routes: 'needle' flips the shell to the Needle tab
/// immediately (even mid-download); 'player' opens the full
/// player screen (a no-op when it is already open).
/// The request survives until consumed so cold-start taps
/// (app launched by the tap) apply on the first frame.
abstract final class Nav {
  /// Attached to MaterialApp: lets taps resolve without a
  /// context at the call site.
  static final GlobalKey<NavigatorState> key = GlobalKey<NavigatorState>();

  /// Pending route name, or null when nothing is requested.
  /// ValueNotifier (not a provider): writers live outside Riverpod.
  static final ValueNotifier<String?> request = ValueNotifier<String?>(null);

  /// File a route request. Last writer wins; the gate consumes.
  static void go(String route) {
    request.value = route;
  }

  /// Drop a request without applying (unknown names, stale taps).
  static void clear(String route) {
    if (request.value == route) request.value = null;
  }
}
