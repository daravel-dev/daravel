import 'dart:collection';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'php_serialize_reference.dart';

const int limit = phpSerializeMaxDepth;

/// [depth] arrays, each the only entry of the one around it, around
/// [inner].
String nestedArrays(int depth, [String inner = 'N;']) =>
    '${'a:1:{i:0;' * depth}$inner${'}' * depth}';

/// [depth] objects, each the only property of the one around it.
String nestedObjects(int depth) =>
    '${'O:1:"A":1:{s:1:"p";' * depth}N;${'}' * depth}';

/// [depth] lists, each the only item of the one around it, around [inner].
Object? nestedLists(int depth, [Object? inner]) {
  var value = inner;
  for (var i = 0; i < depth; i++) {
    value = <Object?>[value];
  }
  return value;
}

/// How deep the arrays and objects of [value] nest along their last
/// entries.
int depthOf(Object? value) {
  var depth = 0;
  var current = value;
  while (true) {
    switch (current) {
      case List<Object?>() when current.isNotEmpty:
        current = current.last;
      case Map<Object?, Object?>() when current.isNotEmpty:
        current = current.values.last;
      case PhpObject(:final properties) when properties.isNotEmpty:
        current = properties.values.last;
      case List<Object?>() || Map<Object?, Object?>() || PhpObject():
        return depth + 1;
      default:
        return depth;
    }
    depth++;
  }
}

/// What reading [data] gives: the depth of the value, or the error.
String reading(String data) {
  try {
    return 'depth ${depthOf(phpUnserialize(data))}';
  } on FormatException catch (error) {
    return 'FormatException: ${error.message}';
  }
}

/// What writing [value] gives: the length of the text, or the error.
String writing(Object? value) {
  try {
    return 'length ${phpSerialize(value).length}';
  } on ArgumentError catch (error) {
    return 'ArgumentError: ${error.message}';
  }
}

const String tooDeepToRead =
    'FormatException: Arrays and objects nest deeper than $limit levels';
const String tooDeepToWrite =
    'ArgumentError: The value cannot be PHP-serialized: its lists, maps and '
    'objects nest deeper than $limit levels';
const String holdsItself =
    'ArgumentError: The value cannot be PHP-serialized: a list, map or '
    'object in it holds itself';

const List<double> _doubles = [
  0,
  -0.0,
  1.5,
  0.1,
  3,
  1e21,
  1.5e-7,
  double.nan,
  double.infinity,
  double.negativeInfinity,
];
const List<String> _strings = [
  '',
  'a',
  'café "x"',
  '42',
  'x;y:{}',
  '\u0000*\u0000hidden',
  'i:1;',
];

Object? scalar(Random random) => switch (random.nextInt(5)) {
  0 => null,
  1 => random.nextBool(),
  2 => random.nextInt(2000001) - 1000000,
  3 => _doubles[random.nextInt(_doubles.length)],
  _ => _strings[random.nextInt(_strings.length)],
};

/// A value nested exactly [depth] levels: lists, maps and objects in a
/// random order, each with a scalar beside the next level.
Object? deep(Random random, int depth) {
  var value = scalar(random);
  for (var i = 0; i < depth; i++) {
    value = switch (random.nextInt(3)) {
      0 => [scalar(random), value],
      1 => {'first': scalar(random), 'next': value},
      _ => PhpObject('stdClass', {'first': scalar(random), 'next': value}),
    };
  }
  return value;
}

const List<Object?> _keys = [
  'a',
  'b',
  '0',
  '1',
  '5',
  '-7',
  '007',
  'k e y',
  '',
  0,
  1,
  42,
  -3,
  true,
  false,
  null,
];

/// A few of [_keys], in a random order: several of them are one key to
/// PHP (`1`, `'1'` and `true`).
List<Object?> keys(Random random) =>
    (_keys.toList()..shuffle(random)).sublist(0, random.nextInt(5));

