import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models.dart';
import '../../core/motion.dart';
import '../../core/theme.dart';
import '../library/album_page.dart';
import '../library/library_providers.dart';
import '../library/song_row.dart' show FileArtImage;
import '../needle/catalog_store.dart';
import '../player/play_guarded.dart';
import '../player/player_providers.dart';
import '../shell/dock.dart';

/// Catalog: everything Needle has pulled, read from disk.
///
/// The page used to render a SharedPreferences ledger, so wiping the
/// app emptied it while the files stayed in shared Music. It now reads
/// MediaStore under the Needle root and layers the ledger on top for
/// provider, quality and pull time. Wipe the app and the catalog
/// rebuilds itself; the ledger only adds detail where it survived.
///
/// Structure: totals, search, a filter, a just-pulled rail, then
/// crates that open in place to show their tracks. Every row plays,
/// long-press gives actions, and hiding is reversible.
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
  final _search = TextEditingController();
  _Filter _filter = _Filter.all;
  _Sort _sort = _Sort.newest;
  String _query = '';

  /// Album key of the open crate. One at a time: two open crates on a
  /// phone means neither is readable.
  String? _expanded;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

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
      () => handler.playSong(song, songs.isEmpty ? [song] : songs),
    );
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  /// The library album for a crate, when one exists. Used by the
  /// long-press sheet so "Open album" is never a dead option.
  Album? _albumFor(CatalogItem item) {
    final target = item.albumKey.trim().toLowerCase();
    if (target.isEmpty) return null;
    for (final a in ref.read(albumsProvider)) {
      if (a.title.trim().toLowerCase() == target) return a;
    }
    return null;
  }

  Future<void> _hide(CatalogItem item) async {
    final messenger = ScaffoldMessenger.of(context);
    await ref.read(catalogHiddenProvider.notifier).hide(item.path);
    // A disk row has no record to remove; hiding the path is enough.
    if (!item.fromDisk) {
      await ref.read(catalogProvider.notifier).removeIds({item.id});
    }
    messenger.showSnackBar(
      const SnackBar(content: Text('Hidden from catalog')),
    );
  }

  Future<void> _menu(CatalogItem item) async {
    final scheme = Theme.of(context).colorScheme;
    final album = item.isAlbum ? _albumFor(item) : null;
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: scheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 10),
            _sheetRow(ctx, scheme, CupertinoIcons.play_fill, 'Play', 'play'),
            if (album != null)
              _sheetRow(ctx, scheme, CupertinoIcons.square_stack_3d_up,
                  'Open album', 'album'),
            _sheetRow(ctx, scheme, CupertinoIcons.eye_slash,
                'Hide from catalog', 'hide'),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'play':
        await _play([item], item);
      case 'album':
        if (album != null) {
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => AlbumPage(album: album)),
          );
        }
      case 'hide':
        await _hide(item);
    }
  }

  Widget _sheetRow(
    BuildContext ctx,
    ColorScheme scheme,
    IconData icon,
    String label,
    String value,
  ) {
    return ListTile(
      leading: Icon(icon, color: scheme.onSurface, size: 20),
      title: Text(
        label,
        style: TextStyle(color: scheme.onSurface, fontSize: 15),
      ),
      onTap: () => Navigator.pop(ctx, value),
    );
  }

  // ---------------------------------------------------------------
  // Derivation
  // ---------------------------------------------------------------

  List<CatalogItem> _apply(List<CatalogItem> items) {
    final q = _query.toLowerCase();
    final out = [
      for (final i in items)
        if (_matches(i, q)) i,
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

  bool _matches(CatalogItem i, String q) {
    if (_filter == _Filter.albums && !i.isAlbum) return false;
    if (_filter == _Filter.tracks && i.isAlbum) return false;
    if (q.isEmpty) return true;
    return i.title.toLowerCase().contains(q) ||
        i.artist.toLowerCase().contains(q) ||
        i.album.toLowerCase().contains(q) ||
        i.provider.toLowerCase().contains(q);
  }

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

  List<_Row> _rows(
    CatalogView view,
    List<({String album, List<CatalogItem> tracks})> crates,
    List<CatalogItem> tracks,
  ) {
    final rows = <_Row>[];
    if (crates.isNotEmpty) {
      rows.add(_SectionRow('Albums', '${crates.length}'));
      for (final c in crates) {
        rows.add(_CrateRow(c.album, c.tracks));
      }
    }
    if (tracks.isNotEmpty) {
      rows.add(_SectionRow('Tracks', '${tracks.length}'));
      for (final t in tracks) {
        rows.add(_TrackRow(t));
      }
    }
    if (view.hidden > 0) {
      rows.add(_NoteRow('${view.hidden} hidden'));
    }
    return rows;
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
    final rows = _rows(view, crates, tracks);

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: Stack(
        children: [
          DockScrollReporter(
            // Pull to rescan: the catalog reads MediaStore, so a file
            // added outside the app (or a folder the scan missed)
            // needs a way back in without a restart.
            child: RefreshIndicator(
              color: archPink,
              onRefresh: () async {
                ref.invalidate(songsProvider);
                try {
                  await ref.read(songsProvider.future);
                } catch (_) {}
              },
              child: CustomScrollView(
                // Always scrollable so pull-to-refresh works even when
                // the catalog is short or empty.
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                const SliverToBoxAdapter(child: SizedBox(height: 64)),
                SliverToBoxAdapter(child: _header(context)),
                if (view.items.isEmpty)
                  SliverToBoxAdapter(child: _emptyState(context, view))
                else ...[
                  SliverToBoxAdapter(
                      child: _totals(context, view, sizes)),
                  SliverToBoxAdapter(child: _searchField(context)),
                  SliverToBoxAdapter(child: _filterBar(context)),
                  if (_query.isEmpty)
                    SliverToBoxAdapter(
                        child: _rail(context, view, current)),
                  if (rows.isEmpty)
                    SliverToBoxAdapter(child: _noMatches(context))
                  else
                    SliverList.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, i) {
                        final r = rows[i];
                        return switch (r) {
                          _SectionRow(:final label, :final trailing) =>
                            _sectionHeader(context, label, trailing),
                          _CrateRow(:final album, :final tracks) =>
                            _crate(context, album, tracks, current),
                          _TrackRow(:final item) =>
                            _trackCard(context, item, current),
                          _NoteRow(:final text) => _note(context, text),
                        };
                      },
                    ),
                ],
                const SliverToBoxAdapter(child: SizedBox(height: 140)),
                ],
              ),
            ),
          ),
          const NowPlayingDock(),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Row(
        children: [
          GestureDetector(
            onTap: () => Navigator.of(context).maybePop(),
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Icon(
                CupertinoIcons.chevron_left,
                color: scheme.onSurface,
                size: 20,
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
          PopupMenuButton<_Sort>(
            initialValue: _sort,
            onSelected: (v) => setState(() => _sort = v),
            color: scheme.surfaceContainerHighest,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            itemBuilder: (_) => const [
              PopupMenuItem(value: _Sort.newest, child: Text('Newest first')),
              PopupMenuItem(value: _Sort.oldest, child: Text('Oldest first')),
              PopupMenuItem(value: _Sort.az, child: Text('A to Z')),
              PopupMenuItem(value: _Sort.za, child: Text('Z to A')),
            ],
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Icon(
                CupertinoIcons.arrow_up_arrow_down,
                color: scheme.onSurface,
                size: 18,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _totals(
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
    // "≈" when some rows have no measurable size: a total that
    // silently undercounts is worse than one that admits it.
    final disk = known == 0
        ? '—'
        : '${unknown > 0 ? '≈' : ''}${_fmtBytes(known)}';
    final stats = <(String, String)>[
      ('PULLS', '${view.pulls}'),
      ('ALBUMS', '${view.albumCount}'),
      ('TRACKS', '${view.trackCount}'),
      ('ON DISK', disk),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
      child: Row(
        children: [
          for (var i = 0; i < stats.length; i++) ...[
            if (i > 0)
              Container(
                width: 0.5,
                height: 34,
                color: scheme.onSurface.withValues(alpha: 0.10),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    stats[i].$2,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    stats[i].$1,
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _searchField(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
      // Pinned height + clipped container: an unclipped field paints
      // outside the rounded pill once the hint or a suffix appears.
      child: SizedBox(
        height: 44,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: TextField(
            controller: _search,
            onChanged: (v) => setState(() => _query = v.trim()),
            textInputAction: TextInputAction.search,
            style: TextStyle(color: scheme.onSurface, fontSize: 15),
            decoration: InputDecoration(
              hintText: 'Search pulls',
              hintStyle: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 15,
              ),
              prefixIcon: Icon(
                CupertinoIcons.search,
                color: scheme.onSurfaceVariant,
                size: 19,
              ),
              suffixIcon: _query.isEmpty
                  ? null
                  : GestureDetector(
                      onTap: () {
                        _search.clear();
                        setState(() => _query = '');
                      },
                      child: Icon(
                        CupertinoIcons.xmark_circle_fill,
                        color: scheme.onSurfaceVariant,
                        size: 17,
                      ),
                    ),
              filled: true,
              fillColor: scheme.surfaceContainerHighest,
              border: InputBorder.none,
              contentPadding: const EdgeInsets.symmetric(vertical: 12),
            ),
          ),
        ),
      ),
    );
  }

  Widget _filterBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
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

  Widget _rail(BuildContext context, CatalogView view, Song? current) {
    final scheme = Theme.of(context).colorScheme;
    final recent = view.items.take(8).toList();
    if (recent.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 10),
          child: Text(
            'JUST PULLED',
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.2,
            ),
          ),
        ),
        SizedBox(
          height: 118,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            itemCount: recent.length,
            separatorBuilder: (_, _) => const SizedBox(width: 12),
            itemBuilder: (_, i) => _railTile(context, recent[i], current),
          ),
        ),
      ],
    );
  }

  Widget _railTile(BuildContext context, CatalogItem item, Song? current) {
    final scheme = Theme.of(context).colorScheme;
    final playing = current != null &&
        item.song != null &&
        current.id == item.song!.id;
    return GestureDetector(
      onTap: () => _play([item], item),
      onLongPress: () => _menu(item),
      child: SizedBox(
        width: 96,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                _art(context, item, 96, 14),
                Positioned(
                  left: 6,
                  bottom: 6,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _ago(item.landedMs),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                if (playing)
                  Positioned(
                    right: 6,
                    top: 6,
                    child: Container(
                      width: 18,
                      height: 18,
                      decoration: const BoxDecoration(
                        color: archPink,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        CupertinoIcons.play_fill,
                        color: Colors.white,
                        size: 9,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: playing ? archPink : scheme.onSurface,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionHeader(
      BuildContext context, String label, String? trailing) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontFamily: 'ArchSerif',
                fontSize: 22,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
                color: scheme.onSurface,
              ),
            ),
          ),
          if (trailing != null)
            Text(
              trailing,
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 12,
              ),
            ),
        ],
      ),
    );
  }

  Widget _crate(
    BuildContext context,
    String album,
    List<CatalogItem> tracks,
    Song? current,
  ) {
    final expanded = _expanded == album;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      child: _CrateCard(
        album: album,
        tracks: tracks,
        expanded: expanded,
        current: current,
        onToggle: () =>
            setState(() => _expanded = expanded ? null : album),
        onPlayAll: () => _play(tracks, tracks.first),
        onPlay: (item) => _play(tracks, item),
        onLongPress: _menu,
        art: (item, size, radius) => _art(context, item, size, radius),
      ),
    );
  }

  Widget _trackCard(
      BuildContext context, CatalogItem item, Song? current) {
    final scheme = Theme.of(context).colorScheme;
    final playing = current != null &&
        item.song != null &&
        current.id == item.song!.id;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      // Material carries the surface so the ink splash paints ON the
      // card. A coloured Container under an InkWell hides it.
      child: Material(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _play([item], item),
          onLongPress: () => _menu(item),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                _art(context, item, 52, 12),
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

  /// Artist, then provider and date when known. Disk rows say
  /// "Pulled earlier" instead of inventing a provider.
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
          memCacheWidth: (size * 2).round(),
          memCacheHeight: (size * 2).round(),
          errorWidget: (ctx, _, _) => _artFallback(ctx, size, radius),
        ),
      );
    }
    return _artFallback(context, size, radius);
  }

  Widget _artFallback(BuildContext context, double size, double radius) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Icon(
        CupertinoIcons.music_note,
        color: scheme.onSurfaceVariant,
        size: size * 0.34,
      ),
    );
  }

  Widget _note(BuildContext context, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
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
              '$text  ·  Restore',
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

  Widget _noMatches(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 0),
      child: Text(
        'Nothing matches "$_query".',
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: 14,
          height: 1.5,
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
// Rows
// -----------------------------------------------------------------

sealed class _Row {
  const _Row();
}

class _SectionRow extends _Row {
  final String label;
  final String? trailing;
  const _SectionRow(this.label, [this.trailing]);
}

class _CrateRow extends _Row {
  final String album;
  final List<CatalogItem> tracks;
  const _CrateRow(this.album, this.tracks);
}

class _TrackRow extends _Row {
  final CatalogItem item;
  const _TrackRow(this.item);
}

class _NoteRow extends _Row {
  final String text;
  const _NoteRow(this.text);
}

/// A crate: an album that opens in place to show its tracks. The
/// header stays put while the body grows, so the tap always answers
/// where the finger is.
class _CrateCard extends StatelessWidget {
  final String album;
  final List<CatalogItem> tracks;
  final bool expanded;
  final Song? current;
  final VoidCallback onToggle;
  final VoidCallback onPlayAll;
  final void Function(CatalogItem) onPlay;
  final void Function(CatalogItem) onLongPress;
  final Widget Function(CatalogItem, double, double) art;

  const _CrateCard({
    required this.album,
    required this.tracks,
    required this.expanded,
    required this.current,
    required this.onToggle,
    required this.onPlayAll,
    required this.onPlay,
    required this.onLongPress,
    required this.art,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final first = tracks.first;
    final badge = first.badge;
    final when = first.landedMs > 0 ? _date(first.landedMs) : '';
    final meta = [
      '${tracks.length} ${tracks.length == 1 ? 'track' : 'tracks'}',
      if (badge.isNotEmpty) badge,
      if (when.isNotEmpty) when,
    ].join('  ·  ');

    return Material(
      color: scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          InkWell(
            onTap: onToggle,
            onLongPress: () => onLongPress(first),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  art(first, 64, 12),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          album,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: scheme.onSurface,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          meta,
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
                  GestureDetector(
                    onTap: onPlayAll,
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: const BoxDecoration(
                        color: archPink,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        CupertinoIcons.play_fill,
                        color: Colors.white,
                        size: 13,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: expanded ? 0.25 : 0,
                    duration: Motion.reduced(context)
                        ? Duration.zero
                        : Motion.feedback,
                    curve: Motion.settle,
                    child: Icon(
                      CupertinoIcons.chevron_right,
                      color: scheme.onSurfaceVariant,
                      size: 16,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration:
                Motion.reduced(context) ? Duration.zero : Motion.stateChange,
            curve: Motion.arrival,
            alignment: Alignment.topCenter,
            child: expanded
                ? Column(
                    children: [
                      Container(
                        height: 0.5,
                        margin: const EdgeInsets.symmetric(horizontal: 12),
                        color: scheme.onSurface.withValues(alpha: 0.08),
                      ),
                      for (final t in tracks)
                        _CrateTrack(
                          item: t,
                          playing: current != null &&
                              t.song != null &&
                              current!.id == t.song!.id,
                          onTap: () => onPlay(t),
                          onLongPress: () => onLongPress(t),
                        ),
                      const SizedBox(height: 6),
                    ],
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

class _CrateTrack extends StatelessWidget {
  final CatalogItem item;
  final bool playing;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _CrateTrack({
    required this.item,
    required this.playing,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
        child: Row(
          children: [
            Icon(
              playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
              color: playing ? archPink : scheme.onSurfaceVariant,
              size: 12,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: playing ? archPink : scheme.onSurface,
                  fontSize: 13.5,
                  fontWeight: playing ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
            ),
            if (item.badge.isNotEmpty)
              Text(
                item.badge,
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4,
                ),
              ),
          ],
        ),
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

String _ago(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.now().difference(
    DateTime.fromMillisecondsSinceEpoch(ms),
  );
  if (d.inMinutes < 1) return 'now';
  if (d.inMinutes < 60) return '${d.inMinutes}m';
  if (d.inHours < 24) return '${d.inHours}h';
  if (d.inDays < 7) return '${d.inDays}d';
  return '${d.inDays ~/ 7}w';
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
