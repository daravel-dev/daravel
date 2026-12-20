import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:test/test.dart';

/// `max_bytes` (#722): a string's UTF-8 length, for byte-limited columns
/// (a MySQL/MariaDB `TEXT` holds 65,535 bytes, one to four per character
/// under utf8mb4), which no character limit (`max`) fits.
void main() {
  Future<Map<String, List<String>>> errors(
    Object? value,
    Object rule, {
    String locale = 'en',
  }) => Validator({'body': value}, {'body': rule}, locale: locale).run();

  Future<bool> ok(Object? value, Object rule) async =>
      (await errors(value, rule)).isEmpty;

  const text = 65535;

  test('ASCII: 65,535 bytes pass, 65,536 fail', () async {
    expect(await ok('a' * text, 'max_bytes:65535'), isTrue);
    expect(await ok('a' * (text + 1), 'max_bytes:65535'), isFalse);
  });

  test('four-byte characters count four: 16,384 of them (65,536 bytes) '
      'fail, which max:65535 lets through', () async {
    final emoji = '\u{1F600}' * 16384;
    expect(utf8.encode(emoji), hasLength(text + 1));
    expect(await ok(emoji, 'max:65535'), isTrue);
    expect(await ok(emoji, 'max_bytes:65535'), isFalse);
    expect(await ok('\u{1F600}' * 16383, 'max_bytes:65535'), isTrue);
  });

  test('a two-byte character on the boundary', () async {
    expect(await ok('${'a' * 65534}é', 'max_bytes:65535'), isFalse);
    expect(await ok('${'a' * 65533}é', 'max_bytes:65535'), isTrue);
  });

  test('each width at its boundary, as utf8.encode counts it', () async {
    for (final (char, width) in [
      ('a', 1),
      ('é', 2),
      ('\u07FF', 2),
      ('\u0800', 3),
      ('€', 3),
      ('\u{FFFF}', 3),
      ('\u{10000}', 4),
      ('\u{10FFFF}', 4),
      // A lone surrogate is written as U+FFFD by utf8.encode: three bytes.
      ('\uD800', 3),
      ('\uDC00', 3),
    ]) {
      expect(utf8.encode(char), hasLength(width), reason: char);
      expect(await ok(char * 3, 'max_bytes:${width * 3}'), isTrue);
      expect(await ok(char * 3, 'max_bytes:${width * 3 - 1}'), isFalse);
    }
    // A lone high surrogate before a character that is not a low one.
    expect(await ok('\uD800a', 'max_bytes:4'), isTrue);
    expect(await ok('\uD800a', 'max_bytes:3'), isFalse);
    expect(await ok('', 'max_bytes:0'), isTrue);
    expect(await ok('a', 'max_bytes:0'), isFalse);
  });

  test('only strings: other types fall through to their own rules', () async {
    expect(await ok(123456789, 'max_bytes:1'), isTrue);
    expect(await ok(['abc', 'def'], 'max_bytes:1'), isTrue);
    expect(await ok({'k': 'abcdef'}, 'max_bytes:1'), isTrue);
    expect(await ok(true, 'max_bytes:1'), isTrue);
    // A number sent as form text is still text, as the column stores it.
    expect(await ok('123456', 'numeric|max_bytes:5'), isFalse);
    expect(await ok(123456789, 'string|max_bytes:100'), isFalse);
  });

  test('the typed rule and the chain mean the same', () async {
    final rule = Rules.maxBytes(4);
    expect(rule.name, 'max_bytes');
    expect(rule.parameters, {'max': 4});
    expect(RuleParser.parseOne('max_bytes:4').parameters, {'max': 4});
    expect(await ok('ééé', Rules.string().maxBytes(6)), isTrue);
    expect(await ok('ééé', Rules.string().maxBytes(5)), isFalse);
    expect(await ok('ééé', Rules.required().string().maxBytes(5)), isFalse);
    expect(await ok('ééé', [Rules.maxBytes(5)]), isFalse);
  });

  test(
    'the message names the limit in bytes, in English and Indonesian',
    () async {
      expect(await errors('ééé', 'max_bytes:5'), {
        'body': ['The body field must not be greater than 5 bytes.'],
      });
      expect(await errors('ééé', 'max_bytes:5', locale: 'id'), {
        'body': ['Kolom body maksimal 5 byte.'],
      });
    },
  );

  test('a validation failure answers 422, like max', () async {
    await expectLater(
      Validator({'body': 'éé'}, {'body': 'max_bytes:3'}).validate(),
      throwsA(
        isA<ValidationException>().having((e) => e.status, 'status', 422),
      ),
    );
  });

  test('the lint accepts it with an integer and flags it without', () {
    expect(InvalidValidationRule.problemIn('string|max_bytes:65535'), isNull);
    expect(InvalidValidationRule.problemIn('max_bytes'), isNotNull);
    expect(InvalidValidationRule.problemIn('max_bytes:1.5'), isNotNull);
    expect(InvalidValidationRule.problemIn('max_bytes:many'), isNotNull);
  });
}
