import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models.dart';
import '../../core/theme.dart';
import '../annotations/annotation_sheet.dart';
import '../annotations/annotations_providers.dart';
import '../annotations/genius_service.dart';
import '../metadata/lyrics_providers.dart';
import '../player/player_providers.dart';
import 'lyric_stage.dart';
import 'word_lyrics.dart';

/// Inline lyrics filling the player below the transport. Synced
/// lines render on our own stage (sweep fill, handoff motion,
/// haptic flips); untimed tags render as prose; nothing found
/// renders an honest empty - never a hole.
class LyricsSlot extends ConsumerStatefulWidget {
  const LyricsSlot({super.key});

  /// Snap back to the live line (e.g. the toolbar lyrics button).
  /// Bumps the jump nonce; the stage re-centers on change.
  static void jumpToActive(WidgetRef ref) {
    ref.read(lyricJumpProvider.notifier).state++;
  }

  @override
  ConsumerState<LyricsSlot> createState() => _LyricsSlotState();
}

class _LyricsSlotState extends ConsumerState<LyricsSlot> {
  @override
  Widget build(BuildContext context) {
    final song = ref.watch(currentSongProvider).value;
    if (song == null) return const SizedBox.shrink();
    final docAsync = ref.watch(lyricsDocProvider(song.id));
    final showTranslation = _showTranslation(ref, docAsync.value);
    return docAsync.when(
      loading: () =>
          const Center(child: CircularProgressIndicator(color: archPink)),
      error: (_, _) => _note(context, 'Lyrics unavailable right now.'),
      data: (doc) {
        if (doc.instrumental && !doc.hasSynced && !doc.hasPlain) {
          return _note(context, 'Instrumental - no words to show.');
        }
        if (doc.hasSynced) {
          return Column(
            children: [
              Expanded(
                child: LyricStage(
                  key: ValueKey('stage-${song.id}-t$showTranslation'),
                  syncedLrc: doc.syncedLrc!,
                  offset: Duration.zero,
                  wordTimings: doc.wordTimings,
                  translatedLrc:
                      showTranslation ? doc.translatedLrc : null,
                  annotatedLines: _annotatedLines(ref, song, doc),
                  onAnnotationTap: (i) =>
                      _openAnnotation(context, ref, song, doc, i),
                ),
              ),
              _sourceLine(doc),
            ],
          );
        }
        if (doc.hasPlain) {
          return Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(32, 12, 32, 24),
                  child: Text(
                    doc.plain!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: ink,
                      fontSize: 16,
                      height: 1.8,
                    ),
                  ),
                ),
              ),
              _sourceLine(doc),
            ],
          );
        }
        return _note(context, 'No lyrics for this track yet.');
      },
    );
  }

  /// Translation visibility: per the display setting, defaulting
  /// to showing when the translation targets the device language
  /// (translations exist to be read: a matching target language
  /// means it's meant for you) or carries no language tag.
  bool _showTranslation(WidgetRef ref, LyricDoc? doc) {
    if (doc == null || !doc.hasTranslation) return false;
    final mode = ref.watch(translationModeProvider);
    return switch (mode) {
      TransMode.always => true,
      TransMode.off => false,
      TransMode.auto => _deviceLang().isEmpty ||
          doc.translationLang.trim().isEmpty ||
          doc.translationLang.trim().toLowerCase().split(RegExp(r'[-_]')).first ==
              _deviceLang(),
    };
  }

  /// Device language, lowercased primary subtag (`en` from en_US).
  /// Empty when undetectable (translations then always show).
  String _deviceLang() {
    try {
      final raw = Platform.localeName.replaceAll('-', '_');
      final first = raw.split('_').firstWhere(
          (p) => p.trim().isNotEmpty,
          orElse: () => '');
      return first.toLowerCase();
    } catch (_) {
      return '';
    }
  }
  /// them (word timings first, else LRC, else plain), so matched
  /// annotation indexes line up with rendered rows.
  List<String> _stageLines(LyricDoc doc) {
    final w = doc.wordTimings != null
        ? documentFromWordTimings(doc.wordTimings)?.lines
        : null;
    if (w != null && w.isNotEmpty) return [for (final l in w) l.text];
    final src = doc.syncedLrc ?? doc.plain ?? '';
    return [
      for (final l in src.split('\n'))
        if (l.trim().isNotEmpty) l.trim(),
    ];
  }

  /// Annotated line indexes for the stage markers. Empty until the
  /// annotations lane resolves; misses leave every row unmarked.
  Set<int> _annotatedLines(WidgetRef ref, Song song, LyricDoc doc) {
    final items = ref.watch(songAnnotationsProvider(song.id)).value ?? const [];
    if (items.isEmpty) return const {};
    return matchAnnotationLines(_stageLines(doc), items).keys.toSet();
  }

  void _openAnnotation(
      BuildContext context, WidgetRef ref, Song song, LyricDoc doc, int line) {
    final items = ref.read(songAnnotationsProvider(song.id)).value ?? const [];
    if (items.isEmpty) return;
    final at = matchAnnotationLines(_stageLines(doc), items)[line];
    if (at == null || at < 0 || at >= items.length) return;
    unawaited(showAnnotationSheet(context,
        annotation: items[at], songTitle: song.title));
  }

  Widget _sourceLine(LyricDoc doc) {
    final label = switch (doc.source) {
      LyricSource.embedded => 'Embedded lyrics',
      LyricSource.lrclib => 'Lyrics - LRCLib',
      // Third-party lanes (incl. Musixmatch): attributed, honest.
      LyricSource.paxsenix => 'Lyrics - external',
      LyricSource.zarz => 'Lyrics - Zarz-LRC',
      LyricSource.none => '',
    };
    if (label.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(label, style: const TextStyle(color: inkDim, fontSize: 11)),
    );
  }

  Widget _note(BuildContext context, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: const TextStyle(color: inkDim, fontSize: 14),
        ),
      ),
    );
  }
}
