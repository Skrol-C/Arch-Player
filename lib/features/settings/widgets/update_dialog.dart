import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_easy/liquid_glass_easy.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/glass.dart';
import '../../../core/log.dart';
import '../../../core/theme.dart';
import '../apk_installer.dart';
import '../changelog_store.dart';
import '../pages/changelog_page.dart';
import '../update_service.dart';
import 'update_hero.dart';

/// Update prompt: a glass poster.
///
/// The band on top is art borrowed from the library — album art, then
/// an artist portrait, then a bare track cover — because an updater
/// with no picture reads as somebody else's software. Under it the lens
/// carries the version, the headline and three real commits; the action
/// is one filled pill. The lens is [ArchGlass.menu], so the dialog wears
/// whatever frost the app is set to.
///
/// The reading area gets an extra veil of its own: a lens alone is
/// clear enough that a text-dense page behind it reads through the
/// commits, which on AMOLED is exactly the mud this dialog must avoid.
Future<void> showUpdateDialog(
  BuildContext context, {
  required UpdateInfo info,
}) {
  final dark = isDarkGlass(context);
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: !info.forced,
    barrierLabel: 'Update available',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (dialogContext, _, _) => SafeArea(
      child: Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding:
            const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 334),
          child: LiquidGlassLens(
            style: ArchGlass.menu(radius: 30, dark: dark),
            child: _UpdateBody(info: info),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, animation, _, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: curved.drive(Tween<double>(begin: 0.94, end: 1.0)),
          child: child,
        ),
      );
    },
  );
}

class _UpdateBody extends ConsumerStatefulWidget {
  final UpdateInfo info;
  const _UpdateBody({required this.info});

  @override
  ConsumerState<_UpdateBody> createState() => _UpdateBodyState();
}

class _UpdateBodyState extends ConsumerState<_UpdateBody> {
  bool _busy = false;
  double? _progress;
  String? _error;
  List<ChangelogEntry>? _commits;

  @override
  void initState() {
    super.initState();
    loadChangelog().then((entries) {
      if (mounted) setState(() => _commits = entries.take(3).toList());
    });
  }

