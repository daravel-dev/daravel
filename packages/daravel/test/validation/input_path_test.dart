import 'dart:math';

import 'package:daravel/src/validation/input_path.dart';
import 'package:test/test.dart';

/// The type the validator holds a place of the input in
/// (`lib/src/validation/input_path.dart`), on its own. That the validator
/// behaves as before with it is `input_path_differential_test.dart`.
void main() {
  group('PathSegment.canonicalIndex', () {
    test('reads the canonical form of an index, and nothing else', () {
      const indexes = {
        '0': 0,
        '1': 1,
        '9': 9,
        '10': 10,
        '123456': 123456,
        '9223372036854775807': 9223372036854775807,
      };
      const keys = [
        '',
        ' ',
        '01',
        '00',
        '-1',
        '-0',
        '+1',
        ' 1',
        '1 ',
        '1.0',
        '1.5',
        '1e3',
        '0x1',
        '0x10',
        'a',
        '1a',
        'a1',
        '*',
        '.',
        '١',
        '１',
        '9223372036854775808',
        '99999999999999999999999999',
      ];
      for (final MapEntry(key: text, value: index) in indexes.entries) {
        expect(PathSegment.canonicalIndex(text), index, reason: '"$text"');
      }
      for (final text in keys) {
        expect(PathSegment.canonicalIndex(text), -1, reason: '"$text"');
      }
    });

    test('answers as the index of a path segment always was', () {
      // What `ValidationContext.listIndex` computed before there was one
      // function for it.
      int? before(String segment, int length) {
        final index = int.tryParse(segment);
        return index != null &&
                index >= 0 &&
                index < length &&
                '$index' == segment
            ? index
            : null;
      }

      const alphabet = [
        '0',
        '1',
        '2',
        '9',
        '-',
        '+',
        ' ',
        '.',
        'x',
        'e',
        'a',
        '\t',
        '\n',
        '_',
      ];
      final random = Random(20261201);
      for (var i = 0; i < 200000; i++) {
        final text = [
          for (var n = random.nextInt(5); n > 0; n--)
            alphabet[random.nextInt(alphabet.length)],
        ].join();
        final length = random.nextInt(12);
        expect(
          PathSegment(text).indexIn(length),
          before(text, length),
          reason: '"$text" in a list of $length',
        );
      }
    });

    test('an element of a list is its index, written canonically', () {
      final segment = PathSegment.element(12);
      expect(segment.key, '12');
      expect(segment.index, 12);
      expect(segment.indexIn(13), 12);
      expect(segment.indexIn(12), isNull);
      expect(PathSegment('12').index, 12);
      expect(PathSegment('012').indexIn(100), isNull);
    });
  });

  group('InputPath', () {
    test('a written path has one segment for each part between dots', () {
      List<String> keys(String written) => [
        for (final segment in InputPath.parse(written).segments) segment.key,
      ];
      expect(keys('a'), ['a']);
      expect(keys('items.2.id'), ['items', '2', 'id']);
      expect(keys(''), ['']);
      expect(keys('.'), ['', '']);
      expect(keys('a..b'), ['a', '', 'b']);
      expect(keys('a.'), ['a', '']);
      expect(keys('*.x*y'), ['*', 'x*y']);
      expect(keys(r'a\.b'), [r'a\', 'b']);
    });

    test('renders its keys joined by dots, as they are', () {
      InputPath of(List<String> keys) => InputPath(keys.map(PathSegment.new));
      expect(of(['items', '2', 'id']).dotted, 'items.2.id');
      expect(of(['a']).dotted, 'a');
      expect(of(['']).dotted, '');
      expect(of(['', 'role']).dotted, '.role');
      expect(of(['a', '', 'b']).dotted, 'a..b');
      expect(InputPath.root.dotted, '');
      // Nothing is escaped: the rendering is the one of two different
      // paths.
      expect(of(['items', 'a.b', 'v']).dotted, 'items.a.b.v');
      expect(of(['items', 'a', 'b', 'v']).dotted, 'items.a.b.v');
      expect(of(['items', 'a.b', 'v']), isNot(of(['items', 'a', 'b', 'v'])));
      expect(of([r'a\', '*']).dotted, r'a\.*');
      expect('${of(['a', 'b'])}', 'a.b');
    });

    test('a rendered attribute read back is split at every dot', () {
      final rendered = InputPath([
        PathSegment('items'),
        PathSegment(r'a\.b'),
        PathSegment('v'),
      ]).dotted;
      final back = InputPath.legacyReparse(rendered);
      expect(
        [for (final segment in back.segments) segment.key],
        ['items', r'a\', 'b', 'v'],
      );
      expect(back.dotted, same(rendered));
      expect(back, InputPath.parse(rendered));
    });

    test('child, descend and parent', () {
      final item = InputPath.parse('items.2');
      final field = item.child(PathSegment('id'));
      expect(field.dotted, 'items.2.id');
      expect(field.parent, item);
      expect(
        item.descend(InputPath.parse('meta.tags')).dotted,
        'items.2.meta.tags',
      );
      expect(InputPath.parse('a').parent, InputPath.root);
      expect(InputPath.root.length, 0);
      expect(() => InputPath.root.parent, throwsStateError);
      expect(item.dotted, 'items.2', reason: 'a path is never changed');
    });

    test('lookup: a key of a map, an index of a list', () {
      final data = <String, Object?>{
        'items': [
          {'id': 7, 'note': null},
          'text',
        ],
        'map': {'0': 'zero', '01': 'padded', '': 'empty'},
        'a.b': 'dotted key',
        'a': {'b': 'nested'},
      };
      PathLookup at(String written) => InputPath.parse(written).lookup(data);
      expect(at('items.0.id'), (found: true, value: 7));
      expect(at('items.0.note'), (found: true, value: null));
      expect(at('items.0.missing'), (found: false, value: null));
      expect(at('items.1'), (found: true, value: 'text'));
      expect(at('items.2'), (found: false, value: null));
      expect(at('items.01'), (found: false, value: null));
      expect(at('items.-1'), (found: false, value: null));
      expect(at('items. 1'), (found: false, value: null));
      expect(at('items.1.x'), (found: false, value: null));
      expect(at('map.0'), (found: true, value: 'zero'));
      expect(at('map.01'), (found: true, value: 'padded'));
      expect(at('map.'), (found: true, value: 'empty'));
      expect(at('a.b'), (found: true, value: 'nested'));
      expect(InputPath([PathSegment('a.b')]).lookup(data), (
        found: true,
        value: 'dotted key',
      ));
      expect(InputPath.root.lookup(data), (found: true, value: data));
      expect(InputPath.parse('a').lookup(null), (found: false, value: null));
      expect(InputPath.parse('a').lookup('text'), (found: false, value: null));
    });

    test('equal paths are equal and hash alike', () {
      final a = InputPath.parse('items.2.id');
      final b = InputPath([
        PathSegment('items'),
        PathSegment.element(2),
        PathSegment('id'),
      ]);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect({a}.contains(b), isTrue);
      expect(a, isNot(InputPath.parse('items.2')));
      expect(a, isNot(InputPath.parse('items.2.id.x')));
      expect(a, isNot(InputPath.parse('items.3.id')));
      expect(InputPath.parse(''), isNot(InputPath.root));
    });

    test('every segment counts in the hash', () {
      // A hash that leaves a segment out puts the paths that differ only
      // there in one bucket: a set of them is then searched one by one.
      for (var varying = 0; varying < 4; varying++) {
        final hashes = <int>{
          for (var i = 0; i < 2000; i++)
            InputPath([
              for (var at = 0; at < 4; at++)
                PathSegment(at == varying ? 'k$i' : 'same'),
            ]).hashCode,
        };
        expect(hashes.length, greaterThan(1990), reason: 'segment $varying');
      }
      expect(
        InputPath.parse('a.b').hashCode,
        isNot(InputPath.parse('b.a').hashCode),
      );
    });

    test('isAtOrBelowAny: the path itself or one that holds it', () {
      final paths = {InputPath.parse('items.1'), InputPath.parse('a.')};
      bool under(String written) =>
          InputPath.parse(written).isAtOrBelowAny(paths);
      expect(under('items.1'), isTrue);
      expect(under('items.1.id'), isTrue);
      expect(under('items.1.meta.tags.0'), isTrue);
      expect(under('items'), isFalse);
      expect(under('items.10'), isFalse);
      expect(under('items.10.id'), isFalse);
      expect(under('items.2.1'), isFalse);
      expect(under('a.'), isTrue);
      expect(under('a..b'), isTrue);
      expect(under('a'), isFalse);
      expect(under('a.b'), isFalse);
      expect(InputPath.parse('items.1').isAtOrBelowAny(const {}), isFalse);
    });

    test('isAtOrBelowAny answers as the prefix of the dotted strings did', () {
      // What the validator asked of two dotted attributes before.
      bool before(String attribute, Set<String> excluded) =>
          excluded.any((e) => attribute == e || attribute.startsWith('$e.'));

      const parts = ['a', 'b', '', '1', '10', '*'];
      final random = Random(7);
      String path() => [
        for (var n = 1 + random.nextInt(4); n > 0; n--)
          parts[random.nextInt(parts.length)],
      ].join('.');
      for (var i = 0; i < 50000; i++) {
        final excluded = {for (var n = random.nextInt(4); n > 0; n--) path()};
        final attribute = path();
        expect(
          InputPath.legacyReparse(attribute)
              .isAtOrBelowAny(excluded.map(InputPath.legacyReparse).toSet()),
          before(attribute, excluded),
          reason: '"$attribute" among $excluded',
        );
      }
    });
  });

  group('PathPattern', () {
    test('a part that is an asterisk alone is a wildcard', () {
      expect(PathPattern.parse('items.*.id').parts, ['items', null, 'id']);
      expect(PathPattern.parse('*').parts, [null]);
      expect(PathPattern.parse('x*y.**.*').parts, ['x*y', '**', null]);
      expect(PathPattern.parse('').parts, ['']);
      expect(PathPattern.parse('a..').parts, ['a', '', '']);
      expect(PathPattern.parse(r'a\.*').parts, ['a.*']);
      expect(PathPattern.parse(r'a\.b.*.c\\.d').parts, ['a.b', null, r'c\.d']);
      expect(PathPattern.parse(r'\.a.\.\..').parts, ['.a', '..', '']);
      expect(PathPattern.parse(r'a\.b.*').written, r'a\.b.*');
      expect(PathPattern.parse(r'a\.b.*').dotted, 'a.b.*');
      expect(PathPattern.parse('items.*.id').written, 'items.*.id');
      expect(PathPattern.parse('items.*.id').lastPart, 'id');
      expect(PathPattern.parse('items.*').lastPart, '*');
      expect(PathPattern.parse('email').lastPart, 'email');
      expect(PathPattern.parse('x*y').hasAsterisk, isTrue);
      expect(PathPattern.parse('xy').hasAsterisk, isFalse);
    });

    test('is the pattern it was written as', () {
      expect(PathPattern.parse('a.*'), PathPattern.parse('a.*'));
      expect(
        PathPattern.parse('a.*').hashCode,
        PathPattern.parse('a.*').hashCode,
      );
      expect(PathPattern.parse('a.*'), isNot(PathPattern.parse('a.0')));
      expect('${PathPattern.parse('a.*')}', 'a.*');
    });

    List<String> expand(String written, Object? data) => [
      for (final path in PathPattern.parse(written).expand(data)) path.dotted,
    ];

    test('expand: one path for each key or element a wildcard meets', () {
      final data = <String, Object?>{
        'items': [
          {'id': 1},
          {'id': 2},
          'text',
        ],
        'map': {'x': 1, 'a.b': 2, '*': 3, '': 4},
      };
      expect(expand('items.*.id', data), [
        'items.0.id',
        'items.1.id',
        'items.2.id',
      ]);
      expect(expand('items.*', data), ['items.0', 'items.1', 'items.2']);
      expect(expand('map.*', data), ['map.x', 'map.a.b', 'map.*', 'map.']);
      expect(expand('*', {'b': 1, 'a': 2}), ['b', 'a']);
      expect(expand('items.*.id.*', data), isEmpty);
      expect(expand('missing.*', data), isEmpty);
      expect(expand('items.0.*', data), ['items.0.id']);
      expect(expand('items.01.*', data), isEmpty);
      expect(
        expand('*.*', {
          'a': [1, 2],
          'b': 'x',
        }),
        ['a.0', 'a.1'],
      );
    });

    test('expand keeps the keys of the input whole in its paths', () {
      final paths = PathPattern.parse('map.*.v').expand({
        'map': {
          'a.b': {'v': 1},
          5: {'v': 2},
        },
      });
      expect(
        [
          for (final path in paths) [for (final s in path.segments) s.key],
        ],
        [
          ['map', 'a.b', 'v'],
          ['map', '5', 'v'],
        ],
      );
      final element = PathPattern.parse('*').expand([10, 20]).last;
      expect(element.segments.single.index, 1);
    });

    test('expand: a pattern without a wildcard is its own path', () {
      expect(expand('a.b', const <String, Object?>{}), ['a.b']);
      expect(expand('', null), ['']);
      expect(expand('x*y.z', {'x*y': 1}), ['x*y.z']);
      expect(expand('a.**', null), ['a.**']);
      final written = PathPattern.parse('a.b');
      expect(written.expand(null).single.dotted, same(written.written));
    });

    test('expand: an empty key is a key, in the pattern and the input', () {
      expect(
        expand('*.role', {
          '': {'role': 'admin'},
        }),
        ['.role'],
      );
      expect(
        expand('.*', {
          '': [1, 2],
        }),
        ['.0', '.1'],
      );
      expect(
        expand('a..*', {
          'a': {
            '': {'b': 1},
          },
        }),
        ['a..b'],
      );
    });

    String resolve(String other, String attribute, String matchedBy) =>
        PathPattern.parse(other)
            .resolveAgainst(
              InputPath.legacyReparse(attribute),
              matchedBy: PathPattern.parse(matchedBy),
            )
            .dotted;

    test('resolveAgainst: each asterisk takes the key of its wildcard', () {
      expect(resolve('items.*.b', 'items.2.a', 'items.*.a'), 'items.2.b');
      expect(resolve('a.*.b.*.c', 'a.1.x.k.y', 'a.*.x.*.y'), 'a.1.b.k.c');
      expect(resolve('other.*', 'items.2.a', 'items.*.a'), 'other.2');
      expect(resolve('*.*', 'items.2.a', 'items.*.a'), '2.*');
      expect(resolve('x*y.**', 'a.1.b.2', 'a.*.b.*'), 'x1y.2*');
      expect(resolve('items.*.b', 'items.*.a', 'items.*.a'), 'items.*.b');
      expect(resolve('items.*.b', 'items.a*.a', 'items.*.a'), 'items.a*.b');
      // The keys are read by position: where the pattern has its wildcard.
      expect(resolve('items.*.b', 'items.k.1.a', 'items.*.a'), 'items.k.b');
      expect(resolve('p.*', 'a', 'a.*.b'), 'p.*');
    });

    test('resolveAgainst: without an asterisk on either side, as written', () {
      expect(resolve('flag', 'items.2.a', 'items.*.a'), 'flag');
      expect(resolve('items.*.b', 'items.2.a', 'items.2.a'), 'items.*.b');
      final other = PathPattern.parse('a.b');
      expect(
        other
            .resolveAgainst(
              InputPath.parse('x'),
              matchedBy: PathPattern.parse('x'),
            )
            .dotted,
        same(other.written),
      );
      final literal = PathPattern.parse(
        'items.*.b',
      ).resolveAgainst(InputPath.parse('x'), matchedBy: PathPattern.parse('x'));
      expect(
        literal.lookup({
          'items': {
            '*': {'b': 1},
          },
        }).value,
        1,
      );
    });

    test('exact and append: the pattern written below a path', () {
      final below = PathPattern.exact(InputPath.parse('items.2'))
          .append('meta.*.id');
      expect(below.written, 'items.2.meta.*.id');
      expect(below.parts, ['items', '2', 'meta', null, 'id']);
      expect(below, PathPattern.parse('items.2.meta.*.id'));
      // A key `*` or one that holds a dot is that key (#832).
      final star = PathPattern.exact(InputPath.parse('items.*'));
      expect(star.parts, ['items', '*']);
      expect(
        star.expand({
          'items': {'*': 1, 'x': 2},
        }),
        [InputPath.parse('items.*')],
      );
      final dotted = PathPattern.exact(
        InputPath([PathSegment('items'), PathSegment('a.b')]),
      );
      expect(dotted.parts, ['items', 'a.b']);
      expect(dotted.written, 'items.a.b');
      expect(PathPattern.parse('a.*').append('b').parts, ['a', null, 'b']);
      expect(PathPattern.parse('a.*').append('b').written, 'a.*.b');
    });
  });
}
