import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/motion.dart';
import '../../core/theme.dart';
import '../metadata/lyrics_providers.dart';
import '../player/play_guarded.dart';
import '../player/player_providers.dart';
import 'word_lyrics.dart';

/// Our synced-lyrics stage: Apple mechanics in our skin. Lines are
/// parsed with the lyric package's own parser (zero new parsing
/// code); everything the eye sees is ours.
///
/// - Active line: word-timed lines pop each word whack-a-mole
///   style as its time comes; wordless synced lines keep the pink
///   left-to-right pour with its glowing edge. Progress
///   interpolates line timings now; per-word data sharpens the
///   same renderer, never a redesign.
/// - Handoff: rows spring between past/active/future styles; the
///   list eases the active line to center.
/// - Haptic flip: a soft tick as each line turns over (pref-gated,
///   Settings V2 wires the toggle; default on).
/// - Breathing gaps: long instrumental stretches pulse the next
///   line instead of sitting dead.
/// - Duets now: parenthesized backing lines sit smaller and
///   indented beneath the lead. Speaker tags ride the same slot
///   when word-timed data arrives.
/// - Tap any line to seek. Reduced-motion snaps the fill.
class LyricStage extends ConsumerStatefulWidget {
  final String syncedLrc;
  final Duration offset;

  /// Word timings (see word_lyrics.dart). When present and usable the
  /// stage builds its document from them and the sweep renderer
  /// engages; otherwise it parses [syncedLrc] exactly as before.
  final String? wordTimings;

  /// Translated lines, timestamp-aligned with the main text, one
  /// per row (or null to hide). Attached by index when the counts
  /// match the built lines; mismatched sets are dropped, never
  /// misaligned.
  final String? translatedLrc;

  /// Annotated line indexes (see matchAnnotationLines): a small
  /// marker rides under those rows; taps open the annotation
  /// sheet. Null callback = no markers anywhere.
  final Set<int> annotatedLines;
  final void Function(int lineIndex)? onAnnotationTap;

  const LyricStage(
      {super.key,
      required this.syncedLrc,
      required this.offset,
      this.wordTimings,
      this.translatedLrc,
      this.annotatedLines = const {},
      this.onAnnotationTap});

  @override
  ConsumerState<LyricStage> createState() => _LyricStageState();
}

class _LyricStageState extends ConsumerState<LyricStage> {
  late final List<LyricLine> _lines;
  final _scroller = ScrollController();
  final _keys = <int, GlobalKey>{};
  int _active = -1;
  int _lastJump = 0;
  DateTime? _holdUntil;
  // Single-scroll guard: the tick path and the flip timer race to
  // order the same glide. The loser is ignored.
  int _centeredFor = -2;
  DateTime _centeredAt = DateTime.fromMillisecondsSinceEpoch(0);
  // Exact-time flip: position ticks land ~1/sec, which would flip
  // lines up to a second late. A one-shot timer per line fires the
  // handoff on time; the tick path remains as backstop.
  Timer? _flipTimer;
  // Word-pop wakeups: one-shot timer for the next unpopped word of
  // the active line, same idiom. Fires a rebuild so the word's
  // entrance starts on time; phases themselves derive from `pos`,
  // so seeks scrub deterministically with no stored pop state.
  Timer? _wordTimer;

  bool get _parseOk => _lines.isNotEmpty;

  @override
  void initState() {
    super.initState();
    List<LyricLine> lines = const [];
    try {
      lines = documentFromWordTimings(widget.wordTimings)?.lines ??
          LyricDocument.parse(widget.syncedLrc).lines;
    } catch (_) {
      lines = const [];
    }
    // Blank timestamped lines carry no words; dropping them never
    // loses information (gaps are read from timing, not blanks).
    final base = [
      for (final l in lines)
        if (l.text.trim().isNotEmpty) l,
    ];
    // Translations attach by row when the counts match the built
    // lines; fewer/more lines means a different text and the set
    // is dropped, never misaligned.
    final raw = widget.translatedLrc;
    if (raw != null && raw.trim().isNotEmpty) {
      final rows = LineSplitter.split(raw)
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (rows.length == base.length) {
        _lines = [
          for (var i = 0; i < base.length; i++)
            LyricLine(
              start: base[i].start,
              text: base[i].text,
              end: base[i].end,
              translation: _stripLrcStamp(rows[i]).isEmpty
                  ? null
                  : _stripLrcStamp(rows[i]),
              words: base[i].words,
            ),
        ];
      } else {
        _lines = base;
      }
    } else {
      _lines = base;
    }
  }

