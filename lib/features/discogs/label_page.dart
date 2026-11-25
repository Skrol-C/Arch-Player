import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/log.dart';
import '../../core/models.dart';
import '../../core/theme.dart';
import '../library/album_page.dart' show AlbumPage;
import '../library/artist_page.dart';
import '../library/library_providers.dart';
import '../library/remote_album_page.dart';
import '../shell/dock.dart';
import 'discogs_roster.dart';
import 'discogs_service.dart';

/// Record label page: Discogs gets us everything here — artwork,
/// contributor-written history, sub-labels — and the roster is
/// scanned progressively so labels of any size fill in without
/// ever blocking the page.
class LabelPage extends ConsumerStatefulWidget {
  final String labelName;
  const LabelPage({super.key, required this.labelName});

  static final Set<String> _open = {};

  static void open(BuildContext context, String labelName) {
    final key = labelName.trim().toLowerCase();
    if (key.isEmpty || _open.contains(key)) return;
    ArchLog.i('nav', 'label open: $labelName');
    _open.add(key);
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => LabelPage(labelName: labelName),
          ),
        )
        .whenComplete(() => _open.remove(key));
  }

  @override
  ConsumerState<LabelPage> createState() => _LabelPageState();
}

class _LabelPageState extends ConsumerState<LabelPage> {
  static const catalogueCap = 300;

  Future<DiscogsLabel?>? _label;
  Future<DiscogsLabelPage?>? _catalogue;
  String? _labelName;
  List<int>? _years; // [oldest, newest]
  RosterState? _roster;
  bool _scanning = false;
  bool _rosterDone = false;

  @override
  void initState() {
    super.initState();
    _labelName = widget.labelName.trim();
    _label = Discogs.label(widget.labelName.trim()).then((label) {
      if (label != null) {
        _labelName = label.name;
        // Catalogue rides the label's real id, newest-first, so
        // its first deduped row IS the latest release.
        _catalogue = Discogs.labelReleases(label.id,
            page: 1, perPage: 100, newestFirst: true);
        unawaited(_loadYears(label.id));
        unawaited(_scan(label.id));
      }
      return label;
    });
  }

  /// Active years derived from the catalogue: newest comes free on
  /// page 1 (year-desc sort); the oldest has to come from the bottom.
  /// One extra call, background, cached like everything else here.
  Future<void> _loadYears(int id) async {
    final last = await Discogs.labelReleases(id,
        page: 1, perPage: 100, newestFirst: false);
    if (last == null) return;
    int? oldest;
    for (final r in last.releases) {
      if (r.year > 0) {
        oldest = r.year;
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _years = [oldest ?? 0, _years?[_years!.length - 1] ?? 0];
    });
  }

