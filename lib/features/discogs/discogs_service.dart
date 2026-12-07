import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/log.dart';
import '../../core/secrets.local.dart' as secrets;

/// Discogs lane: the deepest music database we have access to.
/// Artists get real bios and portraits, releases get genres, styles,
/// labels, catalogue numbers and pressing facts, labels get their
/// own artwork and profile copy.
///
/// Access rules that shape this file (from their docs):
/// - A unique User-Agent is mandatory; a generic one can be silently
///   blocked.
/// - Unauthenticated use is being retired (Dec 2026): a token is the
///   only supported path.
/// - 60 requests/minute authenticated, moving 60s window, and their
///   headers tell us what is left. We throttle locally rather than
///   discover a 429.
/// - Image URLs are auth-only.
///
/// Token resolution: user-set (Settings) wins, then the build-time
/// secret. Empty = the lane is completely dormant: no requests, no
/// errors, every getter returns null.
class Discogs {
  static const _ua =
      'ArchPlayer/1.0 +https://github.com/Skrol-C/arch-player';
  static const _base = 'https://api.discogs.com';

  /// Plaintext media type: profiles and notes come back without
  /// Discogs markup ([b], [a=Artist]) so they can be rendered as-is.
  static const _accept = 'application/vnd.discogs.v2.plaintext+json';

  static const _tokenKey = 'arch.discogsToken';

  static String? _cached;
  static DateTime _lastCall = DateTime.fromMillisecondsSinceEpoch(0);
  static int _remaining = 60;

  /// Minimum gap between calls: 60/min is 1s; 1.1s leaves headroom
  /// for their moving average.
  static const _minGap = Duration(milliseconds: 1100);

  /// Runs `fn` once if the token exists. Public so callers can
  /// gate whole code paths without doing their own check.
  static Future<bool> enabled() async => (await _authHeader()) != null;

  /// Authorization header value, in priority order:
  /// 1. token pasted in Settings (the open-source-safe path),
  /// 2. bundled personal token,
  /// 3. bundled consumer key + secret — enough for the high rate
  ///    tier and image URLs, just not user-scoped data.
  /// Null = lane dormant.
  static Future<String?> _authHeader() async {
    final cachedAuth = _cached;
    if (cachedAuth != null) return cachedAuth.isEmpty ? null : cachedAuth;
    try {
      final prefs = await SharedPreferences.getInstance();
      final user = prefs.getString(_tokenKey)?.trim() ?? '';
      if (user.isNotEmpty) {
        _cached = 'Discogs token=$user';
        return _cached;
      }
    } catch (_) {}
    final token = secrets.discogsToken.trim();
    if (token.isNotEmpty && token != 'PASTE_KEY_HERE') {
      _cached = 'Discogs token=$token';
      return _cached;
    }
    final key = secrets.discogsConsumerKey.trim();
    final secret = secrets.discogsConsumerSecret.trim();
    if (key.isNotEmpty &&
        secret.isNotEmpty &&
        key != 'PASTE_KEY_HERE' &&
        secret != 'PASTE_KEY_HERE') {
      _cached = 'Discogs key=$key, secret=$secret';
      return _cached;
    }
    _cached = '';
    return null;
  }

