import 'package:arch_player/features/player/play_source.dart';
import 'package:arch_player/features/search/recent_searches.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The two roundout features that carry branching worth pinning down:
/// what a search history entry remembers, and what a play source says
/// it is.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('play source', () {
    test('names the context it was built from', () {
      expect(PlaySource.album('Currents').kindWord, 'album');
      expect(PlaySource.playlist('Late Night Drive').kindWord, 'playlist');
      expect(PlaySource.artist('Kendrick Lamar').kindWord, 'artist');
      expect(PlaySource.catalog.kindWord, 'catalog');
    });

    test('two sources are equal only on kind, label and id', () {
      expect(PlaySource.album('Currents'), PlaySource.album('Currents'));
      expect(PlaySource.album('Currents'), isNot(PlaySource.album('Lonerism')));
      expect(
        PlaySource.album('Currents'),
        isNot(PlaySource.playlist('Currents')),
      );
    });

    test('setting and clearing is observable', () async {
      PlaySources.set(PlaySource.album('Currents'));
      expect(PlaySources.current.value?.label, 'Currents');
      PlaySources.set(null);
      expect(PlaySources.current.value, isNull);
    });
  });

  group('recent searches', () {
    Future<ProviderContainer> boot() async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      c.read(recentSearchesProvider);
      await Future<void>.delayed(Duration.zero);
      return c;
    }

    RecentSearch entry(String q, {String filter = 'all', String art = ''}) =>
        RecentSearch(query: q, filter: filter, art: art);

    test('newest first, deduped by case, capped', () async {
      final c = await boot();
      final n = c.read(recentSearchesProvider.notifier);
      for (var i = 1; i <= RecentSearchesNotifier.cap + 2; i++) {
        await n.add(entry('query $i'));
      }
      expect(
        c.read(recentSearchesProvider),
        hasLength(RecentSearchesNotifier.cap),
      );
      expect(c.read(recentSearchesProvider).first.query, 'query 10');

      await n.add(entry('QUERY 5', filter: 'albums'));
      final rows = c.read(recentSearchesProvider);
      expect(rows.first.query, 'QUERY 5');
      // the repeat moves up and keeps the newer type
      expect(rows.first.filter, 'albums');
      expect(
        rows.where((r) => r.query.toLowerCase() == 'query 5'),
        hasLength(1),
      );
    });

    test('pasted links are not queries', () async {
      final c = await boot();
      await c
          .read(recentSearchesProvider.notifier)
          .add(entry('https://open.spotify.com/track/abc'));
      expect(c.read(recentSearchesProvider), isEmpty);
    });

    test('a card keeps the type and face of its top hit', () async {
      final c = await boot();
      await c.read(recentSearchesProvider.notifier).add(RecentSearch(
            query: 'currents',
            filter: 'albums',
            art: 'https://img/cover.jpg',
            kind: 'album',
            note: 'Tame Impala · 13 tracks',
          ));
      final row = c.read(recentSearchesProvider).single;
      expect(row.filter, 'albums');
      expect(row.art, isNotEmpty);
      expect(row.note, contains('Tame Impala'));
    });

    test('remove and clear', () async {
      final c = await boot();
      final n = c.read(recentSearchesProvider.notifier);
      await n.add(entry('kendrick'));
      await n.add(entry('sza'));
      await n.remove('KENDRICK');
      expect(c.read(recentSearchesProvider).single.query, 'sza');
      await n.clear();
      expect(c.read(recentSearchesProvider), isEmpty);
    });

    test('survives a restart with its type intact', () async {
      final c = await boot();
      await c
          .read(recentSearchesProvider.notifier)
          .add(entry('tame impala', filter: 'artists'));

      final again = await boot();
      final row = again.read(recentSearchesProvider).single;
      expect(row.query, 'tame impala');
      expect(row.filter, 'artists');
    });

    test('bare queries from an older install still load', () async {
      SharedPreferences.setMockInitialValues({
        'arch.search.recent': ['old query'],
      });
      final c = await boot();
      expect(c.read(recentSearchesProvider).single.query, 'old query');
    });
  });
}
