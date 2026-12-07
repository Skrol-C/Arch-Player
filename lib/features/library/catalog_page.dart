import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_easy/liquid_glass_easy.dart';

import '../../core/glass.dart';
import '../../core/models.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../jobs/jobs_page.dart';
import '../library/album_page.dart';
import '../library/library_providers.dart';
import '../library/library_search_page.dart';
import '../library/song_row.dart' show FileArtImage;
import '../needle/catalog_store.dart';
import '../needle/needle_store.dart';
import '../needle/queue_runner.dart';
import '../needle/queue_store.dart';
import '../player/play_guarded.dart';
import '../player/player_providers.dart';
import '../player/track_menu.dart' show MenuAction;
import '../shell/dock.dart';
import '../shell/morph_menu.dart' show showMorphMenu;
import '../player/play_source.dart';

/// Catalog: everything Needle has pulled, read from disk.
///
/// Art first. The newest album gets a full square hero, the rest ride
/// a horizontal shelf, and loose tracks fall through to dated rows.
/// The ledger only supplies what a file cannot tell us (provider,
/// quality, pull time); the rows themselves come from MediaStore under
/// the Needle root, so wiping the app rebuilds the catalog instead of
/// emptying it.
///
/// Controls are glass, per house rule: the header buttons and the hero
/// play lens float over content, and the context menu is the app's own
/// morph menu. Nothing glass sits inside the content itself.
class CatalogPage extends ConsumerStatefulWidget {
  const CatalogPage({super.key});

  static void open(BuildContext context) {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const CatalogPage()));
  }

  @override
  ConsumerState<CatalogPage> createState() => _CatalogPageState();
}

enum _Filter { all, albums, tracks }

enum _Sort { newest, oldest, az, za }

class _CatalogPageState extends ConsumerState<CatalogPage> {
  _Filter _filter = _Filter.all;
  _Sort _sort = _Sort.newest;

  /// Catalog | Jobs swipe pager. The switch and the swipe both move it;
  /// the header title inside each page follows the page itself.
  final _pages = PageController();
  int _pageIndex = 0;

