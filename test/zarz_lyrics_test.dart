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
            'artist_name': 'The Weeknd',
            'duration_in_millis': 200000,
          },
        },
        'b2': {
          'attributes': {
            'name': 'Blinding Lights',
            'artist_name': 'The Weeknd',
            'duration_in_millis': 240000,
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
          'artist_name': 'The Weeknd',
          'duration_in_millis': 200000,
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
