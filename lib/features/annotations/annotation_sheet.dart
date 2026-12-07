import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:liquid_glass_easy/liquid_glass_easy.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/glass.dart';
import '../../core/log.dart';
import '../../core/theme.dart';
import 'genius_service.dart';

/// Genius annotation sheet: the explained fragment quoted up top,
/// the explanation as rich body (links tappable, images inline
/// and expandable), attribution footer. Display-only; nothing
/// writes, nothing embeds.
Future<void> showAnnotationSheet(
  BuildContext context, {
  required SongAnnotation annotation,
  required String songTitle,
}) {
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.transparent,
    elevation: 0,
    isScrollControlled: true,
    showDragHandle: false,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * 0.82,
    ),
    builder: (_) => Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: LiquidGlassLens(
        style: ArchGlass.sheet(radius: 28, dark: isDarkGlass(context)),
        child: _SheetBody(annotation: annotation, songTitle: songTitle),
      ),
    ),
  );
}

class _SheetBody extends StatelessWidget {
  final SongAnnotation annotation;
  final String songTitle;
  const _SheetBody({required this.annotation, required this.songTitle});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                // Genius wordmark on a white tile: provider marks stay
                // legible circles/tiles on any theme, never tinted.
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: SvgPicture.asset(
                    'assets/providers/genius.svg',
                    height: 18,
                    fit: BoxFit.contain,
                  ),
                ),
                const SizedBox(width: 10),
                const Text(
                  'Annotation',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
                if (annotation.verified) ...[
                  const SizedBox(width: 8),
                  const Icon(CupertinoIcons.checkmark_seal_fill,
                      color: archPink, size: 18),
                  const SizedBox(width: 4),
                  const Text(
                    'Verified',
                    style: TextStyle(
                        color: archPink,
                        fontSize: 13,
                        fontWeight: FontWeight.w700),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.only(left: 12),
              decoration: const BoxDecoration(
                border:
                    Border(left: BorderSide(color: archPink, width: 3)),
              ),
              child: Text(
                annotation.fragment,
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 16,
                  fontStyle: FontStyle.italic,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: 12),
            for (final b in annotation.blocks) _block(context, b),
            const SizedBox(height: 12),
            Row(
              children: [
                Text(
                  'via Genius',
                  style: TextStyle(
                      color: scheme.onSurfaceVariant, fontSize: 12),
                ),
                const Spacer(),
                if (annotation.url.isNotEmpty)
                  GestureDetector(
                    onTap: () => _openLink(context, annotation.url),
                    child: const Text(
                      'Open in Genius',
                      style: TextStyle(
                          color: archPink,
                          fontSize: 13,
                          fontWeight: FontWeight.w600),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _block(BuildContext context, AnnBlock b) {
    final scheme = Theme.of(context).colorScheme;
    if (b is AnnBreak) return const SizedBox(height: 8);
    if (b is AnnImage) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: GestureDetector(
          onTap: () => _openFull(context, b.src),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: CachedNetworkImage(
              imageUrl: b.src,
              width: double.infinity,
              fit: BoxFit.cover,
              memCacheWidth: 800,
              errorWidget: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
    }
    if (b is AnnQuote) {
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(14),
        ),
        child: _runs(context, b.runs),
      );
    }
    if (b is AnnText) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: _runs(context, [b]),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _runs(BuildContext context, List<AnnText> runs) {
    return RichText(
      text: TextSpan(
        style: DefaultTextStyle.of(context).style.copyWith(
              fontSize: 15,
              height: 1.55,
              color: Theme.of(context).colorScheme.onSurface,
            ),
        children: [
          for (final r in runs)
            TextSpan(
              text: r.text,
              style: TextStyle(
                fontWeight: r.bold ? FontWeight.w800 : null,
                fontStyle: r.italic ? FontStyle.italic : null,
                color: r.link != null ? archPink : null,
                decoration: r.link != null ? TextDecoration.underline : null,
              ),
              recognizer: r.link != null
                  ? (TapGestureRecognizer()
                    ..onTap = () => _openLink(context, r.link!))
                  : null,
            ),
        ],
      ),
    );
  }

  Future<void> _openLink(BuildContext context, String url) async {
    try {
      final uri = Uri.tryParse(url);
      if (uri == null) return;
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      ArchLog.w('genius', 'open link failed: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open link')),
        );
      }
    }
  }

  void _openFull(BuildContext context, String url) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(12),
        child: GestureDetector(
          onTap: () => Navigator.of(ctx).maybePop(),
          child: InteractiveViewer(
            child: CachedNetworkImage(
              imageUrl: url,
              fit: BoxFit.contain,
              errorWidget: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
  }
}
