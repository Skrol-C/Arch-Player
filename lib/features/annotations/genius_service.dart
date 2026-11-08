import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../core/log.dart';
import '../../core/models.dart' show normTitle, artistsOverlap;
import '../../core/secrets.local.dart' as secrets;

// Genius client access token (user-supplied, gitignored). Empty =
// quiet lane: no calls, no errors, no annotations anywhere.
String get _geniusToken => secrets.geniusAccessToken;

/// One annotation: the lyric fragment it explains plus the body as
/// ordered blocks (paragraph runs, quotes, images), in source
/// order. Display-only; never embedded, never cached as lyrics.
class SongAnnotation {
  final String fragment;
  final List<AnnBlock> blocks;
  final bool verified;
  final String url;

  const SongAnnotation({
    required this.fragment,
    required this.blocks,
    this.verified = false,
    this.url = '',
  });

  Map<String, Object?> toJson() => {
        'fragment': fragment,
        'verified': verified,
        'url': url,
        'blocks': [for (final b in blocks) b.toJson()],
      };

  static SongAnnotation? fromJson(dynamic e) {
    try {
      if (e is! Map) return null;
      final blocks = <AnnBlock>[];
      for (final b in (e['blocks'] as List?) ?? const []) {
        final block = AnnBlock.fromJson(b);
        if (block != null) blocks.add(block);
      }
      final fragment = (e['fragment'] as String?) ?? '';
      if (fragment.trim().isEmpty || blocks.isEmpty) return null;
      return SongAnnotation(
        fragment: fragment,
        blocks: blocks,
        verified: e['verified'] == true,
        url: (e['url'] as String?) ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}

/// Annotation body block. Text runs carry inline styling; quotes
/// and images are their own rows. Unknown DOM tags degrade to
/// their text children, never an error.
abstract class AnnBlock {
  const AnnBlock();

  Map<String, Object?> toJson();

  static AnnBlock? fromJson(dynamic e) {
    try {
      if (e is! Map) return null;
      switch (e['t'] as String?) {
        case 'text':
          return AnnText(
            (e['x'] as String?) ?? '',
            bold: e['b'] == true,
            italic: e['i'] == true,
            link: e['l'] as String?,
          );
        case 'break':
          return const AnnBreak();
        case 'quote':
          return AnnQuote([
            for (final r in (e['r'] as List?) ?? const [])
              if (r is Map)
                AnnText(
                  (r['x'] as String?) ?? '',
                  bold: r['b'] == true,
                  italic: r['i'] == true,
                  link: r['l'] as String?,
                ),
          ]);
        case 'image':
          final src = (e['src'] as String?) ?? '';
          if (src.isEmpty) return null;
          return AnnImage(src);
        default:
          return null;
      }
    } catch (_) {
      return null;
    }
  }
}

class AnnText extends AnnBlock {
  final String text;
  final bool bold;
  final bool italic;
  final String? link;
  const AnnText(this.text,
      {this.bold = false, this.italic = false, this.link});

  @override
  Map<String, Object?> toJson() => {
        't': 'text',
        'x': text,
        if (bold) 'b': true,
        if (italic) 'i': true,
        if (link != null && link!.isNotEmpty) 'l': link,
      };
}

class AnnBreak extends AnnBlock {
  const AnnBreak();

  @override
  Map<String, Object?> toJson() => {'t': 'break'};
}

class AnnQuote extends AnnBlock {
  final List<AnnText> runs;
  const AnnQuote(this.runs);

  @override
  Map<String, Object?> toJson() => {
        't': 'quote',
        'r': [for (final r in runs) r.toJson()],
      };
}

class AnnImage extends AnnBlock {
  final String src;
  const AnnImage(this.src);

  @override
  Map<String, Object?> toJson() => {'t': 'image', 'src': src};
}

/// Genius annotation lane: search -> song -> referents, matched
/// per lyric line by the caller. Token-gated, cached per song,
/// never throws (misses are empty lists + one log line).
Future<List<SongAnnotation>> geniusAnnotationsFor({
  required String title,
  required String artist,
  required int durationSecs,
}) async {
  final token = _geniusToken.trim();
  if (token.isEmpty || token == 'PASTE_KEY_HERE') return const [];
  try {
    final id = await _geniusSongId(
      title: title,
      artist: artist,
      durationSecs: durationSecs,
      token: token,
    ).timeout(const Duration(seconds: 20));
    if (id.isEmpty) {
      ArchLog.i('genius', 'miss: no song for $artist - $title');
      return const [];
    }
    return await _geniusReferents(id, token, artist: artist, title: title)
        .timeout(const Duration(seconds: 20));
  } catch (e) {
    ArchLog.w('genius', 'lane failed for $artist - $title: $e');
    return const [];
  }
}

/// Primary artist credit: the first name before any collaboration
/// split (`,`, `&`, `x`, `feat.`, `featuring`, `with`). Search
/// backends match single artists far better than full credit
/// strings. Pure: unit-tested.
String geniusPrimaryArtist(String artist) {
  var a = artist.trim();
  for (final sep in [',', '&']) {
    final i = a.indexOf(sep);
    if (i > 0) a = a.substring(0, i).trim();
  }
  final m = RegExp(r'\s+(?:feat\.?|featuring|with|x)\s+', caseSensitive: false)
      .firstMatch(a);
  if (m != null) a = a.substring(0, m.start).trim();
  return a;
}

/// Strip trailing version markers AND feature credits: those are
/// the two things that most often break a search query. Parentheses
/// that are the actual title stay. Pure: unit-tested.
String geniusStrippedTitle(String title) {
  var t = title.trim();
  // Feature clauses: parenthesized/bracketed anywhere, then a
  // trailing bare form ("Song feat. X").
  t = t
      .replaceAll(
        RegExp(r'\s*[\(\[]\s*(feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]',
            caseSensitive: false),
        '',
      )
      .trim();
  final bare = RegExp(r'\s+(?:feat\.?|ft\.?|featuring)\s+.*$',
          caseSensitive: false)
      .firstMatch(t);
  if (bare != null) t = t.substring(0, bare.start).trim();
  // Trailing version markers: album versions, remasters, live.
  final m = RegExp(r'\s*[\(\[](.*?[\)\]])\s*$', caseSensitive: false)
      .firstMatch(t);
  if (m == null) return t;
  final inner = (m.group(1) ?? '').toLowerCase();
  if (!RegExp(
          r'version|remaster|live|demo|acoustic|single|edit\b|mix\b|dub|instrumental|karaoke|sped\s*up|slowed|reverb|anniversary|deluxe|expanded')
      .hasMatch(inner)) {
    return t;
  }
  return t.substring(0, m.start).trim();
}

Future<String> _geniusSongId({
  required String title,
  required String artist,
  required int durationSecs,
  required String token,
}) async {
  final primary = geniusPrimaryArtist(artist);
  final stripped = geniusStrippedTitle(title);
  // Rung order: most specific first, relaxing only on misses.
  // A LIST (not a map): identical keys used to collapse silently,
  // which is how the stripped rung vanished for feat.-titled songs.
  final rungs = <(String, String)>[
    if (primary.isNotEmpty && stripped.isNotEmpty)
      ('$stripped $primary', 'primary+stripped'),
    if (primary.isNotEmpty && title.trim().isNotEmpty)
      ('$title $primary', 'primary+full'),
    if (stripped != title.trim() && artist.trim().isNotEmpty)
      ('$stripped $artist', 'full+stripped'),
    if (title.trim().isNotEmpty && artist.trim().isNotEmpty)
      ('$title $artist', 'full+full'),
  ];
  final tried = <String>[];
  final seen = <String>{};
  for (final rung in rungs) {
    final q = rung.$1.trim();
    if (q.isEmpty || !seen.add(q)) continue;
    tried.add('${rung.$2}:"$q"');
    try {
      final res = await http.get(
        Uri.parse('https://api.genius.com/search').replace(queryParameters: {
          'q': q,
          'per_page': '5',
        }),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        ArchLog.w('genius', 'unauthorized (bad token)');
        return '';
      }
      if (res.statusCode != 200) continue;
      final hits =
          ((jsonDecode(res.body) as Map?)?['response'] as Map?)?['hits'];
      if (hits is! List) continue;
      String best = '';
      var bestScore = -1;
      for (final h in hits) {
        if (h is! Map || h['type'] != 'song') continue;
        final r = h['result'];
        if (r is! Map) continue;
        final id = (r['id']?.toString()) ?? '';
        if (id.isEmpty) continue;
        final name = (r['title'] as String?) ?? '';
        final an = (r['primary_artist'] as Map?)?['name'] as String? ??
            (r['artist_names'] as String?) ??
            '';
        if (normTitle(name) != normTitle(title)) continue;
        if (!artistsOverlap(an, artist)) continue;
        var score = 2;
        // Genius search carries no durations: title+artist is the match.
        if (score > bestScore) {
          bestScore = score;
          best = id;
        }
      }
      if (best.isNotEmpty) {
        if (rung.$2 != 'full+full') {
          ArchLog.i('genius', 'matched via ${rung.$2} rung');
        }
        return best;
      }
    } catch (_) {
      continue;
    }
  }
  ArchLog.i('genius', 'miss: no id (${tried.join(' | ')})');
  return '';
}

Future<List<SongAnnotation>> _geniusReferents(
  String songId,
  String token, {
  required String artist,
  required String title,
}) async {
  try {
    final res = await http.get(
      Uri.parse('https://api.genius.com/referents').replace(queryParameters: {
        'song_id': songId,
        'per_page': '50',
        'text_format': 'dom',
      }),
      headers: {'Authorization': 'Bearer $token'},
    ).timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) return const [];
    final refs = ((jsonDecode(res.body) as Map?)?['response'] as Map?)?['referents'];
    if (refs is! List) return const [];
    final out = <SongAnnotation>[];
    for (final r in refs) {
      if (r is! Map) continue;
      final fragment = (r['fragment'] as String?)?.trim() ?? '';
      final anns = (r['annotations'] as List?) ?? const [];
      if (fragment.isEmpty || anns.isEmpty) continue;
      final ann = anns.firstWhere((a) => a is Map, orElse: () => null);
      if (ann is! Map) continue;
      final blocks = parseGeniusBody((ann['body'] as Map?)?['dom']);
      if (blocks.isEmpty) continue;
      out.add(SongAnnotation(
        fragment: fragment,
        blocks: blocks,
        verified: ann['verified'] == true,
        url: (ann['url'] as String?) ?? (ann['share_url'] as String?) ?? '',
      ));
    }
    if (out.isNotEmpty) {
      ArchLog.i('genius', 'hit: ${out.length} annotations for $artist - $title');
    } else {
      ArchLog.i('genius', 'miss: no annotations for $artist - $title');
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// Genius annotation DOM -> ordered blocks. Paragraphs, line
/// breaks, emphasis, links, quotes, images; unknown tags degrade
/// to their text children. Pure: unit-tested.
List<AnnBlock> parseGeniusBody(dynamic dom) {
  final out = <AnnBlock>[];
  void run(String text, {bool bold = false, bool italic = false, String? link}) {
    if (text.isEmpty) return;
    out.add(AnnText(text, bold: bold, italic: italic, link: link));
  }

  void walk(dynamic node, {bool bold = false, bool italic = false, String? link}) {
    if (node is String) {
      run(node, bold: bold, italic: italic, link: link);
      return;
    }
    if (node is! Map) return;
    final tag = ((node['tag'] as String?) ?? '').toLowerCase();
    final attrs = node['attributes'] is Map ? node['attributes'] as Map : const {};
    final kids = node['children'] as List? ?? const [];
    switch (tag) {
      case 'br':
        out.add(const AnnBreak());
      case 'em':
      case 'i':
        for (final k in kids) {
          walk(k, bold: bold, italic: true, link: link);
        }
      case 'strong':
      case 'b':
        for (final k in kids) {
          walk(k, bold: true, italic: italic, link: link);
        }
      case 'a':
        final href = (attrs['href'] as String?) ?? '';
        for (final k in kids) {
          walk(k,
              bold: bold,
              italic: italic,
              link: href.startsWith('http') ? href : link);
        }
      case 'blockquote':
      case 'quote':
        final runs = <AnnText>[];
        void collect(dynamic n, {bool b = false, bool i = false, String? l}) {
          if (n is String) {
            if (n.isNotEmpty) runs.add(AnnText(n, bold: b, italic: i, link: l));
            return;
          }
          if (n is! Map) return;
          final t = ((n['tag'] as String?) ?? '').toLowerCase();
          if (t == 'br') {
            runs.add(const AnnText('\n'));
            return;
          }
          final na = n['attributes'] is Map ? n['attributes'] as Map : const {};
          final nl = t == 'a' ? ((na['href'] as String?) ?? l) : l;
          for (final k in (n['children'] as List?) ?? const []) {
            collect(k,
                b: b || t == 'strong' || t == 'b',
                i: i || t == 'em' || t == 'i',
                l: nl);
          }
        }

        for (final k in kids) {
          collect(k, l: link);
        }
        if (runs.any((r) => r.text.trim().isNotEmpty)) {
          out.add(AnnQuote(runs));
        }
      case 'img':
      case 'image':
        final src = (attrs['src'] as String?) ?? '';
        if (src.startsWith('http')) out.add(AnnImage(src));
      case 'root':
      case 'div':
      case 'p':
      case 'span':
        for (final k in kids) {
          walk(k, bold: bold, italic: italic, link: link);
        }
      default:
        for (final k in kids) {
          walk(k, bold: bold, italic: italic, link: link);
        }
    }
  }

  if (dom is Map) {
    for (final k in (dom['children'] as List?) ?? const []) {
      walk(k);
    }
  }
  // Collapse: drop leading/trailing breaks, squeeze repeats.
  final flat = <AnnBlock>[];
  for (final b in out) {
    if (b is AnnBreak && (flat.isEmpty || flat.last is AnnBreak)) continue;
    flat.add(b);
  }
  while (flat.isNotEmpty && flat.last is AnnBreak) {
    flat.removeLast();
  }
  return flat;
}

/// Match annotation fragments to lyric line indexes. Normalized
/// containment on the fragment's first substantial line; near
/// misses stay unmatched rather than wrong. Pure: unit-tested.
Map<int, int> matchAnnotationLines(
    List<String> lineTexts, List<SongAnnotation> annotations) {
  final norm = lineTexts.map(_normFrag).toList();
  final out = <int, int>{};
  for (var a = 0; a < annotations.length; a++) {
    final frag = annotations[a].fragment;
    final first = frag
        .split('\n')
        .map(_normFrag)
        .firstWhere((l) => l.length >= 10, orElse: () => '');
    if (first.isEmpty) continue;
    for (var i = 0; i < norm.length; i++) {
      if (out.containsKey(i)) continue;
      if (norm[i].contains(first) || first.contains(norm[i])) {
        if (norm[i].length >= 10 || first.length >= 10) {
          out[i] = a;
          break;
        }
      }
    }
  }
  return out;
}

String _normFrag(String s) =>
    s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9 ]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

/// Per-song annotation disk cache (versioned; stable content, no
/// expiry). Never throws.
Future<Directory> _geniusCacheDir() async {
  final base = await getApplicationDocumentsDirectory();
  final dir = Directory('${base.path}/genius_annotations');
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}

String geniusCacheKey(String title, String artist) {
  final raw = '${normTitle(title)}\x00${artist.toLowerCase().trim()}';
  var h = 0;
  for (final c in raw.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return 'g$h';
}

Future<List<SongAnnotation>> readGeniusCache(String key) async {
  try {
    final file = File('${(await _geniusCacheDir()).path}/$key.json');
    if (!await file.exists()) return const [];
    final m = jsonDecode(await file.readAsString()) as Map?;
    if (m == null || (m['v'] as num?)?.toInt() != 1) return const [];
    final out = <SongAnnotation>[];
    for (final e in (m['items'] as List?) ?? const []) {
      final a = SongAnnotation.fromJson(e);
      if (a != null) out.add(a);
    }
    return out;
  } catch (_) {
    return const [];
  }
}

Future<void> writeGeniusCache(String key, List<SongAnnotation> items) async {
  try {
    if (items.isEmpty) return;
    final file = File('${(await _geniusCacheDir()).path}/$key.json');
    await file.writeAsString(
      jsonEncode({
        'v': 1,
        'items': [for (final a in items) a.toJson()],
      }),
    );
  } catch (_) {}
}
