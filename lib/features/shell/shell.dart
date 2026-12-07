import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_easy/liquid_glass_easy.dart';

import '../../core/glass.dart';
import '../../core/log.dart';
import '../../core/models.dart';
import '../../core/nav.dart';
import '../home/home_screen.dart';
import '../jobs/art_cache.dart';
import '../library/library_providers.dart';
import '../library/library_screen.dart';
import '../library/song_select.dart' show selectionActiveProvider;
import '../metadata/metadata_providers.dart';
import '../needle/needle_hub.dart';
import '../needle/queue_runner.dart';
import '../needle/queue_store.dart';
import '../player/play_guarded.dart' show openPlayer;
import '../search/search_page.dart';
import '../player/player_providers.dart';
import '../player/player_screen.dart';
import 'dock.dart';
import 'update_gate.dart';

/// App shell: destination content + the shared dock. Scroll intent is
/// reported up for the pill collapse driver.
class Shell extends ConsumerWidget {
  const Shell({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dest = ref.watch(destinationProvider);
    final playerOpen = ref.watch(playerOpenProvider);
    ArchLog.i('nav', 'shell build dest=$dest playerOpen=$playerOpen');
    // One hook: every newly current song counts as listened, wherever the
    // tap happened. Feeds Listen Again + taste shelves. Musical info
    // (BPM/key) resolves alongside for the automix lane — log only,
    // the ordering engine consumes it later.
    ref.listen(currentSongProvider, (prev, next) {
      final song = next.value;
      if (song == null || song.id == prev?.value?.id) return;
      ref.read(historyStoreProvider).recordPlay(song.id);
      ref.invalidate(listenAgainProvider);
      _logMusical(ref, song);
    });
    // Screen stays awake while the player is open, sleeps with it.
    ref.listen(playerOpenProvider, (_, open) {
      setKeepAwake(open);
    });
    // Keep the art cache job alive from launch: portraits warm in the
    // background so an artist page never waits on a face. Reading the
    // notifier only instantiates it (its own library listener starts
    // the pass); no screen needs to be open.
    ref.read(artCacheProvider);
    _resumeRestoredQueue(ref);
    return Scaffold(
      body: DockScrollReporter(
        child: Stack(
          fit: StackFit.expand,
          children: [
            switch (dest) {
              Destination.home => const HomeScreen(
                key: ValueKey('dest-home'),
              ),
              Destination.library => const LibraryScreen(
                key: ValueKey('dest-library'),
              ),
              Destination.search => const SearchPage(
                key: ValueKey('dest-search'),
              ),
              Destination.needle => const NeedleHubPage(
                key: ValueKey('dest-needle'),
              ),
            },
            // Select mode owns the bottom edge: the docked sheet
            // replaces the pill, the mini player sits behind it.
            if (!ref.watch(selectionActiveProvider))
              const NowPlayingDock(),
            // Overlay only when no pushed player route exists: both
            // mounting PlayerScreen doubles live controllers and trips
            // element asserts on push/pop.
            if (playerOpen && !ref.watch(playerRouteOpenProvider))
              const PlayerScreen(),
            const _GlassWarmer(),
            const UpdateGate(),
            const _RouteGate(),
          ],
        ),
      ),
    );
  }
}

/// Resume pulls that the last session left half-done.
///
/// The queue survives a restart, but nothing used to kick the drain
/// again: restored rows sat as "Queued" until the user happened to
/// start another pull. One-shot per launch, and it waits for the
/// persisted queue to be read, because a kick that ran first would
/// see an empty queue and stop.
bool _queueResumeTried = false;

void _resumeRestoredQueue(WidgetRef ref) {
  if (_queueResumeTried) return;
  _queueResumeTried = true;
  final container = ProviderScope.containerOf(ref.context, listen: false);
  final queue = container.read(downloadQueueProvider.notifier);
  queue.restored.then((_) {
    final pending = container
        .read(downloadQueueProvider)
        .any((j) => j.state == QueueState.queued);
    if (!pending) return;
    ArchLog.i('queue', 'resuming restored pulls');
    runQueue(container);
  });
}

/// Automix lane probe: cache-only BPM/key verdict for the new
/// current song. Never the full resolver: that runs network + a
/// full-file DSP decode on the tapped file at the exact moment
/// ExoPlayer prepares it, and a 9s first-play stall traced to
/// that contention. Ahead-of-needle warming (automix) and the
/// song page still use the full lane on their own paths.
Future<void> _logMusical(WidgetRef ref, Song song) async {
  try {
    final info = ref.read(metadataServiceProvider).musicalInfoCached(
      title: song.title,
      artist: song.artist,
      path: song.path,
    );
    if (info == null || info.isEmpty) {
      ArchLog.i('musical', 'unknown ${song.artist} - ${song.title}');
    } else {
      ArchLog.i(
        'musical',
        '${info.source} ${song.artist} - ${song.title} '
        'bpm=${info.bpm?.toStringAsFixed(1)} key=${info.keyOf} open=${info.openKey}',
      );
    }
  } catch (_) {}
}

/// Cross-entry route gate (notification taps): jobs taps flip the
/// shell to the Needle tab immediately, even mid-download; media
/// taps open the full player screen (openPlayer collapses doubles,
/// and the shell-overlay path makes a second copy impossible).
/// Invisible, builds nothing. The pending request survives until
/// consumed, so cold-start taps apply on the first frame.
class _RouteGate extends ConsumerStatefulWidget {
  const _RouteGate();

