import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/json_utf8_writer.dart';
import 'package:test/test.dart';

/// `Response.json` writes its body straight to UTF-8 (`encodeJsonUtf8`).
/// These tests pin the bytes and the errors to what it gave before:
/// `utf8.encode(jsonEncode(data, toEncodable: ...))`.
enum _Status { active, archivedLongName }

final class _Point implements JsonSerializable {
  const _Point(this.x, this.label);
  final int x;
  final String label;
  @override
  Object? toJson() => {
    'x': x,
    'label': label,
    'at': DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7),
  };
}

final class _NotJson {
  const _NotJson();
  @override
  String toString() => 'NotJson';
}

/// `toJson` as `dart:convert`'s default `toEncodable` calls it, for the
/// direct tests of [encodeJsonUtf8].
final class _Custom {
  _Custom(this.json);
  final Object? Function() json;
  Object? toJson() => json();
}

final class _Given implements JsonSerializable {
  _Given(this.json);
  final Object? json;
  @override
  Object? toJson() => json;
}

Object? _callToJson(Object? object) => (object as dynamic).toJson();

List<int> _body(Object? data) => (Response.json(data).body as BytesBody).bytes;

List<int> _reference(Object? data) => utf8.encode(Response.encodeJson(data));

/// Code units that exercise every UTF-8 length, the JSON escapes and every
/// kind of surrogate.
const List<int> _units = [
  0x00, 0x01, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1F, 0x20, 0x22, //
  0x2F, 0x41, 0x5C, 0x7A, 0x7E, 0x7F, 0x80, 0xA0, 0xE9, 0xFF, 0x100, //
  0x7FF, 0x800, 0x2028, 0x2029, 0x4E2D, 0xD7FF, 0xD800, 0xDBFF, 0xDC00, //
  0xDFFF, 0xE000, 0xFEFF, 0xFFFD, 0xFFFF,
];

String _randomString(Random random) {
  final length = switch (random.nextInt(16)) {
    0 => 4000 + random.nextInt(4500), // across the writer's 4096-unit slices
    1 || 2 => 200 + random.nextInt(400),
    _ => random.nextInt(24),
  };
  final asciiOnly = random.nextInt(4) == 0;
  final units = <int>[];
  while (units.length < length) {
    if (asciiOnly) {
      units.add(0x20 + random.nextInt(0x5F));
      continue;
    }
    switch (random.nextInt(6)) {
      case 0 || 1:
        units.add(0x20 + random.nextInt(0x5F));
      case 2:
        units.add(_units[random.nextInt(_units.length)]);
      case 3:
        // A valid pair (an emoji or another astral character).
        final rune = 0x10000 + random.nextInt(0x100000);
        units
          ..add(0xD800 + ((rune - 0x10000) >> 10))
          ..add(0xDC00 + ((rune - 0x10000) & 0x3FF));
      case 4:
        units.add(0x4E00 + random.nextInt(0x5000));
      default:
        units.add(random.nextInt(0x10000));
    }
  }
  return String.fromCharCodes(units);
}

const List<num> _numbers = [
  0, 1, -1, 9, 10, -9, -10, 99, 100, 255, 256, 65535, 65536, //
  2147483647, -2147483648, 4294967296, 9007199254740991, -9007199254740991,
  9223372036854775807, -9223372036854775808, 1000000000000000000, //
  0.0, -0.0, 0.1, -0.5, 1.5, 1e20, 1e21, -1e21, 1e-6, 1e-7, 1.5e-7, //
  5e-324, 1.7976931348623157e308, 123456789.125, 3.141592653589793,
];

num _randomNumber(Random random) => switch (random.nextInt(5)) {
  0 => _numbers[random.nextInt(_numbers.length)],
  1 => random.nextInt(1 << 32) - (1 << 31),
  2 => (random.nextInt(1 << 32) << 31) ^ random.nextInt(1 << 31),
  3 => -random.nextInt(100000),
  _ => (random.nextDouble() - 0.5) * pow(10, random.nextInt(60) - 30),
};