  /// `[mm:ss.cc]text` -> text. Translation lines carry stamps for
  /// alignment; the stage lays out text only.
  static String _stripLrcStamp(String line) =>
      line.replaceFirst(RegExp(r'^\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]'), '');

  @override
  void dispose() {
    _flipTimer?.cancel();
    _wordTimer?.cancel();
    _scroller.dispose();
    super.dispose();
  }

  Duration _windowEnd(int i) {
    if (i + 1 < _lines.length) return _lines[i + 1].start;
    return _lines[i].start + const Duration(seconds: 8);
  }

  int _indexFor(Duration pos) {
    var active = -1;
    for (var i = 0; i < _lines.length; i++) {
      if (_lines[i].start <= pos) {
        active = i;
      } else {
        break;
      }
    }
    return active;
  }

  void _afterActive(int next) {
    if (next == _active) return;
    // Grouped duet focus: lead <-> backing moves update the
    // highlight but never re-fire the scroll, so call-and-response
    // stays anchored instead of bouncing.
    final prev = _active;
    final grouped =
        next >= 0 &&
        prev >= 0 &&
        (next - prev).abs() == 1 &&
        (_isBacking(_lines[next].text) || _isBacking(_lines[prev].text));
    setState(() => _active = next);
    if (next < 0) return;
    // Phased handoff: scroll leads, the row grows into place, the
    // haptic lands when it arrives. Same events, staged - never the
    // single-frame snap that read as stiff.
    Future.delayed(const Duration(milliseconds: 90), () {
      if (mounted && _active == next && !grouped) _center(next);
    });
    final haptics = ref.read(lyricHapticsProvider);
    if (haptics) {
      Future.delayed(const Duration(milliseconds: 140), () {
        if (mounted && _active == next) HapticFeedback.selectionClick();
      });
    }
  }