  Future<void> _scan(int id) async {
    final existing = await DiscogsRoster().load(id);
    if (!mounted) return;
    setState(() => _roster = existing);
    final complete =
        existing != null && existing.complete && existing.artists.isEmpty;
    if (complete) {
      setState(() => _rosterDone = true);
      return;
    }
    if (!mounted) return;
    setState(() => _scanning = true);
    final next = await DiscogsRoster().scan(
      id,
      existing: existing,
      budgetPages: DiscogsRoster.budgetPages,
    );
    if (!mounted) return;
    setState(() {
      _roster = next;
      _scanning = false;
      _rosterDone = next?.complete ?? false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: DockScrollReporter(
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Column(
                children: [
                  const SizedBox(height: 64),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Row(
                      children: [
                        GestureDetector(
                          onTap: () => Navigator.of(context).maybePop(),
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color:
                                  scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(22),
                            ),
                            child: Icon(CupertinoIcons.chevron_left,
                                color: scheme.onSurface),
                          ),
                        ),
                        const Spacer(),
                      ],
                    ),
                  ),
                  const SizedBox(height: 18),
                  _hero(context),
                ],
              ),
            ),
            ..._body(context),
            const SliverToBoxAdapter(child: SizedBox(height: 140)),
          ],
        ),
      ),
    );
  }

  Widget _hero(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<DiscogsLabel?>(
      future: _label,
      builder: (context, snap) {
        final label = snap.data;
        if (snap.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.all(48),
            child: Center(
              child: CircularProgressIndicator(
                color: archPink,
                strokeWidth: 2,
              ),
            ),
          );
        }
        if (label == null) return _empty(context);
        final chips = <(String, bool)>[];
        if (_years != null && (_years![0] > 0 || _years![1] > 0)) {
          final oldest = _years![0] > 0 ? '${_years![0]}' : '—';
          chips.add(('Active $oldest–${_years![1]}', false));
        }
        return Column(
          children: [
            ClipOval(
              child: SizedBox(
                width: 128,
                height: 128,
                // Logos are black-on-transparent artworks: the plate
                // keeps them legible on dark and AMOLED pages.
                child: Container(
                  color: Colors.white,
                  child: label.imageUrl != null
                      ? CachedNetworkImage(
                          imageUrl: label.imageUrl!,
                          width: 128,
                          height: 128,
                          fit: BoxFit.contain,
                          memCacheWidth: 256,
                          errorWidget: (_, _, _) => Icon(
                            Icons.album_outlined,
                            color: scheme.onSurfaceVariant,
                            size: 56,
                          ),
                        )
                      : Icon(Icons.album_outlined,
                          color: scheme.onSurfaceVariant, size: 56),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                label.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontFamily: 'ArchSerif',
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Record label',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
            if (chips.isNotEmpty || _catalogue != null) ...[
              const SizedBox(height: 10),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (text, pink) in chips)
                    _chip(context, text, pink: pink),
                  FutureBuilder<DiscogsLabelPage?>(
                    future: _catalogue,
                    builder: (context, csnap) {
                      if (csnap.data case final page?) {
                        return _chip(context, '${page.totalItems} releases');
                      }
                      return const SizedBox.shrink();
                    },
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _chip(BuildContext context, String text, {bool pink = false}) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: pink
              ? archPink.withValues(alpha: 0.6)
              : scheme.onSurface.withValues(alpha: 0.16),
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          color:
              pink ? archPink : scheme.onSurfaceVariant,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return [
      SliverToBoxAdapter(
        child: FutureBuilder<DiscogsLabel?>(
          future: _label,
          builder: (context, snap) {
            final label = snap.data;
            if (label == null) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (label.profile.isNotEmpty) ...[
                    _SectionTitle('About'),
                    const SizedBox(height: 8),
                    Text(
                      label.profile,
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: 14,
                        height: 1.6,
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  if (label.sublabels.isNotEmpty) ...[
                    _SectionTitle('Sub-labels'),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final s in label.sublabels)
                          GestureDetector(
                            onTap: () => LabelPage.open(context, s),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 6),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Text(
                                s,
                                style: TextStyle(
                                  color: scheme.onSurface,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      _latestSection(context),
      _rosterSection(context),
      _catalogueSection(context),
    ];
  }

  Widget _latestSection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SliverToBoxAdapter(
      child: FutureBuilder<DiscogsLabelPage?>(
        future: _catalogue,
        builder: (context, snap) {
          // First deduped row of the newest-first page.
          DiscogsLabelRelease? latest;
          var seenIds = <int>{};
          for (final r in snap.data?.releases ?? const []) {
            if (r.year <= 0) continue;
            if (seenIds.add(r.id)) {
              latest = r;
              break;
            }
          }
          if (latest == null) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _SectionTitle('Latest release'),
                const SizedBox(height: 8),
                GestureDetector(
                  onTap: () => _openRelease(context, latest!),
                  onLongPress: () => _browseRelease(latest!),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: latest.thumbUrl.isNotEmpty
                              ? CachedNetworkImage(
                                  imageUrl: latest.thumbUrl,
                                  width: 56,
                                  height: 56,
                                  fit: BoxFit.cover,
                                  memCacheWidth: 112,
                                  errorWidget: (_, _, _) =>
                                      _thumbFallback(context),
                                )
                              : _thumbFallback(context),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: [
                              Text(
                                latest.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: scheme.onSurface,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${latest.artist} · ${latest.year > 0 ? latest.year : 'Unknown year'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          CupertinoIcons.chevron_right,
                          color: scheme.onSurfaceVariant,
                          size: 18,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _rosterSection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _SectionTitle('Artists on this label'),
            const SizedBox(height: 8),
            if (_scanning && (_roster?.artists.isEmpty ?? true))
              Row(
                children: [
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                        color: archPink, strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Scanning the catalogue…',
                    style: TextStyle(
                        color: scheme.onSurfaceVariant, fontSize: 13),
                  ),
                ],
              )
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final a in _roster?.artists ?? const [])
                    GestureDetector(
                      onTap: () => ArtistPage.openIfAbsent(context, a),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          a,
                          style: TextStyle(
                            color: scheme.onSurface,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _rosterLine(),
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
              if (!_rosterDone &&
                  (_roster?.scannedPages ?? 0) <
                      _pagesFor(
                        total: _roster?.totalOnline ?? 0,
                        perPage: DiscogsRoster.perPage,
                      ))
                TextButton(
                  onPressed: _rescan,
                  child: const Text('Scan more'),
                ),
            ],
          ],
        ),
      ),
    );
  }

  int _pagesFor({required int total, required int perPage}) =>
      total <= 0 ? 0 : (total / perPage).ceil();

  String _rosterLine() {
    final s = _roster;
    if (s == null) return '';
    final scanned = s.scannedPages * DiscogsRoster.perPage;
    final scope = scanned >= s.totalOnline
        ? 'the full catalogue'
        : '$scanned of ${s.totalOnline} releases';
    return '${s.artists.length} artists · from $scope';
  }

  Future<void> _rescan() async {
    final label = await _label;
    if (label == null || _scanning) return;
    setState(() => _scanning = true);
    final next = await DiscogsRoster().scan(label.id,
        existing: _roster, budgetPages: DiscogsRoster.budgetPages);
    if (!mounted) return;
    setState(() {
      _roster = next;
      _scanning = false;
      _rosterDone = next?.complete ?? false;
    });
  }

  Widget _catalogueSection(BuildContext context) {
    return SliverToBoxAdapter(
      child: FutureBuilder<DiscogsLabelPage?>(
        future: _catalogue,
        builder: (context, snap) {
          final page = snap.data;
          if (page == null) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const SizedBox.shrink();
            }
            return const SizedBox.shrink();
          }
          // Dedupe by id, drop unknown years for ordering stability.
          final seen = <int>{};
          final rows = <DiscogsLabelRelease>[];
          for (final r in page.releases) {
            if (seen.add(r.id)) rows.add(r);
          }
          if (rows.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _SectionTitle('Catalogue'),
                const SizedBox(height: 4),
                for (final r in rows)
                  _CatalogueRow(
                    release: r,
                    owned: _ownedAlbum(context, r),
                    onTap: () => _openRelease(context, r),
                    onLongPress: () => _browseRelease(r),
                  ),
                if (page.totalItems > catalogueCap)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      'Showing the $catalogueCap most recent of '
                      '${page.totalItems}. The full catalogue lives on '
                      'Discogs.',
                      style: TextStyle(
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// Currently the catalogue only carries page 1 (100 rows), which
  /// is inside the cap; more pages arrive if the cap is lifted.
  /// The cap keeps majors cheap and the list stable.
  Album? _ownedAlbum(BuildContext context, DiscogsLabelRelease r) {
    final albums = ref.watch(albumsProvider);
    final want = normTitle(r.title);
    for (final a in albums) {
      if (normTitle(a.title) != want) continue;
      if (artistsOverlap(a.artist, r.artist)) return a;
    }
    return null;
  }

  /// Owned releases open their local album; unowned ones offer a
  /// Needle pull. The remote album page stays reachable from long
  /// presses so browsing never steals the pull (down = owned-and-
  /// playing grammar, hold = browse).
  /// A catalogue row is a record, not a recording: never enqueue its
  /// title as a track. Owned records open locally; unknown ones open
  /// the remote album page, which has the real tracklist and pull-all.
  Future<void> _openRelease(
      BuildContext context, DiscogsLabelRelease r) async {
    HapticFeedback.selectionClick();
    final album = _ownedAlbum(context, r);
    if (album != null) {
      Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => AlbumPage(album: album),
      ));
      return;
    }
    if (r.artist.trim().isEmpty || r.title.trim().isEmpty) return;
    RemoteAlbumPage.open(context, r.artist, r.title);
  }

  void _browseRelease(DiscogsLabelRelease r) {
    if (r.artist.trim().isEmpty || r.title.trim().isEmpty) return;
    RemoteAlbumPage.open(context, r.artist, r.title);
  }

  Widget _empty(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 48, vertical: 24),
      child: Column(
        children: [
          Icon(CupertinoIcons.music_house,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              size: 44),
          const SizedBox(height: 10),
          Text(
            'Discogs has nothing on $_labelName.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _thumbFallback(BuildContext context) {
    return Container(
      width: 56,
      height: 56,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(Icons.album_outlined,
          color: Theme.of(context).colorScheme.onSurfaceVariant, size: 24),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String text;
  const _SectionTitle(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        fontFamily: 'ArchSerif',
        fontSize: 18,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.3,
      ),
    );
  }
}

class _CatalogueRow extends StatelessWidget {
  final DiscogsLabelRelease release;
  final Album? owned;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _CatalogueRow({
    required this.release,
    required this.owned,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: release.thumbUrl.isNotEmpty
                  ? CachedNetworkImage(
                      imageUrl: release.thumbUrl,
                      width: 52,
                      height: 52,
                      fit: BoxFit.cover,
                      memCacheWidth: 104,
                      errorWidget: (_, _, _) => Container(
                        width: 52,
                        height: 52,
                        color: scheme.surfaceContainerHighest,
                        child: Icon(Icons.album_outlined,
                            color: scheme.onSurfaceVariant, size: 22),
                      ),
                    )
                  : Container(
                      width: 52,
                      height: 52,
                      color: scheme.surfaceContainerHighest,
                      child: Icon(Icons.album_outlined,
                          color: scheme.onSurfaceVariant, size: 22),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    release.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      release.artist,
                      release.year > 0 ? '${release.year}' : '—',
                      if (release.catalogueNumber.isNotEmpty)
                        release.catalogueNumber,
                      if (release.format.isNotEmpty) release.format,
                    ].join('  ·  '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (owned != null)
              const Icon(Icons.check_circle_rounded,
                  color: archPink, size: 20)
            else
              Icon(Icons.cloud_download_outlined,
                  color: scheme.onSurfaceVariant, size: 20),
            const SizedBox(width: 4),
          ],
        ),
      ),
    );
  }
}
