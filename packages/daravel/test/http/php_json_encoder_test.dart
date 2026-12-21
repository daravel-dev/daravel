import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/php_json_writer.dart';
import 'package:test/test.dart';

enum Colour { red, green }

/// What `Response.encodePhpJson` did before the one-pass encoder: the
/// native encoder, the `phpJsonFromDart` rewrite and a marker for empty
/// PHP objects. Kept here as the oracle: the new encoder must write the
/// same bytes for every value. Doubles are written as PHP writes them
/// (`phpJsonDouble`, checked against PHP in the conformance suite): each
/// goes through a marker, since `JsonEncoder` writes numbers itself.
String twoPass(Object? data) {
  const marker = '__daravel_php_empty_object_c3f19e7a42__';
  final doubles = <double>[];
  Object? markDoubles(Object? value) => switch (value) {
    final double d => '__daravel_double_${(doubles..add(d)).length - 1}__',
    final List<Object?> list => [for (final item in list) markDoubles(item)],
    final Map<Object?, Object?> map => {
      for (final MapEntry(:key, value: item) in map.entries)
        key: markDoubles(item),
    },
    _ => value,
  };
  final text = JsonEncoder((Object? value) {
    if (value is PhpObject && value.properties.isEmpty) {
      return marker;
    }
    return markDoubles(toEncodable(value));
  }).convert(markDoubles(data));
  return phpJsonFromDart(text, emptyMapsAsArrays: true)
      .replaceAll('"$marker"', '{}')
      .replaceAllMapped(
        RegExp('"__daravel_double_([0-9]+)__"'),
        (m) => phpJsonDouble(doubles[int.parse(m[1]!)]),
      );
}

/// `Response._toEncodable`.
Object? toEncodable(Object? value) {
  if (value is DateTime) {
    return jsonDate(value);
  }
  if (value is JsonSerializable) {
    return value.toJson();
  }
  if (value is Enum) {
    return value.name;
  }
  if (value is PhpObject) {
    return value.properties;
  }
  throw JsonUnsupportedObjectError(value);
}

final class Point implements JsonSerializable {
  const Point(this.x);

  final int x;

  @override
  Map<String, Object?> toJson() => {'x': x, 'path': '/p/$x'};
}

/// Code units worth escaping, built from their numbers so the source stays
/// plain ASCII: control characters, the JSON specials, a slash, Latin-1,
/// a line separator, an emoji (surrogate pair) and a lone surrogate.
final List<String> alphabet = [
  'a',
  'Z',
  '0',
  ' ',
  '/',
  r'\',
  '"',
  '{}',
  '[]',
  String.fromCharCode(0x00),
  String.fromCharCode(0x08),
  String.fromCharCode(0x09),
  String.fromCharCode(0x0A),
  String.fromCharCode(0x0C),
  String.fromCharCode(0x0D),
  String.fromCharCode(0x1F),
  String.fromCharCode(0x7F),
  String.fromCharCode(0xE9),
  String.fromCharCode(0x2028),
  String.fromCharCodes([0xD83D, 0xDE00]),
  String.fromCharCode(0xD83D),
  String.fromCharCode(0xDE00),
];

Object? randomValue(Random random, int depth) {
  String text() => [
    for (var i = random.nextInt(8); i > 0; i--)
      alphabet[random.nextInt(alphabet.length)],
  ].join();
  final kind = random.nextInt(depth > 3 ? 9 : 13);
  switch (kind) {
    case 0:
      return null;
    case 1:
      return random.nextBool();
    case 2:
      return random.nextInt(1 << 20) - (1 << 19);
    case 3:
      return (random.nextInt(2000) - 1000) / 8;
    case 4:
      return text();
    case 5:
      return DateTime.utc(2026, 1 + random.nextInt(12), 1 + random.nextInt(28));
    case 6:
      return Colour.values[random.nextInt(2)];
    case 7:
      return const PhpObject('stdClass', {});
    case 8:
      return Point(random.nextInt(10));
    case 9:
      return [
        for (var i = random.nextInt(4); i > 0; i--)
          randomValue(random, depth + 1),
      ];
    case 10:
      return <String, Object?>{
        for (var i = random.nextInt(4); i > 0; i--)
          text(): randomValue(random, depth + 1),
      };
    case 11:
      return PhpObject('App\\Thing', {
        for (var i = 1 + random.nextInt(3); i > 0; i--)
          text(): randomValue(random, depth + 1),
      });
    default:
      return <String, Object?>{};
  }
}