  void _center(int index, {bool force = false}) {
    if (!mounted || !_scroller.hasClients) return;
    // Finger holds pause the follow; jumps override.
    if (!force && _holdUntil != null && DateTime.now().isBefore(_holdUntil!)) {
      return;
    }
    // One glide per flip: re-orders inside 1.5s are the same race,
    // not new intent.
    final now = DateTime.now();
    if (!force &&
        _centeredFor == index &&
        now.difference(_centeredAt) < const Duration(milliseconds: 1500)) {
      return;
    }
    _centeredFor = index;
    _centeredAt = now;
    final ctx = _keys[index]?.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.42,
      duration: Motion.reduced(context)
          ? Duration.zero
          : const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_parseOk) return const SizedBox.shrink();
    final tick =
        (ref.watch(positionProvider).value ?? Duration.zero) + widget.offset;
    final playing = ref.watch(playingProvider).value ?? false;
    // Ticks are the truth; the flip timer only wakes the build
    // early so handoffs land on the beat, not on the next tick.
    final pos = tick;
    // Jump requests (toolbar lyrics button) re-center immediately.
    final jump = ref.watch(lyricJumpProvider);
    if (jump != _lastJump) {
      _lastJump = jump;
      _holdUntil = null;
      final current = _active;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (current >= 0) _center(current, force: true);
      });
    }
    final next = _indexFor(pos);
    if (next != _active) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _afterActive(next));
    }
    // Wake for the coming flip so it lands on time, not on tick.
    // Paused pins everything: no flips, no sweeps, no timers.
    _flipTimer?.cancel();
    _wordTimer?.cancel();
    final reduced = Motion.reduced(context);
    if (playing && _active + 1 < _lines.length) {
      final delay = _lines[_active + 1].start - pos;
      if (delay > Duration.zero) {
        _flipTimer = Timer(
          delay > const Duration(seconds: 30)
              ? const Duration(seconds: 30)
              : delay,
          () {
            if (mounted) setState(() {});
          },
        );
      }
    }
    // Next unpopped word of the active line: wake the build so its
    // entrance starts on time. Wordless lines and reduced motion
    // never arm it; phases derive from `pos`, so seeks just work.
    if (playing && !reduced && _active >= 0 && _active < _lines.length) {
      final words = _lines[_active].words;
      if (words != null) {
        for (final w in words) {
          final delay = w.start - pos;
          if (delay > Duration.zero) {
            _wordTimer = Timer(
              delay > const Duration(seconds: 30)
                  ? const Duration(seconds: 30)
                  : delay,
              () {
                if (mounted) setState(() {});
              },
            );
            break;
          }
        }
      }
    }
    // Gap before the next line: breathe instead of sitting dead.
    final upcoming = next + 1 < _lines.length ? next + 1 : -1;
    final gap =
        upcoming >= 0 &&
        _lines[upcoming].start - pos > const Duration(seconds: 10);
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        // Finger drags pause the follow; programmatic glides never do.
        if (n is ScrollStartNotification && n.dragDetails != null) {
          _holdUntil = DateTime.now().add(const Duration(seconds: 5));
        }
        return false;
      },
      child: ListView.builder(
        controller: _scroller,
        padding: const EdgeInsets.fromLTRB(32, 12, 32, 48),
        itemCount: _lines.length,
        itemBuilder: (context, i) {
          _keys.putIfAbsent(i, () => GlobalKey());
          final line = _lines[i];
          final backing = _isBacking(line.text);
          // Annotated rows carry the marker inline at the line's
          // end: tap opens the Genius sheet; the line keeps seek.
          final annotated = widget.annotatedLines.contains(i);
          final onAnn = widget.onAnnotationTap == null
              ? null
              : () => widget.onAnnotationTap!(i);
          // Depth blur: active razor sharp, neighbors graded softer
          // with distance. Static between flips (cached layers), so
          // depth costs nothing per frame.
          final dist = (i - _active).abs();
          final sigma = _active < 0
              ? 0.0
              : dist == 0
              ? 0.0
              : dist == 1
              ? 0.7
              : dist == 2
              ? 1.5
              : 2.5;
          Widget row;
          if (i == _active) {
            final words = line.words;
            if (words != null &&
                words.isNotEmpty &&
                !Motion.reduced(context)) {
              // Whack-a-mole: each word pops as its time comes.
              // Wordless lines keep their renderers below.
              row = _WordLine(
                key: ValueKey('words-$i-${line.start}'),
                words: words,
                pos: pos,
                translation: line.translation,
                animatedTranslation: playing && !Motion.reduced(context),
                backing: backing,
                annotated: annotated,
                onAnnotationTap: onAnn,
                onTap: () => _seek(line.start),
              );
            } else if (words != null && words.isNotEmpty) {
              final end = _windowEnd(i);
              final span = end - line.start;
              // Converging sweep: while playing the fill always lands
              // exactly at 1.0 when the window ends (no chase lag);
              // while paused it holds the frozen progress still.
              final frozen = span.inMilliseconds <= 0
                  ? 1.0
                  : ((pos - line.start).inMilliseconds / span.inMilliseconds)
                        .clamp(0.0, 1.0);
              final target = playing ? 1.0 : frozen;
              final chaseMs = playing
                  ? (end - pos).inMilliseconds.clamp(300, 12000)
                  : 200;
              // Sibling trail is handled by rest rows below.
              row = _SungLine(
                key: ValueKey('sung-$i-${line.start}'),
                text: line.text,
                translation: line.translation,
                animatedTranslation: playing && !Motion.reduced(context),
                target: target,
                chaseMs: chaseMs,
                backing: backing,
                annotated: annotated,
                onAnnotationTap: onAnn,
                onTap: () => _seek(line.start),
              );
            } else {
              // Wordless active: static full pink. The emphasis is
              // real; only the motion waits for word data.
              row = _PinkLine(
                key: ValueKey('pink-$i-${line.start}'),
                text: line.text,
                translation: line.translation,
                animatedTranslation: playing && !Motion.reduced(context),
                backing: backing,
                annotated: annotated,
                onAnnotationTap: onAnn,
                onTap: () => _seek(line.start),
              );
            }
          } else {
            final stagger = (i - _active).clamp(0, 3) * 70;
            row = _RestLine(
              text: line.text,
              translation: line.translation,
              past: i < _active,
              backing: backing,
              breathe: gap && i == upcoming,
              staggerMs: i > _active ? stagger : 0,
              annotated: annotated,
              onAnnotationTap: onAnn,
              onTap: () => _seek(line.start),
            );
          }
          if (sigma > 0) {
            row = ImageFiltered(
              imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
              child: row,
            );
          }
          // AnimatedSize: row boxes glide between states instead of
          // snapping, so the scroll target never jumps mid-flight.
          // Layout moves; painting follows; one continuous motion.
          return KeyedSubtree(
            key: _keys[i]!,
            child: AnimatedSize(
              duration: Motion.reduced(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: row,
            ),
          );
        },
      ),
    );
  }

  bool _isBacking(String text) {
    final t = text.trim();
    return t.length > 2 && t.startsWith('(') && t.endsWith(')');
  }

  void _seek(Duration at) {
    final handler = ref.read(audioHandlerProvider);
    playGuarded(context, () => handler.seek(at));
  }
}

