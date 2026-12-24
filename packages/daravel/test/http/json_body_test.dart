import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/json_body.dart';
import 'package:daravel/src/http/json_reader.dart';
import 'package:test/test.dart';

/// How a body was decoded before: its text first, each value revived.
Object? _reference(List<int> bytes) => jsonDecode(
  utf8.decode(bytes),
  reviver: (_, value) => value is double && !value.isFinite
      ? throw const FormatException('Number out of range')
      : value,
);

String _outcome(Object? Function() decode) {
  try {
    final value = decode();
    return '${value.runtimeType} ${jsonEncode(value)}';
  } on FormatException catch (error) {
    return 'refused: ${error.message}';
  }
}

/// As `Request` does: by the reader, and by the decoder what it leaves.
Object? _decode(List<int> body) {
  final bytes = Uint8List.fromList(body);
  final reader = JsonReader(bytes);
  final value = reader.read();
  return reader.gaveUp ? decodeJsonBody(bytes) : value;
}

void main() {
  void same(List<int> bytes) {
    final expected = _outcome(() => _reference(bytes));
    final reason = '$bytes ${latin1.decode(bytes)}';
    expect(_outcome(() => _decode(bytes)), expected, reason: reason);
    expect(_outcome(() => decodeJsonBody(bytes)), expected, reason: reason);
  }

  test('gives what jsonDecode gives, and refuses with its words', () {
    for (final text in [
      '{}', '[]', 'null', '1', '1.0', '-0', '-0.0', '1e2', '"a"', '', ' ', //
      '{"a":1,"a":2}', '{"":{"":[]}}', '[1,2.5,"é€😀",true,null]',
      '1e309', '[1e309', '[-1e309]', '{"a":{"b":[1,[2,1e999]]}}', '[1e309,]',
      '9223372036854775807', '9223372036854775808', '1${'0' * 400}',
      r'"\ud83d\ude00"', r'"\ud83d"', r'"\u00"', r'"\x"', '"a\nb"', '"a',
      '{"a"}', '{a:1}', "{'a':1}", '[1,]', '[1 2]', '01', '+1', '.5', '1.',
      '{"a":1e309,"a":1}', '{"a":1${'0' * 400},"a":1}', '{"a":1E309,"a":1}',
      '{"a":[1e309],"a":1}', '1.5e309', '1${'0' * 308}', '1${'0' * 307}',
      '"1e309"', '[1.0e-400]',
      'NaN', 'Infinity', 'tru', '{} {}', '[]]', '\u{feff}{"a":1}', ' {"a":1} ',
    ]) {
      same(utf8.encode(text));
    }
    for (final bytes in [
      [0x22, 0xff, 0x22], [0x22, 0xc3, 0x22], [0x22, 0xc3], [0xc3, 0xa9], //
      [0x22, 0xc0, 0x80, 0x22], [0x22, 0xed, 0xa0, 0x80, 0x22], [0xef, 0xbb],
      [0xef, 0xbb, 0xbf], [0x22, 0xf4, 0x90, 0x80, 0x80, 0x22], [0x80],
      [0x31, 0x80], [0x22, 0xf0, 0x9f, 0x98, 0x22], [0x7b, 0x7d, 0xff],
    ]) {
      same(bytes);
    }
  });

  test('also for bodies with some bytes changed', () {
    final random = Random(8259);
    final seed = utf8.encode(
      '{"text":"é€😀 \\u00e9\\n","n":[1,-2.5e3,1e308,true,null],"m":{"k":""}}',
    );
    const drawn = [
      0x22, 0x5c, 0x7b, 0x7d, 0x5b, 0x5d, 0x2c, 0x3a, 0x65, 0x39, 0x30, //
      0x2e, 0x2d, 0x00, 0x20, 0xc3, 0xa9, 0xe2, 0x80, 0xff, 0xf0, 0x75,
    ];
    for (var i = 0; i < 60000; i++) {
      final bytes = [...seed];
      for (var n = random.nextInt(3); n >= 0; n--) {
        final at = random.nextInt(bytes.length);
        switch (random.nextInt(4)) {
          case 0 when bytes.length > 1:
            bytes.removeAt(at);
          case 1:
            bytes.insert(at, drawn[random.nextInt(drawn.length)]);
          case 2:
            bytes[at] = drawn[random.nextInt(drawn.length)];
          default:
            bytes.length = max(1, at);
        }
      }
      same(bytes);
    }
  });

  test('and for generated bodies, as they are and with a byte changed', () {
    final random = Random(133);
    T one<T>(List<T> from) => from[random.nextInt(from.length)];
    String space() => random.nextInt(6) == 0 ? one([' ', '\n', '\t ']) : '';
    String digits(int most) =>
        [for (var n = random.nextInt(most); n >= 0; n--) random.nextInt(10)]
            .join();
    String number() => [
      one(['', '', '-']),
      one([
        '0',
        '${1 + random.nextInt(9)}${one(['', digits(20)])}',
      ]),
      one(['', '', '.${digits(18)}']),
      one([
        '',
        '',
        '',
        'e${one(['', '-', '+'])}${digits(3)}',
      ]),
    ].join();
    String text() =>
        '"${[
          for (var n = random.nextInt(4); n > 0; n--) one(['name', 'a', 'é', '€', '😀', '\u{feff}', '\u007f', r'\n', r'\\', r'\"', r'\/', r'\b\f\r\t', r'\u00e9', r'\uD83D\uDE00', r'\ud83d', r'\u0000', ' ', '*.x', 'k' * 40]),
        ].join()}"';
    String value(int depth) => switch (random.nextInt(depth > 5 ? 5 : 9)) {
      0 => one(['true', 'false', 'null']),
      1 || 2 => number(),
      3 || 4 => text(),
      5 || 6 =>
        '[${space()}${[for (var n = random.nextInt(4); n > 0; n--) '${value(depth + 1)}${space()}'].join(',${space()}')}]',
      _ =>
        '{${space()}${[for (var n = random.nextInt(4); n > 0; n--) '${text()}${space()}:${space()}${value(depth + 1)}${space()}'].join(',${space()}')}}',
    };
    var read = 0;
    for (var i = 0; i < 40000; i++) {
      final bytes = utf8.encode('${space()}${value(0)}${space()}');
      same(bytes);
      final reader = JsonReader(bytes)..read();
      read += reader.gaveUp ? 0 : 1;
      final changed = [...bytes]
        ..[random.nextInt(bytes.length)] = random.nextInt(256);
      same(changed);
    }
    // Most of them by the reader itself, and not all.
    expect(read, inInclusiveRange(20000, 39000));
  });

  test('the maps and lists are those of jsonDecode, to change as well', () {
    final body = _decode(utf8.encode('{"b":[1,{"c":2.50}],"a":"x","b":[3]}'));
    final expected = jsonDecode('{"b":[1,{"c":2.50}],"a":"x","b":[3]}');
    expect(body.runtimeType, expected.runtimeType);
    final map = body! as Map<String, dynamic>;
    expect(map.keys, ['b', 'a']);
    expect(map['b'].runtimeType, <dynamic>[].runtimeType);
    (map['b'] as List<dynamic>).add('more');
    map['c'] = null;
    expect(map, {
      'b': [3, 'more'],
      'a': 'x',
      'c': null,
    });
  });

  test('a nesting on both sides of where the reader stops', () {
    for (final depth in [1, 63, 64, 65, 66, 200]) {
      same(utf8.encode('${'[' * depth}1${']' * depth}'));
      same(utf8.encode('${'{"a":' * depth}[]${'}' * depth}'));
      same(utf8.encode('[' * depth));
    }
  });

  test('gives up before the first level that is not below the limit', () {
    for (final below in [1, 2, 3, 63, 64, 65, 66, 512]) {
      for (final depth in [0, 1, 2, 3, 62, 63, 64, 65, 66]) {
        for (final (open, close) in [('[', ']'), ('{"a":', '}')]) {
          final reader = JsonReader(
            utf8.encode('${open * depth}1${close * depth}'),
            below: below,
          )..read();
          final reason = '$depth levels, below $below';
          expect(reader.gaveUp, depth >= min(below, 65), reason: reason);
        }
      }
    }
  });

  test('a deep body needs no stack to be checked', () {
    const deep = 200000;
    final bytes = utf8.encode('${'[' * deep}1.5${']' * deep}');
    expect(_decode(bytes), isA<List<Object?>>());
  });

  test('keys that share a place among the kept ones, one after another', () {
    // All of a length, with the same letters where the place looks; then of
    // every length on both sides of the longest that is kept.
    final keys = [
      '',
      for (final one in 'abcxyz'.split(''))
        for (final two in 'abcxyz'.split('')) 'k${one}m${two}z',
      for (var length = 1; length <= 40; length++) ...[
        'k' * length,
        'K' * length,
        '${'k' * (length - 1)}\u00e9',
      ],
    ];
    final random = Random(133);
    for (var round = 0; round < 200; round++) {
      keys.shuffle(random);
      same(
        utf8.encode(jsonEncode({for (final (i, key) in keys.indexed) key: i})),
      );
    }
  });
}