/// A value whose arrays and objects nest at most [depth] levels.
Object? shallow(Random random, int depth) {
  if (depth == 0) {
    return scalar(random);
  }
  return switch (random.nextInt(5)) {
    0 || 1 => scalar(random),
    2 => [
      for (var i = random.nextInt(4); i > 0; i--) shallow(random, depth - 1),
    ],
    3 => {for (final key in keys(random)) key: shallow(random, depth - 1)},
    _ => PhpObject(random.nextBool() ? 'stdClass' : r'App\Models\Cart', {
      for (final key in keys(random))
        if (key is String) key: shallow(random, depth - 1),
    }),
  };
}

/// A list that is equal to anything and has no hash code: what it is can
/// only be told by identity.
final class EqualToAllList extends ListBase<Object?> {
  EqualToAllList(this._items);

  final List<Object?> _items;

  @override
  int get length => _items.length;

  @override
  set length(int length) => _items.length = length;

  @override
  Object? operator [](int index) => _items[index];

  @override
  void operator []=(int index, Object? value) => _items[index] = value;

  @override
  bool operator ==(Object other) => true;

  @override
  int get hashCode => throw StateError('hashCode was asked for');
}

/// A map that is equal to every map of its class, with one hash code for
/// all of them.
final class EqualToAllMap extends MapBase<String, Object?> {
  EqualToAllMap(this._entries);

  final Map<String, Object?> _entries;

  @override
  Object? operator [](Object? key) => _entries[key];

  @override
  void operator []=(String key, Object? value) => _entries[key] = value;

  @override
  void clear() => _entries.clear();

  @override
  Iterable<String> get keys => _entries.keys;

  @override
  Object? remove(Object? key) => _entries.remove(key);

  @override
  bool operator ==(Object other) => other is EqualToAllMap;

  @override
  int get hashCode => 1;
}