/// Annotation affordance: a small mark riding at the line's end
/// (Wrap tail or inline WidgetSpan). Own tap target (opens the
/// sheet); the line keeps seek. Sized to sit inside the line
/// height so rows never grow gaps.
class _AnnotationMark extends StatelessWidget {
  final VoidCallback onTap;
  const _AnnotationMark({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        margin: const EdgeInsets.only(left: 8),
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
              color: archPink.withValues(alpha: 0.55), width: 1.2),
        ),
        child: const Icon(Icons.info_outline_rounded,
            color: archPink, size: 12),
      ),
    );
  }
}

/// Stacked-glass translation subline: etched depth from offset
/// ghost copies, with a slow light sweep while its line is active
/// and playing. One repeating animation at a time (the active
/// line); everywhere else — and always under reduced motion — it
/// sits static. Never a layout change: same footprint either way.
class _TranslationLine extends StatefulWidget {
  final String text;
  final bool animate;
  const _TranslationLine({required this.text, required this.animate});

  @override
  State<_TranslationLine> createState() => _TranslationLineState();
}

class _TranslationLineState extends State<_TranslationLine>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );
    if (widget.animate) _anim.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_TranslationLine old) {
    super.didUpdateWidget(old);
    if (widget.animate && !_anim.isAnimating) {
      _anim.repeat(reverse: true);
    } else if (!widget.animate && _anim.isAnimating) {
      _anim.stop();
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ghost = TextStyle(
      color: scheme.onSurface.withValues(alpha: 0.22),
      fontSize: 14,
      height: 1.4,
    );
    final main = TextStyle(color: scheme.onSurfaceVariant, fontSize: 14, height: 1.4);
    final plain = Text(widget.text, textAlign: TextAlign.center, style: main);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Transform.translate(
            offset: const Offset(-1, 1),
            child: Text(widget.text, textAlign: TextAlign.center, style: ghost),
          ),
          Transform.translate(
            offset: const Offset(1, -1),
            child: Text(widget.text, textAlign: TextAlign.center, style: ghost),
          ),
          if (widget.animate)
            AnimatedBuilder(
              animation: _anim,
              builder: (context, _) {
                final p = _anim.value;
                final a = (p - 0.25).clamp(0.0, 1.0);
                final c = (p + 0.25).clamp(0.0, 1.0);
                return ShaderMask(
                  blendMode: BlendMode.srcIn,
                  shaderCallback: (bounds) => LinearGradient(
                    colors: [
                      scheme.onSurfaceVariant,
                      Colors.white,
                      scheme.onSurfaceVariant
                    ],
                    stops: [a, p.clamp(0.0, 1.0), c],
                  ).createShader(bounds),
                  child: plain,
                );
              },
            )
          else
            plain,
        ],
      ),
    );
  }
}

/// Static active line: full pink, large, no motion. What every
/// wordless line rests at - the emphasis is honest, only the sweep
/// waits for word timings.
class _PinkLine extends StatelessWidget {
  final String text;
  final String? translation;
  final bool backing;
  final bool animatedTranslation;
  final bool annotated;
  final VoidCallback? onAnnotationTap;
  final VoidCallback onTap;

