import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:arch_player/features/metadata/metadata_service.dart';

/// Zarz-LRC wire mapping: Apple first-party JSON -> LyricDoc with
/// house-format word timings, plus catalog pick scoring.
/// Fixtures mirror the provider shape (content/detail/endtime).
void main() {
  Map<String, Object?> payload(List<Object?> content,
      {String type = 'syllable', String plain = ''}) {
    return {
      'type': type,
      'plain': plain,
      'content': content,
    };
  }

  Map<String, Object?> line(int ts, List<Map<String, Object?>> words,
      {int? end}) {
    final m = <String, Object?>{
      'timestamp': ts,
      'text': words,
    };
    if (end != null) m['endtime'] = end;
    return m;
  }

  Map<String, Object?> word(String text, int s,
      {int? e, bool part = false}) {
    final m = <String, Object?>{
      'text': text,
      'timestamp': s,
      'part': part,
    };
    if (e != null) m['endtime'] = e;
    return m;
  }

  Map<String, Map<String, Object?>> resources() => {
        'a1': {
          'attributes': {
            'name': 'Blinding Lights',
            'artistName': 'The Weeknd',
            'durationInMillis': 200000,
          },
        },
        'b2': {
          'attributes': {
            'name': 'Blinding Lights',
            'artistName': 'The Weeknd',
            'durationInMillis': 240000,
          },
        },
      };

  List<dynamic> songList() => [
        {'id': 'a1'},
        {'id': 'b2'},
      ];

  test('word timings map with trailing spaces', () {
    final doc = zarzLyricsFromPayload(payload([
      line(1200, [
        word('Hello', 1200, e: 1500),
        word('world', 1500, e: 1900),
      ], end: 2000),
    ]));
    expect(doc.hasSynced, isTrue);
    expect(doc.hasWords, isTrue);
    expect(doc.syncedLrc, '[00:01.20]Hello world');
    final m = jsonDecode(doc.wordTimings!) as Map;
    final w = ((m['lines'] as List).first as Map)['w'] as List;
    expect(w.length, 2);
    expect(w[0], [1200, 1500, 'Hello ']);
    expect(w[1], [1500, 1900, 'world ']);
  });

  test('part pieces join without spaces', () {
    final doc = zarzLyricsFromPayload(payload([
      line(5000, [
        word('Hel', 5000, e: 5100, part: true),
        word('lo', 5100, e: 5300),
      ], end: 5400),
    ]));
    expect(doc.syncedLrc, '[00:05.00]Hello');
    final m = jsonDecode(doc.wordTimings!) as Map;
    final w = ((m['lines'] as List).first as Map)['w'] as List;
    expect(w.length, 1);
    expect(w[0][2], 'Hello ');
  });

  test('unsynced kind maps plain', () {
    final doc = zarzLyricsFromPayload(
        payload(const [], type: 'unsynced', plain: 'line one\nline two'));
    expect(doc.hasPlain, isTrue);
    expect(doc.hasSynced, isFalse);
    expect(doc.plain, 'line one\nline two');
  });

  test('background lines parenthesize for the sway path', () {
    final doc = zarzLyricsFromPayload(payload([
      line(1200, [word('Hello', 1200, e: 1500)], end: 2000),
    ]));
    expect(doc.hasWords, isTrue);
    // Backing content rides `backgroundLines` on the main line.
    final withBg = zarzLyricsFromPayload({
      'type': 'syllable',
      'content': [
        {
          'timestamp': 1200,
          'endtime': 2000,
          'text': [word('Hello', 1200, e: 1500)],
          'backgroundLines': [
            {
              'timestamp': 1300,
              'endtime': 1900,
              'text': [word('ooh', 1300, e: 1800)],
            },
          ],
        },
      ],
    });
    final m = jsonDecode(withBg.wordTimings!) as Map;
    final lines = (m['lines'] as List).map((l) => l as Map).toList();
    expect(lines.length, 2);
    final texts = [
      for (final l in lines)
        ((l['w'] as List).map((w) => (w as List)[2] as String).join())
          .trim(),
    ];
    expect(texts.any((t) => t.startsWith('(ooh')), isTrue);
    expect(withBg.syncedLrc, contains('(ooh)'));
  });

  test('translations attach by timestamp with lang tag', () {
    final doc = zarzLyricsFromPayload(
      {
        'type': 'syllable',
        'content': [
          line(1200, [word('Hello', 1200, e: 1500)], end: 2000),
          line(3000, [word('World', 3000, e: 3300)], end: 3600),
        ],
        'metadata': {
          'translations': [
            {
              'lang': 'es',
              'lines': [
                {'timestamp': 1250, 'text': 'Hola'},
                {'timestamp': 3050, 'text': 'Mundo'},
              ],
            },
          ],
        },
      },
      preferredLangs: const ['es'],
    );
    expect(doc.hasTranslation, isTrue);
    expect(doc.translationLang, 'es');
    expect(doc.translatedLrc, contains('Hola'));
    expect(doc.translatedLrc, contains('Mundo'));
  });

  test('translation prefers device language, drops mismatches', () {
    final far = zarzLyricsFromPayload(
      {
        'type': 'syllable',
        'content': [
          line(1200, [word('Hello', 1200, e: 1500)], end: 2000),
        ],
        'metadata': {
          'translations': [
            {
              'lang': 'fr',
              'lines': [
                {'timestamp': 1250, 'text': 'Bonjour'},
              ],
            },
            {
              'lang': 'es',
              'lines': [
                {'timestamp': 1250, 'text': 'Hola'},
              ],
            },
          ],
        },
      },
      preferredLangs: const ['es', 'fr'],
    );
    expect(far.translationLang, 'es');
    expect(far.translatedLrc, contains('Hola'));
  });

  test('empty and garbage miss', () {
    expect(zarzLyricsFromPayload({'type': 'syllable', 'content': []}).hasSynced,
        isFalse);
    expect(zarzLyricsFromPayload({'type': 'line'}).hasWords, isFalse);
  });

  test('catalog pick prefers duration match', () {
    expect(
      zarzPickSongId(songList(), resources(),
          title: 'Blinding Lights',
          artist: 'The Weeknd',
          durationSecs: 200),
      'a1',
    );
  });

  test('catalog pick falls back to title plus artist', () {
    expect(
      zarzPickSongId(songList(), resources(),
          title: 'Blinding Lights',
          artist: 'The Weeknd',
          durationSecs: 0),
      'a1',
    );
  });

  test('catalog pick prefers inline attributes over sparse resources', () {
    final inline = [
      {
        'id': 'a1',
        'attributes': {
          'name': 'Blinding Lights',
          'artistName': 'The Weeknd',
          'durationInMillis': 200000,
        },
      },
    ];
    expect(
      zarzPickSongId(inline, const {},
          title: 'Blinding Lights',
          artist: 'The Weeknd',
          durationSecs: 200),
      'a1',
    );
  });

  test('catalog pick rejects wrong artist and title', () {
    expect(
      zarzPickSongId(songList(), resources(),
          title: 'Blinding Lights', artist: 'Drake', durationSecs: 200),
      '',
    );
    expect(
      zarzPickSongId(songList(), resources(),
          title: 'Starboy', artist: 'The Weeknd', durationSecs: 200),
      '',
    );
  });
}
