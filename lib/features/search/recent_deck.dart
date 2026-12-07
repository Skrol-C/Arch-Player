import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import 'recent_searches.dart';

/// Recent searches as a deck of cards.
///
/// Each card wears what the search was: album, song, artist, playlist
/// or a plain query, using the top hit's own picture when the search
/// found one. Swipe right runs it again, swipe left forgets it, tap
/// runs it.
///
/// The motion is the point: the card tracks the finger one-to-one with
/// a lean proportional to the distance, lets go with the flick's own
/// speed, and either flies out turning and fading or springs back. A
/// thumb drag under the threshold that still moves fast commits too —
/// that is what a flick is.
class RecentDeck extends ConsumerStatefulWidget {
  final void Function(RecentSearch entry) onRun;
  const RecentDeck({super.key, required this.onRun});

  @override
  ConsumerState<RecentDeck> createState() => _RecentDeckState();
}

class _RecentDeckState extends ConsumerState<RecentDeck>
    with SingleTickerProviderStateMixin {
  static const _threshold = 88.0;
  static const _maxDrag = 150.0;
  static const _flyDistance = 520.0;
  static const _flickSpeed = 700.0;

  late final AnimationController _ctrl;
  Animation<double> _run = const AlwaysStoppedAnimation(0);

  /// Live horizontal offset of the top card. Drag writes it; the
  /// controller drives it back or off-screen.
  double _dx = 0;

  /// True while a commit is animating, so the drag handler ignores
  /// touches and the deck does not accept a second gesture.
  bool _committing = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
    )
      ..addListener(() => setState(() => _dx = _run.value))
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) _landed();
      });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _to(double end, Curve curve, {required bool commit}) {
    _run = Tween<double>(begin: _dx, end: end).animate(
      CurvedAnimation(parent: _ctrl, curve: curve),
    );
    _committing = commit;
    _ctrl.forward(from: 0);
  }

  /// The card finished travelling.
  ///
  /// Detach the tween *before* resetting the controller: resetting with
  /// the old tween still attached fires the listener at t=0, which
  /// writes the tween's begin value back into [_dx] — that is exactly
  /// what left a card sitting off-centre after a small swipe. A
  /// constant-zero animation makes the reset write zero.
  void _landed() {
    final decided = _dx;
    final commit = _committing;
    _run = const AlwaysStoppedAnimation(0);
    _ctrl.reset();
    if (mounted) {
      setState(() {
        _dx = 0;
        _committing = false;
      });
    }
    if (!commit) return;
    final top = ref.read(recentSearchesProvider).firstOrNull;
    if (top == null) return;
    if (decided > 0) {
      widget.onRun(top);
    } else {
      ref.read(recentSearchesProvider.notifier).remove(top.query);
    }
  }

  void _settle(double velocity) {
    if (_committing) return;
    final going = _dx.abs() > _threshold || velocity.abs() > _flickSpeed;
    if (!going) {
      // Under the line and slow: spring back, with a small overshoot so
      // it reads as a deck and not a slider.
      _to(0, Curves.easeOutBack, commit: false);
      return;
    }
    // A fast flick decides by its direction even if the card barely moved.
    final right = _dx.abs() > 4 ? _dx > 0 : velocity > 0;
    _to(right ? _flyDistance : -_flyDistance, Curves.easeOut, commit: true);
  }

  static String _typeWord(String filter) => switch (filter) {
        'songs' => 'Song',
        'artists' => 'Artist',
        'albums' => 'Album',
        'playlists' => 'Playlist',
        _ => 'Query',
      };

  static IconData _mark(String filter) => switch (filter) {
        'songs' => Icons.music_note_rounded,
        'artists' => Icons.person_rounded,
        'albums' => Icons.grid_view_rounded,
        'playlists' => Icons.subject_rounded,
        _ => Icons.search_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final recent = ref.watch(recentSearchesProvider);
    if (recent.isEmpty) return _empty(context);

    final top = recent.first;
    final behind = recent.skip(1).take(2).toList();
    final earlier = recent.skip(3).toList();
    final scheme = Theme.of(context).colorScheme;
    final reduce = Motion.reduced(context);

    // How far through the swipe we are, 0..1: drives the peeks, the
    // lean and the fade together so they can never disagree.
    final progress = (_dx.abs() / _threshold).clamp(0.0, 1.0);
    final lean = reduce ? 0.0 : _dx / 900;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 246,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // What the swipe will do, in the space the card vacates.
              Positioned(
                left: 4,
                top: 78,
                child: Opacity(
                  opacity: _dx > 8 ? progress : 0,
                  child: _peek(
                    Icons.search_rounded,
                    'Search again',
                    archPinkDim,
                    const Color(0xFFFFF0F1),
                  ),
                ),
              ),
              Positioned(
                right: 4,
                top: 78,
                child: Opacity(
                  opacity: _dx < -8 ? progress : 0,
                  child: _peek(
                    Icons.close_rounded,
                    'Forget',
                    scheme.onSurface,
                    scheme.surfaceContainerHighest,
                  ),
                ),
              ),
              // The cards underneath rise as the top one leaves, so the
              // deck reads as a stack instead of a slideshow.
              for (var i = behind.length - 1; i >= 0; i--)
                Positioned(
                  left: 6 + 12.0 + i * 6,
                  right: 6 + 12.0 + i * 6,
                  top: (24.0 + i * 24 - progress * (12 + i * 6))
                      .clamp(0.0, 96.0),
                  child: Transform.rotate(
                    angle: (i == 0 ? -0.04 : 0.05) * (1 - progress * 0.6),
                    child: _card(behind[i], top: false),
                  ),
                ),
              Positioned(
                left: 6,
                right: 6,
                top: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _committing ? null : () => widget.onRun(top),
                  onHorizontalDragStart: (_) {
                    // Grabbing a card that is still springing back: take
                    // over from where it is instead of fighting the curve.
                    if (_ctrl.isAnimating && !_committing) _ctrl.stop();
                  },
                  onHorizontalDragUpdate: _committing
                      ? null
                      : (d) => setState(() {
                            _dx = (_dx + d.delta.dx)
                                .clamp(-_maxDrag, _maxDrag);
                          }),
                  onHorizontalDragEnd: (d) =>
                      _settle(d.velocity.pixelsPerSecond.dx),
                  onHorizontalDragCancel: () {
                    if (!_committing) _to(0, Curves.easeOutBack, commit: false);
                  },
                  child: Transform.translate(
                    offset: Offset(_dx, 0),
                    child: Transform.rotate(
                      angle: lean,
                      child: Opacity(
                        // Fades only once the card is past the line, so
                        // a spring-back never dims the card.
                        opacity: (1 -
                                ((_dx.abs() - _threshold) /
                                        (_flyDistance - _threshold))
                                    .clamp(0.0, 1.0) *
                                    0.9)
                            .clamp(0.0, 1.0),
                        child: _card(top, top: true),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        Row(
          children: [
            Expanded(
              child: Text(
                '${recent.length} saved · newest first',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () =>
                  ref.read(recentSearchesProvider.notifier).clear(),
              child: const Text(
                'Clear',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: archPinkDim,
                ),
              ),
            ),
          ],
        ),
        if (earlier.isNotEmpty) ...[
          Divider(height: 1, color: scheme.onSurface.withValues(alpha: 0.08)),
          const SizedBox(height: 8),
          Text(
            'EARLIER',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.9,
              color: scheme.onSurfaceVariant,
            ),
          ),
          for (final e in earlier) _row(e, scheme),
        ],
      ],
    );
  }

  Widget _peek(IconData icon, String label, Color ink, Color bg) {
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          child: Icon(icon, size: 16, color: ink),
        ),
        const SizedBox(width: 8),
        Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
      ],
    );
  }

  Widget _card(RecentSearch e, {required bool top}) {
    final scheme = Theme.of(context).colorScheme;
    final hasArt = e.art.isNotEmpty;
    final fg = hasArt ? Colors.white : scheme.onSurface;
    final dim =
        hasArt ? Colors.white.withValues(alpha: 0.82) : scheme.onSurfaceVariant;

    final body = Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: hasArt
                      ? Colors.white.withValues(alpha: 0.18)
                      : scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(_mark(e.filter), size: 15, color: fg),
              ),
              const SizedBox(width: 9),
              Text(
                _typeWord(e.filter).toUpperCase(),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1,
                  color: dim,
                ),
              ),
              const Spacer(),
              Text(
                e.age.toUpperCase(),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.6,
                  color: dim,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            e.query,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: 'ArchSerif',
              fontSize: 24,
              fontWeight: FontWeight.w700,
              height: 1.14,
              letterSpacing: -0.4,
              color: fg,
            ),
          ),
          if (e.note.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              e.note,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: dim),
            ),
          ],
        ],
      ),
    );

    return Container(
      height: 168,
      decoration: BoxDecoration(
        color: hasArt ? Colors.black : scheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: scheme.onSurface.withValues(alpha: 0.10)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: top ? 0.18 : 0.10),
            blurRadius: top ? 28 : 18,
            offset: Offset(0, top ? 14 : 8),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (hasArt)
            CachedNetworkImage(
              imageUrl: e.art,
              fit: BoxFit.cover,
              memCacheWidth: 780,
              errorWidget: (_, _, _) => const SizedBox.shrink(),
            ),
          if (hasArt)
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x66000000),
                    Color(0x14000000),
                    Color(0x99000000),
                    Color(0xE6000000),
                  ],
                  stops: [0, 0.34, 0.68, 1],
                ),
              ),
            ),
          body,
          Positioned(
            left: 0,
            right: 0,
            bottom: 10,
            child: Center(
              child: Text(
                '← forget · search again →',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.5,
                  color: hasArt
                      ? Colors.white.withValues(alpha: 0.7)
                      : scheme.onSurfaceVariant.withValues(alpha: 0.75),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(RecentSearch e, ColorScheme scheme) {
    return InkWell(
      onTap: () => widget.onRun(e),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
        child: Row(
          children: [
            Icon(_mark(e.filter), size: 15, color: scheme.onSurfaceVariant),
            const SizedBox(width: 11),
            Expanded(
              child: Text(
                e.query,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: 'ArchSerif',
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            ),
            Text(
              e.age,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _empty(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 22),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.onSurface.withValues(alpha: 0.10)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Nothing recent yet',
            style: TextStyle(
              fontFamily: 'ArchSerif',
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'The searches you run land here, newest first, so the next '
            'one is a single swipe.',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.5,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