  @override
  ConsumerState<_RouteGate> createState() => _RouteGateState();
}

class _RouteGateState extends ConsumerState<_RouteGate> {
  StreamSubscription<bool>? _mediaTap;

  @override
  void initState() {
    super.initState();
    Nav.request.addListener(_apply);
    _mediaTap = AudioService.notificationClicked.listen((clicked) {
      if (clicked) Nav.go('player');
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _apply());
  }

  void _apply() {
    final route = Nav.request.value;
    if (route == null || !mounted) return;
    if (route == 'needle') {
      Nav.clear('needle');
      ref.read(destinationProvider.notifier).state = Destination.needle;
      ArchLog.i('nav', 'route -> needle (notification)');
    } else if (route == 'player') {
      Nav.clear('player');
      openPlayer(ref, context);
      ArchLog.i('nav', 'route -> player (notification)');
    } else {
      Nav.clear(route);
    }
  }

  @override
  void dispose() {
    Nav.request.removeListener(_apply);
    unawaited(_mediaTap?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// One-time shader warmup: paints the menu + sheet + dock lens recipes
/// offscreen once at startup so the first real menu/sheet open or pill
/// split doesn't stall compiling Impeller programs. Removed right
/// after; reduced-motion still cuts all travel.
class _GlassWarmer extends StatefulWidget {
  const _GlassWarmer();

  @override
  State<_GlassWarmer> createState() => _GlassWarmerState();
}

class _GlassWarmerState extends State<_GlassWarmer> {
  bool _warm = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(milliseconds: 800), () {
        if (mounted) setState(() => _warm = false);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_warm) return const SizedBox.shrink();
    // On-screen (2px, near-invisible) so Impeller actually
    // compiles the programs; offscreen layers get culled and
    // would warm nothing. Under everything, gone in <1s.
    return const Positioned(
      left: 0,
      top: 0,
      child: IgnorePointer(
        child: Opacity(
          opacity: 0.01,
          child: _WarmLenses(),
        ),
      ),
    );
  }
}

class _WarmLenses extends StatelessWidget {
  const _WarmLenses();

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        LiquidGlassLens(
          style: ArchGlass.menuMorphed(1),
          child: const SizedBox(width: 2, height: 2),
        ),
        LiquidGlassLens(
          style: ArchGlass.sheet(),
          child: const SizedBox(width: 2, height: 2),
        ),
        // Dock recipes (full pill + minis are capsule, lobes circle):
        // without these the first split shows plain lenses for ~200ms
        // while Impeller compiles the programs.
        LiquidGlassLens(
          style: ArchGlass.capsule(),
          child: const SizedBox(width: 2, height: 2),
        ),
        LiquidGlassLens(
          style: ArchGlass.circle(),
          child: const SizedBox(width: 2, height: 2),
        ),
        // The metaball shader itself: without this the first pill
        // split shows plain lenses for ~200ms while it compiles.
        LiquidGlassBlender(
          smoothness: 36,
          style: ArchGlass.capsule(),
          child: Stack(
            children: [
              Positioned(
                left: 0,
                top: 0,
                child: SizedBox(
                  width: 2,
                  height: 2,
                  child: LiquidGlassLens(),
                ),
              ),
              Positioned(
                left: 4,
                top: 0,
                child: SizedBox(
                  width: 2,
                  height: 2,
                  child: LiquidGlassLens(),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
