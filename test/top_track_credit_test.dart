import 'package:flutter_test/flutter_test.dart';

import 'package:arch_player/features/metadata/metadata_service.dart';

/// Display-side credit: TopTrack carries the track's OWN artists
/// from the lane, and the row only shows them when they add to
/// the page. Shape-tolerant, empty-safe, never throws.
void main() {
  test('deezer main plus featured join in order', () {
    final t = parseDzTopTrack({
      'rank': 1,
      'title': 'One Train',
      'duration': 381,
      'preview': 'https://x/y.mp3',
      'artist': {'name': 'A\$AP Rocky'},
      'contributors': [
        {'name': 'A\$AP Rocky', 'role': 'Main'},
        {'name': 'Kendrick Lamar', 'role': 'Featured'},
        {'name': 'Joey Bada\$\$', 'role': 'Featured'},
      ],
      'album': {'title': 'Long.Live.A\$AP', 'cover_xl': 'https://x/c.jpg'},
    }, 1, fallbackRank: 999999);
    expect(t.artist, 'A\$AP Rocky, Kendrick Lamar, Joey Bada\$\$');
    expect(t.contributors,
        ['A\$AP Rocky', 'Kendrick Lamar', 'Joey Bada\$\$']);
    expect(t.title, 'One Train');
    expect(t.creditLine('A\$AP Rocky'),
        'A\$AP Rocky, Kendrick Lamar, Joey Bada\$\$');
  });

  test('deezer solo artist credits itself', () {
    final t = parseDzTopTrack({
      'title': 'Solo',
      'artist': {'name': 'Drake'},
    }, 2, fallbackRank: 999998);
    expect(t.artist, 'Drake');
    // Same as the page: the row keeps its album subtitle.
    expect(t.creditLine('Drake'), '');
    expect(t.creditLine('drake'), '');
  });

  test('deezer missing names stay empty', () {
    final t = parseDzTopTrack({'title': 'Mystery'}, 3, fallbackRank: 999997);
    expect(t.artist, '');
    expect(t.contributors, isEmpty);
    expect(t.creditLine('Anyone'), '');
  });

  test('lastfm stamps the page artist explicitly', () {
    final t = parseLfmTopTrack({'name': 'One Train'}, 1, 'A\$AP Rocky', '');
    expect(t.artist, 'A\$AP Rocky');
    expect(t.creditLine('A\$AP Rocky'), '');
  });
}