void main() {
  group('PhpJsonEncoder', () {
    test('writes the bytes of the two-pass encoding for random values', () {
      final random = Random(58);
      for (var i = 0; i < 2000; i++) {
        final value = randomValue(random, 0);
        expect(
          Response.encodePhpJson(value),
          twoPass(value),
          reason: 'value #$i: $value',
        );
      }
    });

    test('escapes every character class as json_encode does', () {
      final text = alphabet.join();
      expect(Response.encodePhpJson({text: text}), twoPass({text: text}));
      // Spot checks against what `php -r 'echo json_encode(...)'` prints
      // (the escapes are built from their hex digits, so the source holds
      // no `\u` sequence an editor could decode).
      String u(String hex) => '${String.fromCharCode(0x5C)}u$hex';
      expect(
        Response.encodePhpJson('a/b${String.fromCharCode(0xE9)}'),
        '"a\\/b${u('00e9')}"',
      );
      expect(
        Response.encodePhpJson(String.fromCharCodes([0xD83D, 0xDE00])),
        '"${u('d83d')}${u('de00')}"',
      );
      expect(
        Response.encodePhpJson('${String.fromCharCode(0x1F)}\t\n'),
        '"${u('001f')}\\t\\n"',
      );
    });

    test('options: unescaped slashes and empty maps as objects', () {
      const value = {'path': '/x', 'meta': <String, Object?>{}};
      expect(
        const PhpJsonEncoder(escapeSlashes: false).convert(value),
        '{"path":"/x","meta":[]}',
      );
      expect(
        const PhpJsonEncoder(emptyMapsAsArrays: false).convert(value),
        r'{"path":"\/x","meta":{}}',
      );
    });

    test('rejects what dart:convert rejects', () {
      const encoder = PhpJsonEncoder();
      expect(
        () => encoder.convert(Object()),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      expect(
        () => encoder.convert(double.nan),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      expect(
        () => encoder.convert({1: 'int key'}),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      final cyclic = <Object?>[];
      cyclic.add(cyclic);
      expect(() => encoder.convert(cyclic), throwsA(isA<JsonCyclicError>()));
      // The same list twice is not a cycle.
      final shared = [1];
      expect(encoder.convert([shared, shared]), '[[1],[1]]');
    });

    test('toEncodable is applied once per value', () {
      final encoder = PhpJsonEncoder(
        toEncodable: (value) => value is Point ? value.toJson() : 'other',
      );
      expect(
        encoder.convert([const Point(1), Object()]),
        r'[{"x":1,"path":"\/p\/1"},"other"]',
      );
      // A conversion that returns something unsupported fails too.
      expect(
        () => PhpJsonEncoder(toEncodable: (_) => Object()).convert(Object()),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
    });
  });
  group('encodePhpJsonUtf8 (Response.json with phpCompatible)', () {
    const encoder = PhpJsonEncoder(toEncodable: toEncodable);
    List<int> body(Object? value) =>
        (Response.json(value, phpCompatible: true).body as BytesBody).bytes;

    test('writes the UTF-8 bytes of the string encoding', () {
      final random = Random(444);
      const options = [
        encoder,
        PhpJsonEncoder(toEncodable: toEncodable, escapeSlashes: false),
        PhpJsonEncoder(toEncodable: toEncodable, emptyMapsAsArrays: false),
      ];
      for (var i = 0; i < 2000; i++) {
        final value = randomValue(random, 0);
        expect(body(value), utf8.encode(twoPass(value)), reason: '#$i');
        for (final option in options) {
          expect(
            encodePhpJsonUtf8(value, option),
            utf8.encode(option.convert(value)),
            reason: '#$i',
          );
        }
      }
    });

    test('the body is a Uint8List of ASCII', () {
      final bytes = body({'text': alphabet.join(), 'n': 1.5});
      expect(bytes, isA<Uint8List>());
      expect(bytes.every((byte) => byte < 0x80), isTrue);
    });

    test('a body larger than the buffer, with a string across its end', () {
      for (final size in [16 * 1024 - 3, 16 * 1024, 40000, 70000]) {
        final escaped = '/${String.fromCharCode(0xE9)}"' * (size ~/ 3);
        final value = [
          'a' * size,
          escaped,
          {'k' * size: escaped},
        ];
        expect(body(value), utf8.encode(twoPass(value)), reason: '$size');
      }
    });

    test('one buffer is kept between calls, unless it grew past 1 MiB', () {
      encodePhpJsonUtf8('a' * (1 << 20), encoder);
      expect(idlePhpJsonBufferBytes, isNull);
      expect(encodePhpJsonUtf8([true], encoder), '[true]'.codeUnits);
      expect(idlePhpJsonBufferBytes, 16 * 1024);
      encodePhpJsonUtf8('a' * (64 * 1024), encoder);
      final grown = idlePhpJsonBufferBytes;
      expect(grown, greaterThan(64 * 1024));
      expect(encodePhpJsonUtf8(null, encoder), 'null'.codeUnits);
      expect(idlePhpJsonBufferBytes, grown);
    });

    test('writes past the edge of a fresh buffer', () {
      // Each starts on a fresh 16 KiB buffer: what is written at its edge,
      // or grows it more than twice at once, needs room asked first.
      final values = <Object?>[
        // 5,000 `null`s: one lands across the end of the buffer.
        List<Object?>.filled(5000, null),
        List<Object?>.filled(3000, 123456),
        // Plain ASCII, then 4,096 units of six bytes each: the buffer
        // grows to 32 KiB, with less than 24 KiB left for them.
        ['a' * 8500, String.fromCharCode(0xE9) * 4096],
        ['a' * 16000, String.fromCharCode(0xE9) * 4096],
        ['a' * 16000, '/' * 5000],
      ];
      for (final value in values) {
        encodePhpJsonUtf8('a' * (1 << 20), encoder);
        expect(idlePhpJsonBufferBytes, isNull);
        expect(encodePhpJsonUtf8(value, encoder), utf8.encode(twoPass(value)));
      }
    });

    test('a failed call leaves the buffer clean for the next', () {
      expect(
        () => encodePhpJsonUtf8(['abc' * 100, Object()], encoder),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      expect(idlePhpJsonBufferBytes, isNotNull);
      expect(encodePhpJsonUtf8('x', encoder), '"x"'.codeUnits);
      final cyclic = <Object?>['a'];
      cyclic.add(cyclic);
      expect(
        () => encodePhpJsonUtf8(cyclic, encoder),
        throwsA(isA<JsonCyclicError>()),
      );
      expect(encodePhpJsonUtf8([1, 2], encoder), '[1,2]'.codeUnits);
      // The containers a failed call was writing are not taken for a cycle
      // by the next.
      final inner = <Object?>['i'];
      final outer = <Object?>[inner, Object()];
      expect(
        () => encodePhpJsonUtf8(outer, encoder),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      outer.removeLast();
      expect(encodePhpJsonUtf8(outer, encoder), '[["i"]]'.codeUnits);
    });

    test('a toEncodable that encodes PHP JSON itself', () {
      final nested = PhpJsonEncoder(
        toEncodable: (value) => {
          'inner': String.fromCharCodes(
            encodePhpJsonUtf8({'p': '/x' * 10}, encoder),
          ),
        },
      );
      final bytes = encodePhpJsonUtf8([1, Object(), 'tail'], nested);
      expect(bytes, utf8.encode(nested.convert([1, Object(), 'tail'])));
      expect(
        String.fromCharCodes(bytes),
        startsWith(r'[1,{"inner":"{\"p\":\"\\\/x'),
      );
    });

    test('convert still gives the same string', () {
      final random = Random(4441);
      for (var i = 0; i < 500; i++) {
        final value = randomValue(random, 0);
        expect(encoder.convert(value), twoPass(value), reason: '#$i');
      }
    });
  });
}