Object? _randomValue(Random random, int depth) {
  final kind = random.nextInt(depth > 3 ? 10 : 14);
  return switch (kind) {
    0 => null,
    1 => random.nextBool(),
    2 || 3 => _randomNumber(random),
    4 || 5 || 6 => _randomString(random),
    7 => DateTime.fromMicrosecondsSinceEpoch(
      random.nextInt(1 << 32) * 1000000,
      isUtc: random.nextBool(),
    ),
    8 => _Status.values[random.nextInt(_Status.values.length)],
    9 => _Point(random.nextInt(1000), _randomString(random)),
    10 || 11 => [
      for (var i = random.nextInt(6); i > 0; i--)
        _randomValue(random, depth + 1),
    ],
    12 => PhpObject('stdClass', {
      for (var i = random.nextInt(4); i > 0; i--)
        _randomString(random): _randomValue(random, depth + 1),
    }),
    _ => <String, Object?>{
      for (var i = random.nextInt(6); i > 0; i--)
        _randomString(random): _randomValue(random, depth + 1),
    },
  };
}

Object? _thrown(void Function() body) {
  try {
    body();
  } catch (error) {
    return error;
  }
  return null;
}

bool _sameObject(Object? a, Object? b) =>
    identical(a, b) || (a is double && b is double && a.isNaN && b.isNaN);

/// The same error type, object, partial result and cause chain.
void _expectSameError(Object? actual, Object? expected, String reason) {
  expect(expected, isNotNull, reason: '$reason: the reference threw');
  expect(actual.runtimeType, expected.runtimeType, reason: reason);
  expect(actual.toString(), expected.toString(), reason: reason);
  if (expected is JsonUnsupportedObjectError) {
    actual as JsonUnsupportedObjectError;
    expect(
      _sameObject(actual.unsupportedObject, expected.unsupportedObject),
      isTrue,
      reason: '$reason: unsupportedObject',
    );
    expect(
      actual.partialResult,
      expected.partialResult,
      reason: '$reason: partialResult',
    );
    if (expected.cause == null) {
      expect(actual.cause, isNull, reason: '$reason: cause');
    } else {
      _expectSameError(actual.cause, expected.cause, '$reason > cause');
    }
  }
}

