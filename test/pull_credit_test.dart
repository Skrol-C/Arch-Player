import 'package:flutter_test/flutter_test.dart';

import 'package:arch_player/features/needle/pull.dart';

/// Parser contract: the track's OWN artists win, page/query
/// context is the caller's fallback. Shape-tolerant across
/// provider envelopes; empty means "nothing usable", never throws.
void main() {
  test('list of strings joins', () {
    expect(
      resolvedArtistsOf({
        'available': true,
        'track_id': 't1',
        'artists': ['Drake', '21 Savage'],
      }),
      'Drake, 21 Savage',
    );
  });

  test('list of name maps joins', () {
    expect(
      resolvedArtistsOf({
        'available': true,
        'artists': [
          {'name': 'A\$AP Rocky'},
          {'name': 'Playboi Carti'},
        ],
      }),
      'A\$AP Rocky, Playboi Carti',
    );
  });

  test('contributors honored', () {
    expect(
      resolvedArtistsOf({
        'contributors': [
          {'name': 'Drake', 'role': 'Main'},
          {'name': 'J. Cole', 'role': 'Featured'},
        ],
      }),
      'Drake, J. Cole',
    );
  });

  test('plain artist string passes through', () {
    expect(resolvedArtistsOf({'artist': 'Drake'}), 'Drake');
  });

  test('artist list beats single string', () {
    expect(
      resolvedArtistsOf({
        'artists': ['Drake', 'Tems'],
        'artist': 'Drake',
      }),
      'Drake, Tems',
    );
  });

  test('missing credit is empty, keys logged by caller', () {
    expect(resolvedArtistsOf({'available': true, 'track_id': 't1'}), '');
    expect(resolvedArtistsOf('garbage'), '');
    expect(resolvedArtistsOf(null), '');
  });

  test('blank entries skipped', () {
    expect(
      resolvedArtistsOf({
        'artists': ['  ', 'Drake', ''],
      }),
      'Drake',
    );
  });
}