void main() {
  group('a value nested deeper than phpSerializeMaxDepth is refused', () {
    test('the limit is 1024 levels', () => expect(limit, 1024));

    test('phpUnserialize reads $limit levels, and throws FormatException '
        'for more', () {
      expect(reading(nestedArrays(limit)), 'depth $limit');
      expect(reading(nestedObjects(limit)), 'depth $limit');
      for (final depth in [limit + 1, limit * 2]) {
        expect(reading(nestedArrays(depth)), tooDeepToRead);
        expect(reading(nestedObjects(depth)), tooDeepToRead);
      }
    });

    test('the FormatException is at the array or object that is one level '
        'too deep', () {
      // Each level of [nestedArrays] is nine characters, and the header of
      // an array five.
      expect(
        () => phpUnserialize(nestedArrays(limit + 1)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.offset,
            'offset',
            9 * limit + 5,
          ),
        ),
      );
      // Each level of [nestedObjects] is nineteen, and the header of an
      // object eleven.
      expect(
        () => phpUnserialize(nestedObjects(limit * 2)),
        throwsA(
          isA<FormatException>().having(
            (e) => e.offset,
            'offset',
            19 * limit + 11,
          ),
        ),
      );
    });

    test('phpSerialize writes $limit levels, and throws ArgumentError for '
        'more', () {
      expect(phpSerialize(nestedLists(limit)), nestedArrays(limit));
      for (final depth in [limit + 1, limit * 2]) {
        expect(writing(nestedLists(depth)), tooDeepToWrite);
      }
    });

    test('the levels are counted, not the entries', () {
      // Arrays side by side, each at the limit.
      final wide =
          'a:3:{${[for (var i = 0; i < 3; i++) 'i:$i;${nestedArrays(limit - 1)}'].join()}}';
      expect(reading(wide), 'depth $limit');
      // A level that was closed is free again.
      final afterDeep = 'a:2:{i:0;${nestedArrays(limit - 1)}i:1;a:1:{i:0;N;}}';
      expect(reading(afterDeep), 'depth 2');
      final deeperSecond =
          'a:2:{i:0;${nestedArrays(limit - 1)}i:1;${nestedArrays(limit)}}';
      expect(reading(deeperSecond), tooDeepToRead);
      expect(
        writing([nestedLists(limit - 1), nestedLists(limit - 1)]),
        startsWith('length '),
      );
      expect(
        writing([nestedLists(limit - 1), nestedLists(limit)]),
        tooDeepToWrite,
      );
    });

    test('an empty array or object is a level', () {
      for (final empty in ['a:0:{}', 'O:1:"A":0:{}']) {
        expect(reading(nestedArrays(limit - 1, empty)), 'depth $limit');
        expect(reading(nestedArrays(limit, empty)), tooDeepToRead);
      }
      for (final empty in <Object>[
        <Object?>[],
        <String, Object?>{},
        const PhpObject('A', {}),
      ]) {
        expect(writing(nestedLists(limit - 1, empty)), startsWith('length '));
        expect(writing(nestedLists(limit, empty)), tooDeepToWrite);
      }
    });

    test('an array where a key is expected is opened, and counted, before '
        'the key is refused', () {
      expect(
        reading('a:1:{${nestedArrays(limit - 1)}N;}'),
        'FormatException: Array key is not int or string',
      );
      expect(reading('a:1:{${nestedArrays(limit)}N;}'), tooDeepToRead);
    });

    test('arrays, maps and objects count alike, in the reader and the '
        'writer', () {
      final random = Random(7);
      for (final depth in [limit - 1, limit]) {
        final value = deep(random, depth);
        final text = phpSerialize(value);
        expect(describe(phpUnserialize(text)), describe(value));
      }
      // One more level around a value at the limit: a list, a map, an
      // object, as text and as a value.
      final atLimit = deep(random, limit);
      final text = phpSerialize(atLimit);
      for (final around in [
        'a:1:{i:0;$text}',
        'a:1:{s:1:"k";$text}',
        'O:1:"A":1:{s:1:"p";$text}',
      ]) {
        expect(reading(around), tooDeepToRead);
      }
      for (final around in <Object>[
        [atLimit],
        {'k': atLimit},
        PhpObject('A', {'p': atLimit}),
      ]) {
        expect(writing(around), tooDeepToWrite);
      }
    });
  });

  group('a value in which a list, map or object holds itself', () {
    test('is not written: ArgumentError says so', () {
      final list = <Object?>[1];
      list.add(list);
      expect(writing(list), holdsItself);

      final map = <String, Object?>{'a': 1};
      map['self'] = map;
      expect(writing(map), holdsItself);

      final properties = <String, Object?>{};
      final object = PhpObject('Node', properties);
      properties['parent'] = object;
      expect(writing(object), holdsItself);
      // The map of its properties, written as an array, holds the object
      // that holds it.
      expect(writing(properties), holdsItself);
    });

    test('is found wherever it is held: several levels down, and after '
        'other entries', () {
      // A list in a map in the list.
      final outer = <Object?>['a'];
      outer.add({'inner': outer});
      expect(writing(outer), holdsItself);

      // An object in a map in a list in the object.
      final properties = <String, Object?>{};
      final object = PhpObject('Node', properties);
      properties['children'] = [
        {'first': 1, 'back': object},
      ];
      expect(writing(object), holdsItself);

      // Five levels between a list and itself.
      final top = <Object?>[];
      top.add(nestedLists(5, top));
      expect(writing(top), holdsItself);

      // After ten thousand other entries.
      final wideList = <Object?>[for (var i = 0; i < 10000; i++) i];
      wideList.add(wideList);
      expect(writing(wideList), holdsItself);
      final wideMap = <String, Object?>{
        for (var i = 0; i < 10000; i++) 'key $i': 'a value of twenty chars',
      };
      wideMap['self'] = wideMap;
      expect(writing(wideMap), holdsItself);
    });

    test('a list that holds itself through $limit lists in all is said to '
        'hold itself; through one more, to be nested too deep', () {
      /// [count] lists, each in the one before it and the first in the
      /// last.
      Object? ring(int count) {
        final first = <Object?>[];
        var last = first;
        for (var i = 1; i < count; i++) {
          final next = <Object?>[];
          last.add(next);
          last = next;
        }
        last.add(first);
        return first;
      }

      expect(writing(ring(1)), holdsItself);
      expect(writing(ring(2)), holdsItself);
      expect(writing(ring(limit - 1)), holdsItself);
      expect(writing(ring(limit)), holdsItself);
      expect(writing(ring(limit + 1)), tooDeepToWrite);
    });

    test('what holds what is told by identity: a list or map whose == and '
        'hashCode say otherwise is written as any other', () {
      // Equal to the list it is in, and without a hash code.
      final lists = EqualToAllList([
        1,
        EqualToAllList(['a']),
        EqualToAllList(['a']),
      ]);
      const listsText =
          'a:3:{i:0;i:1;i:1;a:1:{i:0;s:1:"a";}i:2;a:1:{i:0;s:1:"a";}}';
      expect(phpSerialize(lists), listsText);
      expect(referenceSerialize(lists), listsText);

      // Equal to the map it is in, with its hash code, and not that map.
      final maps = EqualToAllMap({
        'inner': EqualToAllMap({'a': 1}),
        'list': [EqualToAllMap({})],
      });
      const mapsText =
          'a:2:{s:5:"inner";a:1:{s:1:"a";i:1;}s:4:"list";a:1:{i:0;a:0:{}}}';
      expect(phpSerialize(maps), mapsText);
      expect(referenceSerialize(maps), mapsText);

      // One that does hold itself is still found.
      final self = EqualToAllMap({'a': 1});
      self['self'] = self;
      expect(writing(self), holdsItself);
      final loop = EqualToAllList(<Object?>[1]);
      loop.add(loop);
      expect(writing(loop), holdsItself);
    });

    test('a value that appears several times without holding itself is '
        'written each time', () {
      final shared = <Object?>[1, 'two'];
      const text = 'a:2:{i:0;i:1;i:1;s:3:"two";}';
      expect(phpSerialize(shared), text);
      expect(
        phpSerialize([
          shared,
          shared,
          {'again': shared},
        ]),
        'a:3:{i:0;${text}i:1;${text}i:2;a:1:{s:5:"again";$text}}',
      );
      final tag = PhpObject('Tag', {'name': 'x'});
      final post = PhpObject('Post', {'first': tag, 'second': tag});
      expect(phpSerialize(post), referenceSerialize(post));
      // Twelve levels of pairs, each pair the same value twice.
      Object? pairs = 'leaf';
      for (var i = 0; i < 12; i++) {
        pairs = [pairs, pairs];
      }
      final written = phpSerialize(pairs);
      expect(written, referenceSerialize(pairs));
      expect('s:4:"leaf";'.allMatches(written), hasLength(4096));
    });
  });

  group('values up to the limit', () {
    test('are read back as written, at every depth', () {
      final random = Random(20261130);
      final depths = [
        for (var depth = 0; depth <= 8; depth++) depth,
        for (var i = 0; i < 40; i++) 9 + random.nextInt(limit - 9),
        limit - 1,
        limit,
      ];
      for (final depth in depths) {
        final value = deep(random, depth);
        final text = phpSerialize(value);
        final back = phpUnserialize(text);
        expect(depthOf(back), depth);
        // The same value, type by type, and the same text again.
        expect(describe(back), describe(value), reason: 'depth $depth');
        expect(phpSerialize(back), text, reason: 'depth $depth');
      }
    });

    test('20,000 generated values are written as the reference writes '
        'them, and read back as the reference reads them', () {
      final random = Random(512);
      for (var i = 0; i < 20000; i++) {
        final value = shallow(random, 5);
        final text = phpSerialize(value);
        expect(text, referenceSerialize(value));
        expect(
          describe(phpUnserialize(text)),
          describe(referenceUnserialize(text)),
        );
      }
    });
  });

  group('the entries of an array or object', () {
    /// What [data] is read as by the library, which is also what the
    /// reference reads it as.
    String read(String data) {
      final described = describe(phpUnserialize(data));
      expect(described, describe(referenceUnserialize(data)), reason: data);
      return described;
    }

    Matcher refuses(String message, int offset) => throwsA(
      isA<FormatException>()
          .having((e) => e.message, 'message', message)
          .having((e) => e.offset, 'offset', offset),
    );

    test('a list is told from a map with the keys 0, 1, ...', () {
      expect(
        read('a:2:{i:0;s:1:"a";i:1;s:1:"b";}'),
        'L[string(1):a,string(1):b,]',
      );
      // The same keys out of order make a map.
      expect(
        read('a:2:{i:1;s:1:"b";i:0;s:1:"a";}'),
        'M{String:1=>string(1):b,String:0=>string(1):a,}',
      );
      expect(read('a:1:{i:1;N;}'), 'M{String:1=>null,}');
      // A string key is not the integer of the same digits to the reader.
      expect(read('a:1:{s:1:"0";N;}'), 'M{String:0=>null,}');
      expect(read('a:1:{s:2:"00";N;}'), 'M{String:00=>null,}');
      expect(read('a:0:{}'), 'L[]');
      expect(read('O:1:"A":0:{}'), 'O<A>{}');
      expect(read('i:1;'), 'int:1');
      expect(read('d:1;'), 'double:1.0');
    });

    test('a property name that is not a string is refused', () {
      // The header `O:1:"A":1:{` is eleven characters; the error is where
      // the name ends.
      for (final name in [
        'i:0;',
        'a:0:{}',
        'N;',
        'b:1;',
        'd:1.5;',
        'O:1:"B":0:{}',
        'a:1:{i:0;s:1:"p";}',
      ]) {
        final data = 'O:1:"A":1:{${name}i:1;}';
        final refused = refuses(
          'Property name is not a string',
          11 + name.length,
        );
        expect(() => phpUnserialize(data), refused, reason: data);
        expect(() => referenceUnserialize(data), refused, reason: data);
      }
    });

    test('an array key that is neither an int nor a string is refused', () {
      for (final key in ['N;', 'b:1;', 'd:1.5;', 'a:0:{}', 'O:1:"B":0:{}']) {
        final data = 'a:1:{${key}i:1;}';
        final refused = refuses(
          'Array key is not int or string',
          5 + key.length,
        );
        expect(() => phpUnserialize(data), refused, reason: data);
        expect(() => referenceUnserialize(data), refused, reason: data);
      }
    });

    test('a property name read twice keeps its place and takes the later '
        'value', () {
      expect(
        read('O:1:"A":3:{s:1:"a";i:1;s:1:"b";i:2;s:1:"a";i:3;}'),
        'O<A>{a=>int:3,b=>int:2,}',
      );
      expect(
        read('O:1:"A":3:{s:1:"a";a:1:{i:0;i:1;}s:1:"a";N;s:1:"a";s:1:"z";}'),
        'O<A>{a=>string(1):z,}',
      );
    });

    test('an array key read twice keeps its place and takes the later '
        'value', () {
      expect(
        read('a:3:{s:1:"a";i:1;s:1:"b";i:2;s:1:"a";i:3;}'),
        'M{String:a=>int:3,String:b=>int:2,}',
      );
      expect(read('a:2:{i:5;i:1;i:5;i:2;}'), 'M{String:5=>int:2,}');
      expect(read('a:2:{i:0;i:1;i:0;i:2;}'), 'M{String:0=>int:2,}');
      // The integer 1 and the string "1" are one key.
      expect(read('a:2:{i:1;i:1;s:1:"1";i:2;}'), 'M{String:1=>int:2,}');
    });
  });
}
