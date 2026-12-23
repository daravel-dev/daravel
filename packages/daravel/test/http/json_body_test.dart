import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/json_body.dart';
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

void main() {
  void same(List<int> bytes) => expect(
    _outcome(() => decodeJsonBody(Uint8List.fromList(bytes))),
    _outcome(() => _reference(bytes)),
    reason: '$bytes ${latin1.decode(bytes)}',
  );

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

  test('a deep body needs no stack to be checked', () {
    const deep = 200000;
    final bytes = utf8.encode('${'[' * deep}1.5${']' * deep}');
    expect(decodeJsonBody(bytes), isA<List<Object?>>());
  });
}
