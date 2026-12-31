import 'dart:math';

import 'package:daravel_s3/src/xml.dart';
import 'package:test/test.dart';

void main() {
  test('the blocks of a tag are those a regular expression finds', () {
    const pieces = [
      ...['<Key>', '</Key>', '<Key a="b">', '<Key\n>', '<Key', '</Key'],
      ...['<KeyCount>', '</KeyCount>', '<Keys/>', '<Key/>', '>', '<', ' '],
      ...['a', '&amp;', '&#65;', '\u00a0', '\u0085', '\ufeff'],
    ];
    var found = 0;
    for (var seed = 0; seed < 50000; seed++) {
      final random = Random(seed);
      final xml = [
        for (var i = random.nextInt(14); i > 0; i--)
          pieces[random.nextInt(pieces.length)],
      ].join();
      final blocks = [
        for (final match in RegExp(
          r'<Key(?:\s[^>]*)?>([\s\S]*?)</Key>',
        ).allMatches(xml))
          match[1]!,
      ];
      found += blocks.length;
      expect(xmlBlocks(xml, 'Key'), blocks, reason: '$seed: $xml');
      expect(xmlValues(xml, 'Key'), blocks.map(xmlUnescape));
      expect(xmlValue(xml, 'Key'), blocks.map(xmlUnescape).firstOrNull);
    }
    expect(found, greaterThan(5000));
  });

  test('tags without an end are read once, however many there are', () {
    // Some minutes when each is looked for to the end of the text.
    final watch = Stopwatch()..start();
    for (final part in ['<Key>', '<Key ', '<Key>a</Kex>']) {
      expect(xmlBlocks(part * 400000, 'Key'), isEmpty);
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
  });

  test('an answer is whole when its root ends and nothing follows it', () {
    for (final (xml, isWhole) in const [
      ('<?a?><A><B/></A>', true),
      ('<A></A >\n', true),
      ('<A></A\n> <!-- a --> <?a?>', true),
      ('<A/>', true),
      ('<A b="c" /> <!-- a -->', true),
      ('<A><B/>', false),
      ('<A></A', false),
      ('<A></A ', false),
      ('<A></AB>', false),
      ('<A></A><B/>', false),
      ('<A></A> a', false),
      ('<A/>a', false),
    ]) {
      expect(xmlRoot(xml), (name: 'A', isWhole: isWhole), reason: xml);
    }
  });

  test('what stands before the root is read once, however much it is', () {
    const parts = ['<?a?>', '<!--a-->', '<?a', '<!--a', ' ', '<'];
    final watch = Stopwatch()..start();
    for (final part in parts) {
      expect(xmlRoot('${part * 24}!'), isNull, reason: part);
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    for (final part in parts) {
      expect(xmlRoot('${part * 400000}!'), isNull, reason: part);
    }
    expect(xmlRoot('${'<?a?> <!-- <b> -->' * 400000}<Key/>'), (
      name: 'Key',
      isWhole: true,
    ));
    expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
  });
}
