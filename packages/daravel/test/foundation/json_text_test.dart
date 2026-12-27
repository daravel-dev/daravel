import 'dart:convert';
import 'dart:math';

import 'package:daravel/src/foundation/json_text.dart';
import 'package:test/test.dart';

/// `isJsonText` says of every text what `jsonDecode` does with it.
void main() {
  bool decodes(String text) {
    try {
      jsonDecode(text);
      return true;
    } on FormatException {
      return false;
    }
  }

  void expectSame(String text) => expect(
    isJsonText(text),
    decodes(text),
    reason: text.length > 200 ? text.substring(0, 200) : jsonEncode(text),
  );

  const texts = [
    // Whole values.
    '{}', '[]', '{"a":1}', '[1,2]', '"a"', '0', '-0', 'true', 'false', 'null',
    ' \t\r\n{ "a" : [ 1 , { } ] , "b" : null } \n',
    // Numbers.
    '1', '-1', '10', '01', '-01', '00', '-', '--1', '+1', '1.', '.5', '1.5',
    '1.50', '1e5', '1E+5', '1e-05', '1e', '1e+', '1.e5', '1.5e5', '1e5.5',
    '1e999', '123456789012345678901234567890', '0x1A', '1_000', 'NaN',
    'Infinity', '-Infinity', '0.0', '-0.0e-0', '1 2', '١',
    // Words.
    'tru', 'True', 'truex', 'nul', 'falsey', 't', 'nullnull', 'true false',
    // Texts.
    '""', '"', '"a', '"\\"', '"\\""', '"\\\\"', '"\\/"', '"\\b\\f\\n\\r\\t"',
    '"\\a"', '"\\', '"\\u00e9"', '"\\u00E9"', '"\\ud800"', '"\\u12"',
    '"\\u123"', '"\\u12g4"', '"\\u+123"', '"\\U0041"', '"é"', '"\u{1f600}"',
    '"\ud800"', '"\u007f"', '"\u0080"', '"\u2028"', "'a'", '"a" "b"',
    // Objects.
    '{', '}', '{,}', '{"a"}', '{"a":}', '{"a":1,}', '{"a":1 "b":2}', '{a:1}',
    '{"a" 1}', '{1:1}', '{"a":1,"a":2}', '{"a":1}}', '{"a"::1}', '{"":{}}',
    '{"a":1,,"b":2}', '{"a":1;"b":2}', '{"a":{"b":{"c":[]}}}', '{"a":1]',
    // Lists.
    '[', ']', '[,]', '[1,]', '[,1]', '[1 2]', '[1,,2]', '[[]', '[[]]', '[}',
    '[1}', '[[1],{"a":[2]}]', '[]]', '[1]a',
    // Around them.
    '', ' ', '\n', '\ufeff{}', '{}\ufeff', '\u00a0{}', '\u000b{}', '\u000c1',
    '1\u0000', '{} //', '/* */{}', '[1,/**/2]', '{}\u2028',
  ];

  test('of the texts of the grammar', () {
    texts.forEach(expectSame);
    for (var unit = 0; unit < 0x120; unit++) {
      final char = String.fromCharCode(unit);
      for (final text in [
        char, '"$char"', '"\\$char"', '[1$char', '[1$char]', '1$char', //
        '-$char', '1.$char', '1e$char', '"\\u000$char"', '{$char}', 't$char',
        '$char{}', '{}$char', '[$char]', '{"a"$char 1}', 'tru$char',
      ]) {
        expectSame(text);
      }
    }
  });

  test('of whole texts cut and changed at random', () {
    final random = Random(20261227);
    const pieces = [
      '{', '}', '[', ']', ',', ':', '"', '\\', 'a', '0', '1', '9', '-', '+', //
      '.', 'e', 'E', 'true', 'null', ' ', '\n', '\u0001', 'é', '"b"', '\\u00e9',
    ];
    Object? value(int depth) => switch (random.nextInt(depth > 4 ? 6 : 9)) {
      0 => null,
      1 => random.nextBool(),
      2 => random.nextInt(1 << 32) - (1 << 31),
      3 => random.nextDouble() * pow(10, random.nextInt(40) - 20),
      4 => 'text "${random.nextInt(99)}" \\ / é \n \u{1f600}',
      5 => '',
      6 || 7 => {
        for (var i = random.nextInt(4); i > 0; i--)
          'k${random.nextInt(9)}"': value(depth + 1),
      },
      _ => [for (var i = random.nextInt(4); i > 0; i--) value(depth + 1)],
    };
    var whole = 0;
    for (var i = 0; i < 60000; i++) {
      var text = random.nextBool()
          ? jsonEncode(value(0))
          : const JsonEncoder.withIndent(' ').convert(value(0));
      for (var change = random.nextInt(3); change > 0; change--) {
        final at = random.nextInt(text.length + 1);
        final end = min(text.length, at + random.nextInt(3));
        final piece = random.nextInt(3) == 0
            ? ''
            : pieces[random.nextInt(pieces.length)];
        text = text.replaceRange(at, end, piece);
      }
      final decoded = decodes(text);
      whole += decoded ? 1 : 0;
      if (isJsonText(text) != decoded) {
        fail('${jsonEncode(text)}: $decoded expected');
      }
    }
    // Neither answer is rare.
    expect(whole, inInclusiveRange(20000, 50000));
  });

  test('however deep it nests', () {
    for (final depth in [10, 1000, 200000]) {
      expect(isJsonText('[' * depth + ']' * depth), isTrue);
      expect(isJsonText('[' * depth + ']' * (depth - 1)), isFalse);
      expect(isJsonText('${'{"a":' * depth}1${'}' * depth}'), isTrue);
      expect(isJsonText('[' * depth + '}' * depth), isFalse);
    }
  });
}