  /// Store or clear the user's own token (Settings). Empty clears.
  static Future<void> setToken(String token) async {
    _cached = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenKey, token.trim());
    ArchLog.i(
        'discogs', token.trim().isEmpty ? 'token cleared' : 'token set');
  }

  static Future<String> currentToken() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_tokenKey)?.trim() ?? '';
    } catch (_) {
      return '';
    }
  }

  /// Throttled GET. Returns the decoded map, or null on any failure
  /// (never throws). Honours their remaining-count header: at zero
  /// we stop rather than get flagged.
  static Future<Map<String, dynamic>?> _get(
    String path, {
    Map<String, String>? query,
    Duration cacheTtl = const Duration(days: 30),
  }) async {
    final token = await _authHeader();
    if (token == null) return null;
    final uri = Uri.parse('$_base$path').replace(queryParameters: query);
    final cached = await _readCache(uri.toString(), cacheTtl);
    if (cached != null) return cached;
    if (_remaining <= 0) {
      ArchLog.w('discogs', 'rate window exhausted, skipping ${uri.path}');
      return null;
    }
    final since = DateTime.now().difference(_lastCall);
    if (since < _minGap) {
      await Future<void>.delayed(_minGap - since);
    }
    _lastCall = DateTime.now();
    try {
      final res = await http.get(uri, headers: {
        'Authorization': token,
        'User-Agent': _ua,
        'Accept': _accept,
      }).timeout(const Duration(seconds: 15));
      _remaining =
          int.tryParse(res.headers['x-discogs-ratelimit-remaining'] ?? '') ??
              _remaining;
      if (res.statusCode == 429) {
        _remaining = 0;
        ArchLog.w('discogs', '429 on ${uri.path}, backing off');
        return null;
      }
      if (res.statusCode != 200) {
        ArchLog.i('discogs', 'miss ${res.statusCode} on ${uri.path}');
        return null;
      }
      final body = jsonDecode(res.body);
      if (body is! Map<String, dynamic>) return null;
      await _writeCache(uri.toString(), body);
      return body;
    } catch (e) {
      ArchLog.w('discogs', 'failed ${uri.path}: $e');
      return null;
    }
  }

  // ---- Public lanes ------------------------------------------------

  /// Artist profile + portrait. Search-resolves the id first when we
  /// only have a display name.
  static Future<DiscogsArtist?> artist(String name) async {
    final id = await _artistId(name);
    if (id == null) return null;
    final m = await _get('/artists/$id');
    if (m == null) return null;
    return DiscogsArtist(
      id: id,
      name: (m['name'] as String?) ?? name,
      profile: _clean((m['profile'] as String?) ?? ''),
      imageUrl: _primaryImage(m),
      urls: _strings(m['urls']),
      members: [
        for (final x in (m['members'] as List?) ?? const [])
          if (x is Map) (x['name'] as String?) ?? '',
      ]..removeWhere((n) => n.isEmpty),
      nameVariations: _strings(m['namevariations']),
    );
  }

  /// Release facts: genres, styles, label, catalogue number,
  /// pressing facts, year, cover. Search-resolves by artist + album.
  static Future<DiscogsRelease?> release(String artist, String album,
      {String title = ''}) async {
    final id = await _releaseId(artist, album, title);
    if (id == null) return null;
    final m = await _get('/releases/$id');
    if (m == null) return null;
    final labels = [
      for (final l in (m['labels'] as List?) ?? const [])
        if (l is Map) (l['name'] as String?) ?? '',
    ]..removeWhere((n) => n.isEmpty);
    final catnos = [
      for (final l in (m['labels'] as List?) ?? const [])
        if (l is Map && ((l['catno'] as String?) ?? '').isNotEmpty)
          (l['catno'] as String?),
    ];
    final formats = [
      for (final f in (m['formats'] as List?) ?? const [])
        if (f is Map)
          [
            (f['name'] as String?) ?? '',
            ...((f['descriptions'] as List?) ?? const [])
                .map((d) => '$d'),
          ].where((s) => s.isNotEmpty).join(' · '),
    ];
    return DiscogsRelease(
      id: id,
      title: (m['title'] as String?) ?? album,
      year: (m['year'] as num?)?.toInt() ?? 0,
      released: (m['released'] as String?) ?? '',
      country: (m['country'] as String?) ?? '',
      genres: _strings(m['genres']),
      styles: _strings(m['styles']),
      labels: labels,
      catalogueNumber: catnos.isEmpty ? '' : (catnos.first ?? ''),
      formats: formats..removeWhere((f) => f.isEmpty),
      notes: _clean((m['notes'] as String?) ?? ''),
      imageUrl: _primaryImage(m),
      masterId: (m['master_id'] as num?)?.toInt(),
    );
  }

  /// Label profile + artwork. The label art is the whole point.
  static Future<DiscogsLabel?> label(String name) async {
    final id = await _labelId(name);
    if (id == null) return null;
    final m = await _get('/labels/$id');
    if (m == null) return null;
    return DiscogsLabel(
      id: id,
      name: (m['name'] as String?) ?? name,
      profile: _clean((m['profile'] as String?) ?? ''),
      imageUrl: _primaryImage(m),
      urls: _strings(m['urls']),
      sublabels: [
        for (final s in (m['sublabels'] as List?) ?? const [])
          if (s is Map) (s['name'] as String?) ?? '',
      ]..removeWhere((n) => n.isEmpty),
    );
  }

  /// One page of a label's catalogue. V1 uses page 1 sorted by year
  /// descending: the top deduped row is the label's latest release,
  /// and `items` feeds the hero counter with zero extra calls.
  /// (sort is undocumented on this endpoint but verified working.)
  static Future<DiscogsLabelPage?> labelReleases(
    int id, {
    int page = 1,
    int perPage = 100,
    bool newestFirst = true,
  }) async {
    final m = await _get('/labels/$id/releases', query: {
      'page': '$page',
      'per_page': '$perPage',
      'sort': 'year',
      'sort_order': newestFirst ? 'desc' : 'asc',
    });
    if (m == null) return null;
    final pag = m['pagination'];
    int items = 0, pages = 1, pg = page;
    if (pag is Map) {
      items = (pag['items'] as num?)?.toInt() ?? 0;
      pages = (pag['pages'] as num?)?.toInt() ?? 1;
      pg = (pag['page'] as num?)?.toInt() ?? page;
    }
    final rows = <DiscogsLabelRelease>[];
    for (final r in (m['releases'] as List?) ?? const []) {
      if (r is! Map) continue;
      final artist = ((r['artist'] as String?) ?? '').trim();
      final title = ((r['title'] as String?) ?? '').trim();
      if (artist.isEmpty || title.isEmpty) continue;
      rows.add(DiscogsLabelRelease(
        id: (r['id'] as num?)?.toInt() ?? 0,
        artist: _cleanArtistName(artist),
        title: title,
        year: (r['year'] as num?)?.toInt() ?? 0,
        catalogueNumber: ((r['catno'] as String?) ?? '').trim(),
        format: ((r['format'] as String?) ?? '').trim(),
        thumbUrl: (r['thumb'] as String?) ?? '',
      ));
    }
    return DiscogsLabelPage(
      releases: rows,
      page: pg,
      pages: pages,
      totalItems: items,
    );
  }

  /// Discogs decorates artist credit strings with `*` (name
  /// variations), ` (N)` disambiguation suffixes and long Featuring
  /// credit chains. Strip the decorations, keep the credit.
  static String _cleanArtistName(String raw) {
    var a = raw.trim();
    a = a.replaceAll(RegExp(r'\s*\*+\s*$'), '');
    a = a.replaceAll(RegExp(r'\s*\(\d+\)\s*$'), '');
    a = a.replaceAll(
        RegExp(r'\s+Featuring\s+', caseSensitive: false), ' feat. ');
    return a.trim();
  }

  // ---- Id resolution ----------------------------------------------

  static Future<int?> _artistId(String name) async {
    final m = await _get('/database/search', query: {
      'q': name,
      'type': 'artist',
      'per_page': '5',
    });
    return _pickId(m, 'artist', name);
  }

  static Future<int?> _labelId(String name) async {
    final m = await _get('/database/search', query: {
      'q': name,
      'type': 'label',
      'per_page': '5',
    });
    return _pickId(m, 'label', name);
  }

  static Future<int?> _releaseId(
      String artist, String album, String title) async {
    final want = album.trim().isEmpty ? title.trim() : album.trim();
    final m = await _get('/database/search', query: {
      if (artist.trim().isNotEmpty) 'artist': artist.trim(),
      if (want.isNotEmpty) 'release_title': want,
      'type': 'release',
      'per_page': '5',
    });
    return _pickId(m, 'release', want);
  }

  /// Best id from a search response: exact normalized title match
  /// wins, else the first hit. Search titles carry "Artist - Title",
  /// so we compare the trailing segment too.
  static int? _pickId(Map<String, dynamic>? m, String kind, String want) {
    final results = (m?['results'] as List?) ?? const [];
    if (results.isEmpty) return null;
    final target = _norm(want);
    int? first;
    for (final r in results) {
      if (r is! Map) continue;
      final id = (r['id'] as num?)?.toInt();
      if (id == null) continue;
      first ??= id;
      final t = _norm((r['title'] as String?) ?? '');
      if (target.isEmpty) return id;
      if (t == target ||
          t.endsWith(' - $target') ||
          t.contains(target) && target.length >= 4) {
        return id;
      }
    }
    return first;
  }

  // ---- Helpers ----------------------------------------------------

  static String? _primaryImage(Map m) {
    final images = (m['images'] as List?) ?? const [];
    String? first;
    for (final i in images) {
      if (i is! Map) continue;
      final url = (i['uri'] as String?) ?? '';
      if (url.isEmpty) continue;
      if (i['type'] == 'primary') return url;
      first ??= url;
    }
    return first;
  }

  static List<String> _strings(Object? v) =>
      [for (final s in (v as List?) ?? const []) if (s is String && s.trim().isNotEmpty) s.trim()];

  /// Discogs plaintext still leaves CRLF and stray markup.
  static String _clean(String s) => s
      .replaceAll('\r\n', '\n')
      .replaceAll(RegExp(r'\[/?(b|i|url)[^\]]*\]'), '')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  // ---- Cache ------------------------------------------------------

  static Future<Directory> _cacheDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/discogs');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static String _keyFor(String url) {
    var h = 0;
    for (final c in url.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return 'd$h';
  }

  static Future<Map<String, dynamic>?> _readCache(
      String url, Duration ttl) async {
    try {
      final file = File('${(await _cacheDir()).path}/${_keyFor(url)}.json');
      if (!await file.exists()) return null;
      final stat = await file.stat();
      if (DateTime.now().difference(stat.modified) > ttl) return null;
      final m = jsonDecode(await file.readAsString());
      return m is Map<String, dynamic> ? m : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeCache(
      String url, Map<String, dynamic> body) async {
    try {
      final file = File('${(await _cacheDir()).path}/${_keyFor(url)}.json');
      await file.writeAsString(jsonEncode(body));
    } catch (_) {}
  }
}

class DiscogsArtist {
  final int id;
  final String name;
  final String profile;
  final String? imageUrl;
  final List<String> urls;
  final List<String> members;
  final List<String> nameVariations;
  const DiscogsArtist({
    required this.id,
    required this.name,
    required this.profile,
    this.imageUrl,
    this.urls = const [],
    this.members = const [],
    this.nameVariations = const [],
  });
}

class DiscogsRelease {
  final int id;
  final String title;
  final int year;
  final String released;
  final String country;
  final List<String> genres;
  final List<String> styles;
  final List<String> labels;
  final String catalogueNumber;
  final List<String> formats;
  final String notes;
  final String? imageUrl;
  final int? masterId;
  const DiscogsRelease({
    required this.id,
    required this.title,
    required this.year,
    required this.released,
    required this.country,
    this.genres = const [],
    this.styles = const [],
    this.labels = const [],
    this.catalogueNumber = '',
    this.formats = const [],
    this.notes = '',
    this.imageUrl,
    this.masterId,
  });
}

class DiscogsLabel {
  final int id;
  final String name;
  final String profile;
  final String? imageUrl;
  final List<String> urls;
  final List<String> sublabels;
  const DiscogsLabel({
    required this.id,
    required this.name,
    required this.profile,
    this.imageUrl,
    this.urls = const [],
    this.sublabels = const [],
  });
}

/// One row of a label's catalogue: a record (album/single/EP),
/// not a song. Songs live inside its tracklist.
class DiscogsLabelRelease {
  final int id;
  final String artist;
  final String title;
  final int year;
  final String catalogueNumber;
  final String format;
  final String thumbUrl;
  const DiscogsLabelRelease({
    required this.id,
    required this.artist,
    required this.title,
    required this.year,
    required this.catalogueNumber,
    required this.format,
    required this.thumbUrl,
  });
}

/// One fetched page of a label's catalogue plus the pagination
/// totals the hero reads (no extra calls).
class DiscogsLabelPage {
  final List<DiscogsLabelRelease> releases;
  final int page;
  final int pages;
  final int totalItems;
  const DiscogsLabelPage({
    required this.releases,
    required this.page,
    required this.pages,
    required this.totalItems,
  });
}
