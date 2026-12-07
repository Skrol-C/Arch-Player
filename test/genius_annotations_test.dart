import 'package:flutter_test/flutter_test.dart';

import 'package:arch_player/features/annotations/genius_service.dart';

/// Genius DOM walk + fragment matching. Fixtures mirror the API
/// shape (dom tag/children/attributes, referent fragment).
void main() {
  test('paragraph with emphasis and link', () {
    final blocks = parseGeniusBody({
      'tag': 'root',
      'children': [
        {
          'tag': 'p',
          'children': [
            'He is ',
            {
              'tag': 'em',
              'children': ['unsure']
            },
            ' whether ',
            {
              'tag': 'a',
              'attributes': {'href': 'https://genius.com/x'},
              'children': ['love']
            },
            ' endures.',
          ],
        },
      ],
    });
    expect(blocks.length, 5);
    expect((blocks[0] as AnnText).text, 'He is ');
    expect((blocks[1] as AnnText).italic, isTrue);
    expect((blocks[3] as AnnText).link, 'https://genius.com/x');
  });

  test('breaks split runs, unknown tags degrade to text', () {
    final blocks = parseGeniusBody({
      'tag': 'root',
      'children': [
        {
          'tag': 'p',
          'children': [
            'line one',
            {'tag': 'br'},
            'line two',
          ],
        },
        {
          'tag': 'weird-custom',
          'children': ['kept text'],
        },
      ],
    });
    expect(blocks.whereType<AnnBreak>(), isNotEmpty);
    expect(
        blocks.whereType<AnnText>().any((t) => t.text == 'kept text'), isTrue);
  });

  test('quotes and images become their own blocks', () {
    final blocks = parseGeniusBody({
      'tag': 'root',
      'children': [
        {
          'tag': 'blockquote',
          'children': ['quoted line'],
        },
        {
          'tag': 'img',
          'attributes': {'src': 'https://imgs.genius.com/x.jpg'},
        },
      ],
    });
    expect(blocks.whereType<AnnQuote>(), hasLength(1));
    final images = blocks.whereType<AnnImage>().toList();
    expect(images, hasLength(1));
    expect(images.first.src, 'https://imgs.genius.com/x.jpg');
  });

  test('query shapers split credits and versions', () {
    expect(geniusPrimaryArtist('A\$AP Rocky, Joe Fox, Kanye West'),
        'A\$AP Rocky');
    expect(geniusPrimaryArtist('Ellie Goulding & Juice WRLD'),
        'Ellie Goulding');
    expect(geniusPrimaryArtist('Drake feat. Tems'), 'Drake');
    expect(geniusPrimaryArtist('Beyoncé'), 'Beyoncé');
    expect(geniusStrippedTitle('You Da One (Album Version)'),
        'You Da One');
    expect(geniusStrippedTitle('Blinding Lights'), 'Blinding Lights');
    // Feature credits die in the query: they broke real searches.
    expect(geniusStrippedTitle('One Train (feat. Kendrick Lamar)'),
        'One Train');
    expect(geniusStrippedTitle('Jukebox Joints (feat. Joe Fox & Kanye West)'),
        'Jukebox Joints');
    expect(geniusStrippedTitle('Song feat. Someone'), 'Song');
  });

  test('fragments match their lyric line', () {
    final anns = [
      const SongAnnotation(
          fragment: 'Maybe you can show me how to love,', blocks: []),
      const SongAnnotation(fragment: 'No match here at all xyz', blocks: []),
    ];
    final lines = [
      'Maybe you can show me how to love,',
      "I said ooh I'm blinded by the lights",
    ];
    final m = matchAnnotationLines(lines, anns);
    expect(m[0], 0);
    expect(m.containsKey(1), isFalse);
  });

  test('serialization round-trips', () {
    const a = SongAnnotation(
      fragment: 'frag',
      blocks: [
        AnnText('hello ', bold: true),
        AnnBreak(),
        AnnQuote([AnnText('quoted')]),
        AnnImage('https://imgs.genius.com/x.jpg'),
      ],
      verified: true,
      url: 'https://genius.com/x',
    );
    final back = SongAnnotation.fromJson(a.toJson())!;
    expect(back.fragment, 'frag');
    expect(back.verified, isTrue);
    expect(back.blocks.length, 4);
    expect((back.blocks.first as AnnText).bold, isTrue);
  });
}