void main() {
  group('Response.json bytes', () {
    test('a lone surrogate is escaped as \\udxxx, as before', () {
      for (final (text, json) in const [
        ('\uD800', r'"\ud800"'),
        ('a\uDC00b', r'"a\udc00b"'),
        ('\uDBFF', r'"\udbff"'),
        ('x\uDFFF', r'"x\udfff"'),
        // A low surrogate before a high one is two lone surrogates.
        ('\uDC00\uD800', r'"\udc00\ud800"'),
        // A lone high surrogate, then a valid pair.
        ('\uD800\uD83D\uDE00', '"\\ud800\u{1F600}"'),
        // A valid pair, then a lone low surrogate.
        ('\uD83D\uDE00\uDE00', '"\u{1F600}\\ude00"'),
      ]) {
        expect(_body(text), utf8.encode(json), reason: json);
        expect(_body(text), _reference(text), reason: json);
        expect(_body({text: text}), _reference({text: text}), reason: json);
      }
      // Never the U+FFFD that utf8.encode writes for a lone surrogate: the
      // JSON text has none left by then.
      expect(_body('\uD800'), isNot(contains(0xEF)));
    });

    test('non-ASCII text is UTF-8, as before', () {
      for (final text in const [
        'é',
        'Привет',
        '中文',
        '\u{1F600}',
        '\u0080\u07FF\u0800\uFFFF\u{10000}\u{10FFFF}',
        '\u2028\u2029',
        '\uFEFF',
        'plain ASCII first, then é',
      ]) {
        expect(_body(text), _reference(text), reason: text);
        expect(utf8.decode(_body(text)), jsonEncode(text));
      }
      expect(_body('é'), [0x22, 0xC3, 0xA9, 0x22]);
      expect(_body('中'), [0x22, 0xE4, 0xB8, 0xAD, 0x22]);
      expect(_body('\u{1F600}'), [0x22, 0xF0, 0x9F, 0x98, 0x80, 0x22]);
    });

    test('every BMP code unit and its escape', () {
      // One string holding all 65,536 units, so every branch of the
      // writer and both ends of each range are compared.
      final all = String.fromCharCodes(List.generate(0x10000, (i) => i));
      expect(_body(all), _reference(all));
      for (var unit = 0; unit < 0x10000; unit++) {
        final text = 'a${String.fromCharCode(unit)}b';
        expect(_body(text), _reference(text), reason: 'U+$unit');
      }
    });

    test('long strings with multi-byte characters across every offset', () {
      // The writer handles a string's non-ASCII part in slices of 4,096
      // code units; a character (a surrogate pair) split across two of
      // them must come out whole.
      for (var pad = 0; pad < 8; pad++) {
        for (final char in const ['é', '中', '\u{1F600}', '\uD800', '"', '\n']) {
          final text = '${'a' * pad}${char * 300}';
          expect(_body(text), _reference(text), reason: '$pad $char');
          expect(_body([text, text]), _reference([text, text]));
        }
      }
      for (var at = 4090; at < 4100; at++) {
        for (final start in const [0, 1, 7]) {
          for (final char in const ['\u{1F600}', '\uD800', 'é', '\x01']) {
            final units = List<int>.generate(9000, (i) => 0x61 + i % 26);
            units[start] = 0x4E2D; // the first unit that is not plain ASCII
            final text = String.fromCharCodes(units)
                .replaceRange(start + at, start + at + char.length, char);
            expect(_body(text), _reference(text), reason: '$at $start $char');
          }
        }
      }
    });

    test('long runs of 6-byte escapes, buffer growth', () {
      // `\u0001` and `\udxxx` are 6 bytes for one code unit: the most a
      // unit can take. Many of them, one after the other, fill the buffer
      // at every possible distance from its end.
      for (final unit in const ['\x01', '\uDC00']) {
        final data = [for (var i = 0; i < 64; i++) unit * (4000 + i * 7)];
        expect(_body(data), _reference(data), reason: unit);
      }
    });

    test('a large document and the next ones', () {
      // The writer keeps its buffer between calls unless it grew past
      // 1 MiB; a large body and the small ones after it are both right.
      final large = {'data': '中' * (1 << 19), 'ascii': 'x' * (1 << 20)};
      expect(_body(large), _reference(large));
      expect(_body(const {'a': 1}), utf8.encode('{"a":1}'));
      final medium = ['é' * 100000, 'y' * 100000];
      expect(_body(medium), _reference(medium));
      expect(_body(medium), _reference(medium));
      expect(_body(null), utf8.encode('null'));
    });

    test('escapes, numbers and the framework conversions', () {
      final data = <String, Object?>{
        'controls': String.fromCharCodes(List.generate(0x20, (i) => i)),
        'quote': r'"\/',
        'del': '\u007F',
        'ints': [0, -1, 9007199254740991, -9223372036854775808],
        'doubles': [0.1, -0.0, 1e21, 1e-7, 1.5e-7, 123456789.125],
        'bools': [true, false, null],
        'date': DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7),
        'local': DateTime(2026, 6, 7, 8, 9, 10),
        'db': DatabaseDateTime(DateTime.utc(2024), '2024-01-01 00:00:00'),
        'status': _Status.archivedLongName,
        'point': const _Point(3, 'Ünïcode \uD800'),
        'points': const [_Point(1, 'a'), _Point(2, 'b')],
        'php': const PhpObject('stdClass', {'k': 'v', 'é': 1}),
        'emptyMap': <String, Object?>{},
        'emptyList': <Object?>[],
        'dynamicMap': <dynamic, dynamic>{'a': 1},
      };
      expect(_body(data), _reference(data));
      expect(_body(null), utf8.encode('null'));
      expect(_body(const _Point(1, 'é')), _reference(const _Point(1, 'é')));
      for (final number in _numbers) {
        expect(_body(number), utf8.encode('$number'), reason: '$number');
        expect(_body([number]), _reference([number]), reason: '$number');
      }
    });

    test('the same bytes for 5,000 random documents (seed 750)', () {
      final random = Random(750);
      for (var i = 0; i < 5000; i++) {
        final data = _randomValue(random, 0);
        expect(_body(data), _reference(data), reason: 'document $i');
      }
    });

    test('phpCompatible bytes are unchanged', () {
      final data = {'path': '/a', 'name': 'é\uD800', 'empty': <String, int>{}};
      expect(
        (Response.json(data, phpCompatible: true).body as BytesBody).bytes,
        utf8.encode(Response.encodePhpJson(data)),
      );
    });
  });

  test('a map that a toJson gives is written as the map itself, whatever its '
      'keys are', () {
    for (final map in <Map<Object?, Object?>>[
      {1: 'Ana', 2: 'Budi'},
      {
        true: {1.5: 'x'},
        null: [
          {3: 'y'},
        ],
      },
      {
        7: _Given({
          8: _Given(<Object?, Object?>{'a': 1, 9: null}),
        }),
      },
      <Object?, Object?>{'name': 'Ana'},
      <String, Object?>{'name': 'Ana'},
      <int, String>{},
    ]) {
      final given = _Given(map);
      expect(_body(given), _body(map));
      expect(_body([given]), _body([map]));
      expect(Response.encodeJson(given), Response.encodeJson(map));
      // And so does `phpCompatible`, to which an empty map is an empty list.
      if (map.isEmpty) continue;
      for (final data in [
        map,
        given,
        [map],
        {'data': map},
      ]) {
        expect(
          Response.encodePhpJson(data),
          phpJsonFromDart(Response.encodeJson(data)),
        );
      }
    }
    expect(
      () => Response.json(_Given({const _NotJson(): 1})),
      throwsA(isA<JsonUnsupportedObjectError>()),
    );
    expect(
      () => Response.encodePhpJson({const _NotJson(): 1}),
      throwsA(isA<JsonUnsupportedObjectError>()),
    );
  });

  group('Response.json errors', () {
    void same(Object? Function() make, String reason) {
      // One document for both, so the objects in the errors are the same.
      final data = make();
      _expectSameError(
        _thrown(() => Response.json(data)),
        _thrown(() => Response.encodeJson(data)),
        reason,
      );
    }

    test('the same error, cause and partial result as jsonEncode', () {
      final selfList = <Object?>[1];
      selfList.add(selfList);
      final selfMap = <String, Object?>{'a': 1};
      selfMap['self'] = selfMap;
      final deep = <Object?>[];
      var inmost = deep;
      for (var i = 0; i < 40; i++) {
        final next = <Object?>[i];
        inmost.add(next);
        inmost = next;
      }
      inmost.add(deep);
      final cases = <String, Object? Function()>{
        'a loop through 40 lists': () => deep,
        'NaN': () => double.nan,
        'NaN in a list': () => [1, 'two', double.nan],
        'infinity': () => double.infinity,
        'negative infinity': () => {'x': double.negativeInfinity},
        'an unsupported object': () => {'a': 'é', 'b': const _NotJson()},
        'a key that is not a string, after a bad value': () => {
          'a': const _NotJson(),
          2: 'two',
        },
        'a key that is no value of a column': () => {
          'a': 1,
          const _NotJson(): 2,
        },
        'a list in itself': () => selfList,
        'a map in itself': () => {'outer': selfMap},
        'NaN in a toJson result': () => [
          const _Point(1, 'a'),
          PhpObject('stdClass', {'n': double.nan}),
        ],
      };
      cases.forEach((name, make) => same(make, name));
    });

    test('toEncodable errors through encodeJsonUtf8', () {
      final cycle = <Object?>[];
      final custom = _Custom(() => cycle);
      cycle.add(custom);
      late final _Custom selfJson;
      selfJson = _Custom(() => [selfJson]);
      final cases = <String, Object? Function()>{
        'toJson throws': () => ['é', _Custom(() => throw StateError('no'))],
        'toJson returns an unsupported object': () => {
          'a': _Custom(() => const _NotJson()),
        },
        'no toJson': () => [const _NotJson()],
        'a cycle through toJson': () => {'c': custom},
        'toJson returns itself in a list': () => selfJson,
        'toJson returns NaN': () => _Custom(() => double.nan),
        'nested toJson errors': () {
          final deep = _Custom(() => throw 'deep');
          final innerList = [1, deep];
          final inner = _Custom(() => innerList);
          final outerMap = {'inner': inner};
          return _Custom(() => outerMap);
        },
        'toJson returns a map with an int key': () {
          final map = {1: 2};
          return _Custom(() => map);
        },
      };
      cases.forEach((name, make) {
        final data = make();
        _expectSameError(
          _thrown(() => encodeJsonUtf8(data, _callToJson)),
          _thrown(() => jsonEncode(data)),
          name,
        );
      });
    });

    test('encodes correctly after an error', () {
      expect(
        () => Response.json([double.nan]),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      final selfList = <Object?>[];
      selfList.add(selfList);
      expect(() => Response.json(selfList), throwsA(isA<JsonCyclicError>()));
      // The shared buffer and the cycle list start empty again.
      final data = [selfList.length, 'é', 'x' * 10];
      expect(_body(data), _reference(data));
      final list = <Object?>[1];
      expect(_body([list, list]), utf8.encode('[[1],[1]]'));
    });
  });

  group('encodeJsonUtf8', () {
    test('a toJson that encodes JSON itself (a nested call)', () {
      final inner = _Custom(() => utf8.decode(_body({'nested': 'é' * 50})));
      final data = {'outer': 'x' * 100, 'inner': inner, 'after': '中'};
      expect(encodeJsonUtf8(data, _callToJson), utf8.encode(jsonEncode(data)));
    });

    test('the buffer is kept up to 1 MiB, then dropped', () {
      const small = {'a': 1};
      final over = 'x' * ((1 << 20) + 1); // grows the buffer past 1 MiB
      final medium = 'y' * 100000; // grows it, but not past 1 MiB

      Response.json(over);
      expect(idleJsonUtf8BufferBytes, isNull);
      Response.json(small);
      expect(idleJsonUtf8BufferBytes, 16 * 1024);

      expect(_body(medium), _reference(medium));
      final kept = idleJsonUtf8BufferBytes;
      expect(kept, allOf(greaterThan(100000), lessThanOrEqualTo(1 << 20)));
      Response.json(small);
      expect(idleJsonUtf8BufferBytes, kept);

      expect(_body([over]), _reference([over]));
      expect(idleJsonUtf8BufferBytes, isNull);
      expect(_body(small), utf8.encode('{"a":1}'));
      expect(idleJsonUtf8BufferBytes, 16 * 1024);
    });

    test('a toJson that changes the map being written', () {
      // dart:convert reads every entry before writing any, so adding one
      // during the encoding neither fails nor shows up.
      Map<String, Object?> make() {
        final map = <String, Object?>{'a': 1};
        map['b'] = _Custom(() {
          map['c'] = 3;
          return 2;
        });
        return map;
      }

      expect(
        encodeJsonUtf8(make(), _callToJson),
        utf8.encode(jsonEncode(make())),
      );
      expect(utf8.decode(encodeJsonUtf8(make(), _callToJson)), '{"a":1,"b":2}');
    });
  });
}