  const _PinkLine({
    super.key,
    required this.text,
    required this.translation,
    required this.backing,
    this.animatedTranslation = false,
    this.annotated = false,
    this.onAnnotationTap,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          children: [
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: text,
                    style: TextStyle(
                      color: archPink,
                      fontSize: backing ? 17 : 22,
                      fontWeight: FontWeight.w800,
                      height: 1.35,
                    ),
                  ),
                  if (annotated && onAnnotationTap != null)
                    WidgetSpan(
                      alignment: PlaceholderAlignment.middle,
                      child: _AnnotationMark(onTap: onAnnotationTap!),
                    ),
                ],
              ),
              textAlign: TextAlign.center,
            ),
            if (translation != null && translation!.trim().isNotEmpty)
              _TranslationLine(
                text: translation!.trim(),
                animate: animatedTranslation,
              ),
          ],
        ),
      ),
    );
  }
}

/// The sung line: large heavy ink with the pink fill pouring
/// through the sung portion, feathered glowing edge. The tween
/// converges on the window end (60fps, no tick rebuilds); seeks and
/// line changes restart it from zero via the key. A whisper of a
/// landing pop (never past full size) marks each arrival.
class _SungLine extends StatelessWidget {
  final String text;
  final String? translation;
  final bool animatedTranslation;
  final double target;
  final int chaseMs;
  final bool backing;
  final bool annotated;
  final VoidCallback? onAnnotationTap;
  final VoidCallback onTap;

  const _SungLine({
    super.key,
    required this.text,
    required this.translation,
    this.animatedTranslation = false,
    required this.target,
    required this.chaseMs,
    required this.backing,
    this.annotated = false,
    this.onAnnotationTap,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final reduced = Motion.reduced(context);
    final style = TextStyle(
      color: ink,
      fontSize: backing ? 17 : 22,
      fontWeight: FontWeight.w800,
      height: 1.35,
    );
    Widget line(double p) {
      // Feathered pour: solid fill, soft ~14% falloff through glow
      // to ink. Pours; never wipes. The annotation mark rides the
      // line end inside the same pour.
      final edge = p.clamp(0.0, 1.0);
      final tail = (edge - 0.10).clamp(0.0, 1.0);
      final tip = (edge + 0.04).clamp(0.0, 1.0);
      return ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) => LinearGradient(
          colors: const [archPink, archPink, Colors.white, ink, ink],
          stops: [0, tail, edge, tip, 1],
        ).createShader(bounds),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(text: text, style: style),
              if (annotated && onAnnotationTap != null)
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: _AnnotationMark(onTap: onAnnotationTap!),
                ),
            ],
          ),
          textAlign: TextAlign.center,
        ),
      );
    }

    // NOTE: stops stay monotonic in every edge case (0 and 1
    // included); the white stop is the feather's light edge.
    Widget body = GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          children: [
            TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: target),
              duration: reduced
                  ? Duration.zero
                  : Duration(milliseconds: chaseMs),
              curve: Curves.linear,
              builder: (context, p, _) => line(p),
            ),
            if (translation != null && translation!.trim().isNotEmpty)
              _TranslationLine(
                text: translation!.trim(),
                animate: animatedTranslation,
              ),
          ],
        ),
      ),
    );
    if (reduced) return body;
    // Landing pop: a breath past rest, settling back. Felt, not seen.
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.96, end: 1.0),
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutBack,
      builder: (context, s, _) => Transform.scale(scale: s, child: body),
    );
  }
}

/// Whack-a-mole line: word-timed active lines pop each word as
/// its time comes instead of pouring the whole line. Phases derive
/// from `pos` every build (wakeups come from the one-shot word
/// timer), so seeks scrub deterministically with no stored pop
/// state. Unsung words sit dim; popped words land pink and stay.
/// Timer-driven entrances run once per word; landed words are plain
/// text, so completed pops cost nothing per frame.
class _WordLine extends StatelessWidget {
  final List<LyricWord> words;
  final Duration pos;
  final String? translation;
  final bool animatedTranslation;
  final bool backing;
  final bool annotated;
  final VoidCallback? onAnnotationTap;
  final VoidCallback onTap;