  Future<void> _download() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = 0;
    });
    HapticFeedback.mediumImpact();
    try {
      var status = await Permission.requestInstallPackages.status;
      if (!status.isGranted) {
        status = await Permission.requestInstallPackages.request();
      }
      if (!status.isGranted) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _error = 'Allow installs to update from the APK.';
        });
        return;
      }
      if (widget.info.apkUrl.isEmpty) {
        final uri = Uri.tryParse(widget.info.pageUrl);
        if (uri != null && mounted) {
          Navigator.of(context).pop();
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
        return;
      }
      final apk = await ApkInstaller.download(
        widget.info.apkUrl,
        filename: 'arch-player-${widget.info.version}.apk',
        onProgress: (v) {
          if (mounted) setState(() => _progress = v);
        },
      );
      if (!mounted) return;
      if (apk == null) {
        setState(() {
          _busy = false;
          _error = 'Download failed. Check the connection and retry.';
        });
        return;
      }
      setState(() => _progress = null);
      final handedOff = await ApkInstaller.install(apk);
      if (!mounted) return;
      if (handedOff) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _busy = false;
        _error = 'Could not open the installer. Try again.';
      });
    } catch (e) {
      ArchLog.w('updater', 'download failed: $e');
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Download failed. Check the connection and retry.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final info = widget.info;
    final remaining = updateMaxSkips - info.skips;
    final hero = ref.watch(updateHeroProvider).value;
    final dim = scheme.onSurfaceVariant;
    final veil = Theme.of(context).brightness == Brightness.dark
        ? const Color(0x701C1C1E)
        : const Color(0x38FFFFFF);

    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _band(context, hero, info),
          DecoratedBox(
            decoration: BoxDecoration(color: veil),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 16, 22, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info.breaking
                            ? 'This one has to land.'
                            : 'A new cut of Arch.',
                        style: TextStyle(
                          fontFamily: 'ArchSerif',
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.4,
                          height: 1.1,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 7),
                      Text(
                        info.notes.isNotEmpty
                            ? info.notes
                            : 'Smaller than a rebuild, worth the minute it '
                                'takes. Your library, queue and settings stay '
                                'put.',
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.5,
                          color: dim,
                        ),
                      ),
                      if (_commits != null && _commits!.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        for (final e in _commits!.take(3)) _commit(e, scheme),
                      ],
                      if (_error != null) ...[
                        const SizedBox(height: 10),
                        Text(
                          _error!,
                          style: const TextStyle(
                            color: archPinkDim,
                            fontSize: 12.5,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (info.breaking || info.forced)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 12, 22, 0),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.onSurface.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        info.breaking
                            ? "Can't be skipped while on ${info.current}. "
                                'Install now to keep pulling.'
                            : 'Skipped five times. This one installs now.',
                        style: TextStyle(
                          fontSize: 11.5,
                          height: 1.4,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 16, 22, 18),
                  child: Column(
                    children: [
                      if (_busy) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: _progress,
                            minHeight: 4,
                            color: archPink,
                            backgroundColor:
                                scheme.onSurface.withValues(alpha: 0.08),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: FilledButton(
                          onPressed: _busy ? null : _download,
                          style: FilledButton.styleFrom(
                            backgroundColor: archPinkFill,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(999),
                            ),
                          ),
                          child: Text(
                            _busy
                                ? 'Downloading…'
                                : (info.apkUrl.isEmpty
                                    ? 'Open the release'
                                    : 'Download & install'),
                            style: const TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                      if (!info.forced)
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () async {
                                  HapticFeedback.selectionClick();
                                  await recordUpdateSkip(info.version);
                                  if (context.mounted) {
                                    Navigator.of(context).pop();
                                  }
                                  ArchLog.i(
                                    'updater',
                                    'later (${remaining - 1} left) for '
                                        'v${info.version}',
                                  );
                                },
                          child: Text(
                            'Later',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: dim,
                            ),
                          ),
                        ),
                      if (!info.forced && remaining > 0)
                        Text(
                          '$remaining LATER TAPS LEFT',
                          style: TextStyle(
                            fontFamily: 'ArchMono',
                            fontWeight: FontWeight.w700,
                            fontSize: 10,
                            letterSpacing: 1,
                            color: dim.withValues(alpha: 0.85),
                          ),
                        ),
                      if (_commits != null && _commits!.isNotEmpty)
                        TextButton(
                          onPressed: () {
                            HapticFeedback.selectionClick();
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => const ChangelogPage(),
                              ),
                            );
                          },
                          child: Text(
                            'View full changelog',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: dim,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// The poster band: library art, a scrim deep enough for white type,
  /// and the version as the numeral.
  Widget _band(BuildContext context, UpdateHero? hero, UpdateInfo info) {
    return SizedBox(
      height: 150,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (hero == null)
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Color(0xFF1F3B33),
                    Color(0xFF2E6B5A),
                    Color(0xFF0B1B2C),
                  ],
                ),
              ),
            )
          else if (hero.isRemote)
            CachedNetworkImage(
              imageUrl: hero.url,
              fit: BoxFit.cover,
              memCacheWidth: 780,
              errorWidget: (_, _, _) => const DecoratedBox(
                decoration: BoxDecoration(color: Color(0xFF1F3B33)),
              ),
            )
          else
            Image.file(
              File(hero.path),
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const DecoratedBox(
                decoration: BoxDecoration(color: Color(0xFF1F3B33)),
              ),
            ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x29000000),
                  Color(0x4D000000),
                  Color(0xB8000000),
                ],
                stops: [0, 0.46, 1],
              ),
            ),
          ),
          Positioned(
            left: 20,
            top: 14,
            child: Row(
              children: [
                Container(
                  width: 5,
                  height: 5,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 7),
                Text(
                  info.breaking ? 'REQUIRED UPDATE' : 'UPDATE READY',
                  style: const TextStyle(
                    fontFamily: 'ArchMono',
                    fontWeight: FontWeight.w700,
                    fontSize: 10,
                    letterSpacing: 1.6,
                    color: Color(0xE6FFFFFF),
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            left: 18,
            bottom: 8,
            child: Text(
              info.version,
              style: const TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 44,
                fontWeight: FontWeight.w800,
                letterSpacing: -1.4,
                height: 1,
                color: Colors.white,
                shadows: [
                  Shadow(color: Color(0x59000000), blurRadius: 18),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _commit(ChangelogEntry e, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 17,
            height: 17,
            margin: const EdgeInsets.only(top: 1),
            decoration: BoxDecoration(
              color: archPink.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.check_rounded,
              size: 11,
              color: archPinkDim,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  e.message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  e.short,
                  style: TextStyle(
                    fontFamily: 'ArchMono',
                    fontWeight: FontWeight.w700,
                    fontSize: 10,
                    letterSpacing: 0.6,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