  void _goPage(int i) {
    if (Motion.reduced(context)) {
      _pages.jumpToPage(i);
      return;
    }
    _pages.animateToPage(
      i,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  /// Bulk selection. Long-press a row and pick Select to enter; taps
  /// then toggle instead of playing.
  bool _selecting = false;
  final Set<String> _selected = {};

  // ---------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------

  Future<void> _play(List<CatalogItem> queue, CatalogItem item) async {
    final song = item.song;
    if (song == null) {
      _toast('That file is not in the library yet');
      return;
    }
    final songs = [
      for (final q in queue)
        if (q.song != null) q.song!,
    ];
    final handler = ref.read(audioHandlerProvider);
    await playAndOpen(
      ref,
      context,
      () => handler.playSong(song, songs.isEmpty ? [song] : songs,
          source: PlaySource.catalog),
    );
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  Album? _albumFor(CatalogItem item) {
    final target = item.albumKey.trim().toLowerCase();
    if (target.isEmpty) return null;
    for (final a in ref.read(albumsProvider)) {
      if (a.title.trim().toLowerCase() == target) return a;
    }
    return null;
  }

  Future<void> _openAlbum(CatalogItem item) async {
    final album = _albumFor(item);
    if (album == null) {
      _toast('That album is not in the library yet');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => AlbumPage(album: album)),
    );
  }

  Future<void> _hide(CatalogItem item) async {
    await ref.read(catalogHiddenProvider.notifier).hide(item.path);
    if (!item.fromDisk) {
      await ref.read(catalogProvider.notifier).removeIds({item.id});
    }
    _toast('Hidden from catalog');
  }

  Future<void> _hideSelected(List<CatalogItem> items) async {
    final picked = [
      for (final i in items)
        if (_selected.contains(i.id)) i,
    ];
    if (picked.isEmpty) return;
    for (final i in picked) {
      await ref.read(catalogHiddenProvider.notifier).hide(i.path);
      if (!i.fromDisk) {
        await ref.read(catalogProvider.notifier).removeIds({i.id});
      }
    }
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    _toast('Hidden ${picked.length}');
  }

  /// Re-pull: enqueue the selected recordings through the normal queue,
  /// which already replaces the earlier file for the same recording.
  /// This is the honest "bulk download" here: everything in the catalog
  /// is already on disk, so the useful action is pulling it again at
  /// the current quality, not fetching something new.
  Future<void> _repullSelected(List<CatalogItem> items) async {
    final picked = [
      for (final i in items)
        if (_selected.contains(i.id)) i,
    ];
    if (picked.isEmpty) return;
    final downloaders = [
      for (final p in ref.read(installedExtensionsProvider))
        if (p.enabled && p.roles.contains('download')) p,
    ]..sort((a, b) => a.priority.compareTo(b.priority));
    if (downloaders.isEmpty) {
      _toast('No download provider enabled');
      return;
    }
    final queue = ref.read(downloadQueueProvider.notifier);
    for (final i in picked) {
      queue.enqueue(
        title: i.title,
        artist: i.artist,
        album: i.album,
        art: i.art,
        providers: downloaders,
        releaseType: i.isAlbum ? '' : 'single',
      );
    }
    runQueue(ProviderScope.containerOf(context, listen: false));
    setState(() {
      _selected.clear();
      _selecting = false;
    });
    _toast('Queued ${picked.length}');
  }

  // ---------------------------------------------------------------
  // Menus (the app's own glass morph menu)
  // ---------------------------------------------------------------

  Future<void> _openPageMenu(BuildContext buttonContext) async {
    final value = await showMorphMenu(
      context: buttonContext,
      items: [
        MenuAction(
          icon: CupertinoIcons.arrow_down,
          label: 'Newest first',
          value: 'sort:newest',
          selected: _sort == _Sort.newest,
        ),
        MenuAction(
          icon: CupertinoIcons.arrow_up,
          label: 'Oldest first',
          value: 'sort:oldest',
          selected: _sort == _Sort.oldest,
        ),
        MenuAction(
          icon: CupertinoIcons.textformat_abc,
          label: 'A to Z',
          value: 'sort:az',
          selected: _sort == _Sort.az,
        ),
        MenuAction(
          icon: CupertinoIcons.textformat_abc_dottedunderline,
          label: 'Z to A',
          value: 'sort:za',
          selected: _sort == _Sort.za,
        ),
        const MenuAction(
          icon: CupertinoIcons.checkmark_circle,
          label: 'Select',
          value: 'select',
        ),
        const MenuAction(
          icon: CupertinoIcons.arrow_clockwise,
          label: 'Rescan',
          value: 'rescan',
        ),
      ],
    );
    if (!mounted || value == null) return;
    switch (value) {
      case 'sort:newest':
        setState(() => _sort = _Sort.newest);
      case 'sort:oldest':
        setState(() => _sort = _Sort.oldest);
      case 'sort:az':
        setState(() => _sort = _Sort.az);
      case 'sort:za':
        setState(() => _sort = _Sort.za);
      case 'select':
        setState(() {
          _selecting = true;
          _selected.clear();
        });
      case 'rescan':
        ref.invalidate(songsProvider);
    }
  }

  Future<void> _openItemMenu(CatalogItem item) async {
    final value = await showMorphMenu(
      context: context,
      items: [
        const MenuAction(
          icon: CupertinoIcons.play_fill,
          label: 'Play',
          value: 'play',
        ),
        if (item.isAlbum)
          const MenuAction(
            icon: CupertinoIcons.square_stack_3d_up,
            label: 'Open album',
            value: 'album',
          ),
        const MenuAction(
          icon: CupertinoIcons.checkmark_circle,
          label: 'Select',
          value: 'select',
        ),
        const MenuAction(
          icon: CupertinoIcons.eye_slash,
          label: 'Hide from catalog',
          value: 'hide',
        ),
      ],
    );
    if (!mounted || value == null) return;
    switch (value) {
      case 'play':
        await _play([item], item);
      case 'album':
        await _openAlbum(item);
      case 'select':
        setState(() {
          _selecting = true;
          _selected
            ..clear()
            ..add(item.id);
        });
      case 'hide':
        await _hide(item);
    }
  }

  // ---------------------------------------------------------------
  // Derivation
  // ---------------------------------------------------------------

  List<CatalogItem> _apply(List<CatalogItem> items) {
    final out = [
      for (final i in items)
        if (_matches(i)) i,
    ];
    final cmp = switch (_sort) {
      _Sort.newest => (CatalogItem a, CatalogItem b) =>
          b.landedMs.compareTo(a.landedMs),
      _Sort.oldest => (CatalogItem a, CatalogItem b) =>
          a.landedMs.compareTo(b.landedMs),
      _Sort.az => (CatalogItem a, CatalogItem b) =>
          a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      _Sort.za => (CatalogItem a, CatalogItem b) =>
          b.title.toLowerCase().compareTo(a.title.toLowerCase()),
    };
    out.sort(cmp);
    return out;
  }

  bool _matches(CatalogItem i) {
    if (_filter == _Filter.albums && !i.isAlbum) return false;
    if (_filter == _Filter.tracks && i.isAlbum) return false;
    return true;
  }

  /// Albums in shelf order, each with its tracks.
  List<({String album, List<CatalogItem> tracks})> _cratesOf(
      List<CatalogItem> items) {
    final byAlbum = <String, List<CatalogItem>>{};
    for (final i in items) {
      if (!i.isAlbum) continue;
      byAlbum.putIfAbsent(i.albumKey, () => []).add(i);
    }
    final out = [
      for (final e in byAlbum.entries) (album: e.key, tracks: e.value),
    ];
    switch (_sort) {
      case _Sort.az:
        out.sort((a, b) =>
            a.album.toLowerCase().compareTo(b.album.toLowerCase()));
      case _Sort.za:
        out.sort((a, b) =>
            b.album.toLowerCase().compareTo(a.album.toLowerCase()));
      case _Sort.newest:
        out.sort((a, b) =>
            b.tracks.first.landedMs.compareTo(a.tracks.first.landedMs));
      case _Sort.oldest:
        out.sort((a, b) =>
            a.tracks.first.landedMs.compareTo(b.tracks.first.landedMs));
    }
    return out;
  }

  // ---------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final view = ref.watch(catalogViewProvider);
    final sizes =
        ref.watch(catalogSizesProvider).value ?? const <String, int>{};
    final current = ref.watch(currentSongProvider).value;

    final filtered = _apply(view.items);
    final crates = _cratesOf(filtered);
    final tracks = [
      for (final i in filtered)
        if (!i.isAlbum) i,
    ];

    // Hero: the newest album, or the newest pull when there are no
    // albums at all. The shelf then shows the rest, so the hero is
    // never repeated below itself.
    CatalogItem? featured;
    if (_filter != _Filter.tracks) {
      for (final i in filtered) {
        if (i.isAlbum) {
          featured = i;
          break;
        }
      }
      featured ??= filtered.isEmpty ? null : filtered.first;
    }
    final shelf = [
      for (final c in crates)
        if (featured == null || c.album != featured.albumKey) c,
    ];

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Stack(
        children: [
          PageView(
            controller: _pages,
            // Build the neighbour ahead of the gesture: the Jobs page is
            // the only heavy offscreen child, and building it mid-swipe
            // was the hitch.
            allowImplicitScrolling: true,
            onPageChanged: (i) => setState(() => _pageIndex = i),
            children: [
              DockScrollReporter(
            child: RefreshIndicator(
              color: archPink,
              onRefresh: () async {
                ref.invalidate(songsProvider);
                try {
                  await ref.read(songsProvider.future);
                } catch (_) {}
              },
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  const SliverToBoxAdapter(child: SizedBox(height: 64)),
                  SliverToBoxAdapter(child: _header(context)),
                  SliverToBoxAdapter(
                    child: CatalogJobsSwitch(
                      index: _pageIndex,
                      onTap: _goPage,
                    ),
                  ),
                  if (view.items.isNotEmpty)
                    SliverToBoxAdapter(
                      child: _summary(context, view, sizes),
                    ),
                  if (view.items.isEmpty)
                    SliverToBoxAdapter(child: _emptyState(context, view))
                  else ...[
                    if (featured != null)
                      SliverToBoxAdapter(
                        child: _hero(context, featured, current),
                      ),
                    SliverToBoxAdapter(child: _filterBar(context)),
                    if (shelf.isNotEmpty)
                      SliverToBoxAdapter(
                        child: _shelf(context, shelf, current),
                      ),
                    if (_filter != _Filter.albums && tracks.isNotEmpty)
                      SliverToBoxAdapter(
                        child: _filed(context, tracks, current),
                      ),
                    if (view.hidden > 0)
                      SliverToBoxAdapter(child: _note(context, view)),
                  ],
                  const SliverToBoxAdapter(child: SizedBox(height: 170)),
                ],
              ),
            ),
              ),
              CatalogJobsPage(index: _pageIndex, onTap: _goPage),
            ],
          ),
          const NowPlayingDock(),
          if (_selecting && _pageIndex == 0)
            Positioned(
              left: 16,
              right: 16,
              bottom: 118,
              child: _selectionBar(context, filtered),
            ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = isDarkGlass(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          GestureDetector(
            onTap: () => Navigator.of(context).maybePop(),
            child: LiquidGlassLens(
              style: ArchGlass.circle(radius: 22, dark: dark),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(
                    CupertinoIcons.chevron_left,
                    color: scheme.onSurface,
                    size: 20,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Catalog',
              style: TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 28,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
                color: scheme.onSurface,
              ),
            ),
          ),
          GestureDetector(
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const LibrarySearchPage(needleOnly: true),
              ),
            ),
            child: LiquidGlassLens(
              style: ArchGlass.circle(radius: 22, dark: dark),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Center(
                  child: Icon(
                    CupertinoIcons.search,
                    color: scheme.onSurface,
                    size: 19,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Builder(
            builder: (btnContext) => GestureDetector(
              onTap: () => _openPageMenu(btnContext),
              child: LiquidGlassLens(
                style: ArchGlass.trigger(dark: isDarkGlass(btnContext)),
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: Center(
                    child: Icon(
                      CupertinoIcons.ellipsis,
                      color: Theme.of(btnContext).colorScheme.onSurface,
                      size: 20,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// One muted line instead of a stats strip: the counts are useful,
  /// but a row of four big numbers would fight the hero for the eye.
  Widget _summary(
    BuildContext context,
    CatalogView view,
    Map<String, int> sizes,
  ) {
    final scheme = Theme.of(context).colorScheme;
    var known = 0;
    var unknown = 0;
    for (final i in view.items) {
      final b = i.bytes > 0 ? i.bytes : (sizes[i.path] ?? 0);
      if (b > 0) {
        known += b;
      } else {
        unknown++;
      }
    }
    final disk = known == 0
        ? ''
        : '  ·  ${unknown > 0 ? '≈' : ''}${_fmtBytes(known)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 0),
      child: Text(
        '${view.pulls} pulls  ·  ${view.albumCount} albums  ·  '
        '${view.trackCount} tracks$disk',
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: 12,
        ),
      ),
    );
  }

  /// The hero: one album, full square, art doing the talking. Text sits
  /// on a scrim so it reads over any cover, and the play lens floats
  /// over the art rather than in a bar under it.
  Widget _hero(BuildContext context, CatalogItem item, Song? current) {
    final scheme = Theme.of(context).colorScheme;
    final dark = isDarkGlass(context);
    final queue = item.isAlbum
        ? [
            for (final i in ref.read(catalogViewProvider).items)
              if (i.isAlbum && i.albumKey == item.albumKey) i,
          ]
        : [item];
    final playing = current != null &&
        item.song != null &&
        current.id == item.song!.id;
    final eyebrow = item.isAlbum ? 'LATEST ALBUM' : 'LATEST PULL';
    final meta = [
      if (item.artist.trim().isNotEmpty) item.artist.trim(),
      if (item.isAlbum) '${queue.length} tracks',
      if (item.badge.isNotEmpty) item.badge,
    ].join('  ·  ');

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
      child: GestureDetector(
        onTap: () => _selecting
            ? _toggle(item)
            : (item.isAlbum ? _openAlbum(item) : _play(queue, item)),
        onLongPress: () => _openItemMenu(item),
        child: AspectRatio(
          aspectRatio: 1,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: Stack(
              fit: StackFit.expand,
              children: [
                _art(context, item, double.infinity, 0),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0.45, 1.0],
                      colors: [Color(0x00000000), Color(0xCC000000)],
                    ),
                  ),
                ),
                Positioned(
                  left: 18,
                  right: 18,
                  bottom: 18,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        eyebrow,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.6,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        item.isAlbum ? item.albumKey : item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'ArchSerif',
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5,
                          height: 1.1,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  right: 14,
                  top: 14,
                  child: GestureDetector(
                    onTap: () => _play(queue, item),
                    child: LiquidGlassLens(
                      style: ArchGlass.circle(radius: 26, dark: dark),
                      child: SizedBox(
                        width: 52,
                        height: 52,
                        child: Center(
                          child: Icon(
                            playing
                                ? CupertinoIcons.pause_fill
                                : CupertinoIcons.play_fill,
                            color: playing ? archPink : scheme.onSurface,
                            size: 20,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (_selecting && _selected.contains(item.id))
                  Positioned(
                    right: 14,
                    bottom: 14,
                    child: _check(context),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _filterBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
      child: Container(
        height: 36,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          children: [
            for (final f in _Filter.values)
              Expanded(child: _segment(context, scheme, f)),
          ],
        ),
      ),
    );
  }

  Widget _segment(BuildContext context, ColorScheme scheme, _Filter f) {
    final on = _filter == f;
    final label = switch (f) {
      _Filter.all => 'All',
      _Filter.albums => 'Albums',
      _Filter.tracks => 'Tracks',
    };
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        setState(() => _filter = f);
      },
      child: AnimatedContainer(
        duration:
            Motion.reduced(context) ? Duration.zero : Motion.feedback,
        curve: Motion.settle,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? scheme.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: on ? scheme.onSurface : scheme.onSurfaceVariant,
            fontSize: 12.5,
            fontWeight: on ? FontWeight.w700 : FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// Horizontal shelf: covers only, title under each. This is the
  /// "and then the other ones" half of the art-first read.
  Widget _shelf(
    BuildContext context,
    List<({String album, List<CatalogItem> tracks})> crates,
    Song? current,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: Text(
                  'Albums',
                  style: TextStyle(
                    fontFamily: 'ArchSerif',
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              Text(
                '${crates.length}',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 196,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            itemCount: crates.length,
            separatorBuilder: (_, _) => const SizedBox(width: 12),
            itemBuilder: (_, i) =>
                _shelfTile(context, crates[i], current),
          ),
        ),
      ],
    );
  }

  Widget _shelfTile(
    BuildContext context,
    ({String album, List<CatalogItem> tracks}) crate,
    Song? current,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final first = crate.tracks.first;
    final playing = current != null &&
        first.song != null &&
        current.id == first.song!.id;
    final selected = _selected.contains(first.id);
    return GestureDetector(
      onTap: () => _selecting
          ? _toggle(first)
          : _openAlbum(first),
      onLongPress: () => _openItemMenu(first),
      child: SizedBox(
        width: 148,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                _art(context, first, 148, 16),
                if (_selecting)
                  Positioned(
                    right: 8,
                    top: 8,
                    child: selected
                        ? _check(context)
                        : Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.black.withValues(alpha: 0.35),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.8),
                                width: 1.5,
                              ),
                            ),
                          ),
                  ),
                if (playing && !_selecting)
                  Positioned(
                    right: 8,
                    top: 8,
                    child: Container(
                      width: 22,
                      height: 22,
                      decoration: const BoxDecoration(
                        color: archPink,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        CupertinoIcons.play_fill,
                        color: Colors.white,
                        size: 10,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              crate.album,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: playing ? archPink : scheme.onSurface,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '${crate.tracks.length} '
              '${crate.tracks.length == 1 ? 'track' : 'tracks'}',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Loose tracks: the dated ledger half. Albums live on the shelf, so
  /// this stays short and scannable.
  Widget _filed(
    BuildContext context,
    List<CatalogItem> tracks,
    Song? current,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Expanded(
                child: Text(
                  'Tracks',
                  style: TextStyle(
                    fontFamily: 'ArchSerif',
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.4,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              Text(
                '${tracks.length}',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
        for (final t in tracks) _trackRow(context, t, current),
      ],
    );
  }

  Widget _trackRow(
      BuildContext context, CatalogItem item, Song? current) {
    final scheme = Theme.of(context).colorScheme;
    final playing = current != null &&
        item.song != null &&
        current.id == item.song!.id;
    final selected = _selected.contains(item.id);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      child: Material(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _selecting ? _toggle(item) : _play([item], item),
          onLongPress: () => _openItemMenu(item),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                Stack(
                  children: [
                    _art(context, item, 52, 12),
                    if (_selecting)
                      Positioned.fill(
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            color: selected
                                ? archPink.withValues(alpha: 0.35)
                                : Colors.black.withValues(alpha: 0.25),
                          ),
                          child: selected
                              ? const Icon(
                                  CupertinoIcons.checkmark,
                                  color: Colors.white,
                                  size: 20,
                                )
                              : null,
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: playing ? archPink : scheme.onSurface,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _subtitle(item),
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
                if (item.badge.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  _badge(context, item.badge),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _selectionBar(BuildContext context, List<CatalogItem> items) {
    final scheme = Theme.of(context).colorScheme;
    final dark = isDarkGlass(context);
    final count = _selected.length;
    return LiquidGlassLens(
      style: ArchGlass.capsule(radius: 30, dark: dark),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                count == 0 ? 'Select items' : '$count selected',
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            _barAction(
              context,
              CupertinoIcons.eye_slash,
              'Hide',
              count == 0 ? null : () => _hideSelected(items),
            ),
            const SizedBox(width: 4),
            _barAction(
              context,
              CupertinoIcons.arrow_down_circle,
              'Re-pull',
              count == 0 ? null : () => _repullSelected(items),
            ),
            const SizedBox(width: 4),
            GestureDetector(
              onTap: () => setState(() {
                _selecting = false;
                _selected.clear();
              }),
              child: SizedBox(
                width: 36,
                height: 36,
                child: Center(
                  child: Icon(
                    CupertinoIcons.xmark,
                    color: scheme.onSurfaceVariant,
                    size: 16,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _barAction(
    BuildContext context,
    IconData icon,
    String label,
    VoidCallback? onTap,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final on = onTap != null;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.surface.withValues(alpha: on ? 0.55 : 0.2),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 14,
              color: on ? scheme.onSurface : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                color: on ? scheme.onSurface : scheme.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _toggle(CatalogItem item) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!_selected.remove(item.id)) _selected.add(item.id);
    });
  }

  Widget _check(BuildContext context) {
    return Container(
      width: 22,
      height: 22,
      decoration: const BoxDecoration(
        color: archPink,
        shape: BoxShape.circle,
      ),
      child: const Icon(
        CupertinoIcons.checkmark,
        color: Colors.white,
        size: 12,
      ),
    );
  }

  Widget _badge(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: 9.5,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  String _subtitle(CatalogItem item) {
    final parts = <String>[
      if (item.artist.trim().isNotEmpty) item.artist.trim(),
      if (item.provider.trim().isNotEmpty) item.provider.trim(),
      if (item.landedMs > 0) _date(item.landedMs),
    ];
    if (parts.isEmpty) return 'Pulled earlier';
    return parts.join('  ·  ');
  }

  Widget _art(
      BuildContext context, CatalogItem item, double size, double radius) {
    final song = item.song;
    if (song != null) {
      return FileArtImage(
        path: song.path,
        albumId: song.albumId,
        size: size,
        radius: radius,
        fill: size == double.infinity,
        // Fresh pulls land without embedded art often enough; the
        // ledger's cover keeps the catalog from going grey.
        remoteUrl: item.art,
      );
    }
    if (item.art.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: CachedNetworkImage(
          imageUrl: item.art,
          width: size,
          height: size,
          fit: BoxFit.cover,
          memCacheWidth: (size.isFinite ? size * 2 : 600).round(),
          memCacheHeight: (size.isFinite ? size * 2 : 600).round(),
          errorWidget: (ctx, _, _) => _artFallback(ctx, size, radius),
        ),
      );
    }
    return _artFallback(context, size, radius);
  }

  Widget _artFallback(BuildContext context, double size, double radius) {
    final scheme = Theme.of(context).colorScheme;
    final box = size.isFinite
        ? SizedBox(width: size, height: size)
        : const SizedBox.expand();
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: box,
    );
  }

  Widget _note(BuildContext context, CatalogView view) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
      child: GestureDetector(
        onTap: () async {
          await ref.read(catalogHiddenProvider.notifier).restoreAll();
          if (mounted) _toast('Hidden rows restored');
        },
        child: Row(
          children: [
            Icon(CupertinoIcons.eye,
                color: scheme.onSurfaceVariant, size: 15),
            const SizedBox(width: 8),
            Text(
              '${view.hidden} hidden  ·  Restore',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _emptyState(BuildContext context, CatalogView view) {
    final scheme = Theme.of(context).colorScheme;
    if (view.loading) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 40, 20, 0),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                color: archPink,
                strokeWidth: 2,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              'Reading your Needle folder',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 14,
              ),
            ),
          ],
        ),
      );
    }
    if (view.error != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 40, 20, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Could not read the library.',
              style: TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'The catalog reads MediaStore, so it needs the library scan to finish.',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 14,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 14),
            GestureDetector(
              onTap: () => ref.invalidate(songsProvider),
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  'Try again',
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 40, 20, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Nothing filed yet.',
            style: TextStyle(
              fontFamily: 'ArchSerif',
              fontSize: 24,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Every pull files here with its date, provider and quality. '
            'This page reads Music/Needle on your phone, so pulls from '
            'before a reinstall show up too.',
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: 14,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------
// Formatting
// -----------------------------------------------------------------

const _months = [
  'JAN', 'FEB', 'MAR', 'APR', 'MAY', 'JUN',
  'JUL', 'AUG', 'SEP', 'OCT', 'NOV', 'DEC',
];

String _date(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${_months[d.month - 1]} ${d.day.toString().padLeft(2, '0')}';
}

String _fmtBytes(int b) {
  if (b <= 0) return '—';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  final text = v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
  return '$text ${units[i]}';
}