  const _WordLine({
    super.key,
    required this.words,
    required this.pos,
    required this.translation,
    this.animatedTranslation = false,
    required this.backing,
    this.annotated = false,
    this.onAnnotationTap,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          children: [
            Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (var i = 0; i < words.length; i++)
                  _PopWord(
                    key: ValueKey('pop-$i-${words[i].start}'),
                    text: words[i].text,
                    ageMs: (pos - words[i].start).inMilliseconds,
                    holdMs: words[i].end == null
                        ? 0
                        : (words[i].end! - words[i].start).inMilliseconds,
                    backing: backing,
                    emphasis: _isEmphasis(words[i].text),
                  ),
                if (annotated && onAnnotationTap != null)
                  _AnnotationMark(onTap: onAnnotationTap!),
              ],
            ),
            if (translation != null && translation!.trim().isNotEmpty)
              _TranslationLine(
                text: translation!.trim(),
                animate: animatedTranslation,
              ),
          ],
        ),
      ),
    );
  }
}

/// One word of the whack-a-mole line. `ageMs` is the word's age
/// at build time: negative sleeps dim, the first [popMs] bounce in,
/// older words rest landed (glowing while a long hold sustains).
/// Fresh mounts of already-old words skip every entrance (seeks
/// never replay anything). Backing words sway instead of popping;
/// ALL-CAPS and exclaimed words pop bigger.
class _PopWord extends StatelessWidget {
  final String text;
  final int ageMs;
  final int holdMs;
  final bool backing;
  final bool emphasis;

  /// Entrance length. Elastic overshoot reads as bounce; always
  /// resolves inside a typical word window.
  static const popMs = 450;

  /// Holds at least this long earn the sustain glow, which lasts
  /// for the hold.
  static const holdThresholdMs = 1000;

  const _PopWord({
    super.key,
    required this.text,
    required this.ageMs,
    required this.holdMs,
    required this.backing,
    required this.emphasis,
  });

  TextStyle _style(Color color, double size) => TextStyle(
        color: color,
        fontSize: backing ? 17 : size,
        fontWeight: FontWeight.w800,
        height: 1.35,
      );

  @override
  Widget build(BuildContext context) {
    // Unsung: dim, waiting.
    if (ageMs < 0) {
      return Text(text,
          style: _style(
              Theme.of(context)
                  .colorScheme
                  .onSurfaceVariant
                  .withValues(alpha: 0.55),
              22));
    }
    final holding = holdMs >= holdThresholdMs && ageMs < holdMs;
    // Landed word base: pink with a soft drop shadow so type reads
    // raised, never crayoned. Hold glow layers on top.
    Widget landed([List<Shadow>? extra]) {
      return Text(
        text,
        style: _style(archPink, 22).copyWith(
          shadows: [
            const Shadow(
                color: Colors.black38, blurRadius: 6, offset: Offset(0, 2)),
            ...?extra,
          ],
        ),
      );
    }

    // Backing chants sway in from the side instead of popping.
    if (backing) {
      if (ageMs >= popMs) return landed();
      return TweenAnimationBuilder<double>(
        key: const ValueKey('sway'),
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOutCubic,
        builder: (context, p, child) => Opacity(
          opacity: p,
          child: Transform.translate(
            offset: Offset(14 * (1 - p), 0),
            child: child,
          ),
        ),
        child: landed(),
      );
    }
    // Whack-a-mole pop; emphasis words rise higher, overshoot more.
    if (ageMs < popMs) {
      final rise = emphasis ? 18.0 : 12.0;
      final base = emphasis ? 0.35 : 0.5;
      return TweenAnimationBuilder<double>(
        key: const ValueKey('pop'),
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: popMs),
        curve: Curves.elasticOut,
        builder: (context, p, child) => Transform.translate(
          offset: Offset(0, rise * (1 - p)),
          child: Transform.scale(scale: base + (1 - base) * p, child: child),
        ),
        child: landed(),
      );
    }
    // Held notes glow, fading in and out across the hold. The
    // word itself stays planted; only the light moves. One tween
    // per hold (one active at a time); after it the word rests
    // plain and static.
    if (holding) {
      return TweenAnimationBuilder<double>(
        key: const ValueKey('hold'),
        tween: Tween(begin: 0, end: 1),
        duration: Duration(milliseconds: holdMs),
        curve: Curves.linear,
        builder: (context, p, child) {
          final fadeIn = (p / 0.15).clamp(0.0, 1.0);
          final fadeOut = ((1 - p) / 0.25).clamp(0.0, 1.0);
          final glow = fadeIn < fadeOut ? fadeIn : fadeOut;
          return Text(
            text,
            style: _style(archPink, 22).copyWith(
              shadows: [
                const Shadow(
                    color: Colors.black38,
                    blurRadius: 6,
                    offset: Offset(0, 2)),
                Shadow(
                  color: archPink.withValues(alpha: 0.9 * glow),
                  blurRadius: 4 + 10 * glow,
                ),
              ],
            ),
          );
        },
      );
    }
    return landed();
  }
}

/// ALL-CAPS (2+ letters) or exclaimed words hit harder.
bool _isEmphasis(String text) {
  final t = text.trim();
  if (t.length < 2) return false;
  if (t.endsWith('!')) return true;
  final letters = t.replaceAll(RegExp(r'[^A-Za-z]'), '');
  return letters.length >= 2 && letters == letters.toUpperCase();
}

/// Every other line: past sinks, future waits. Style changes ride
/// AnimatedDefaultTextStyle; rows below the focus trail with a
/// capped stagger so the list settles like liquid instead of
/// flipping in lockstep.
class _RestLine extends StatefulWidget {
  final String text;
  final String? translation;
  final bool past;
  final bool backing;
  final bool breathe;
  final int staggerMs;
  final bool annotated;
  final VoidCallback? onAnnotationTap;
  final VoidCallback onTap;

  const _RestLine({
    required this.text,
    required this.translation,
    required this.past,
    required this.backing,
    required this.breathe,
    required this.staggerMs,
    this.annotated = false,
    this.onAnnotationTap,
    required this.onTap,
  });

  @override
  State<_RestLine> createState() => _RestLineState();
}

class _RestLineState extends State<_RestLine> {
  TextStyle? _shown;
  Timer? _timer;

  TextStyle _target() => TextStyle(
    color: widget.past ? inkDim : ink.withValues(alpha: 0.75),
    fontSize: widget.backing ? 13 : 16,
    fontWeight: widget.past ? FontWeight.w600 : FontWeight.w500,
    height: 1.5,
  );

  void _apply(TextStyle style, {int delayMs = 0}) {
    _timer?.cancel();
    if (delayMs <= 0) {
      setState(() => _shown = style);
      return;
    }
    _timer = Timer(Duration(milliseconds: delayMs), () {
      if (mounted) setState(() => _shown = style);
    });
  }

  @override
  void initState() {
    super.initState();
    _shown = _target();
  }

  @override
  void didUpdateWidget(_RestLine old) {
    super.didUpdateWidget(old);
    final reduced = Motion.reduced(context);
    final target = _target();
    final changed =
        old.past != widget.past ||
        old.backing != widget.backing ||
        old.text != widget.text;
    if (changed) {
      _apply(
        target,
        delayMs: reduced || widget.staggerMs <= 0 ? 0 : widget.staggerMs,
      );
    } else {
      // Unrelated rebuild (ticks): hold the shown style, never
      // restart the transition.
      _timer?.cancel();
      _shown = target;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = Motion.reduced(context);
    final style = _shown ?? _target();
    Widget body = GestureDetector(
      onTap: widget.onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(
          vertical: 7,
          horizontal: widget.backing ? 24 : 0,
        ),
        child: Column(
          children: [
            AnimatedDefaultTextStyle(
              duration: reduced
                  ? Duration.zero
                  : const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
              style: style,
              textAlign: TextAlign.center,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: widget.text),
                    if (widget.annotated && widget.onAnnotationTap != null)
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child:
                            _AnnotationMark(onTap: widget.onAnnotationTap!),
                      ),
                  ],
                ),
              ),
            ),
            if (widget.translation != null &&
                widget.translation!.trim().isNotEmpty)
              _TranslationLine(
                text: widget.translation!.trim(),
                animate: false,
              ),
          ],
        ),
      ),
    );
    if (widget.breathe && !reduced) return _Breathe(child: body);
    return body;
  }
}

/// Slow pulse for the next line across long gaps. Self-contained:
/// lives and dies with its row.
class _Breathe extends StatefulWidget {
  final Widget child;
  const _Breathe({required this.child});

  @override
  State<_Breathe> createState() => _BreatheState();
}

class _BreatheState extends State<_Breathe>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _anim,
      builder: (context, _) =>
          Opacity(opacity: 0.45 + 0.3 * _anim.value, child: widget.child),
    );
  }
}
