import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The parameters of rules that also go without: one that Laravel reads is
/// read here, and one that it ignores is ignored (`laravel/framework` 12.75
/// `src/Illuminate/Validation/Concerns/ValidatesAttributes.php`).
void main() {
  Future<bool> passes(Object? value, Object rule) =>
      Validator({'x': value}, {'x': rule}).passes();

  final cases = <(Object, List<Object?>, List<Object?>)>[
    // validateAlpha, validateAlphaDash, validateAlphaNum (:359-411).
    ('alpha', ['aé', 'abc'], ['a1']),
    ('alpha:ascii', ['abc', 'ABC'], ['aé', 'a1', 'ユ', 5]),
    ('alpha_num:ascii', ['abc1'], ['é1', '١', 'a-b']),
    ('alpha_dash:ascii', ['a-b_1'], ['é-1', 'a b']),
    ('alpha:foo', ['aé'], ['a1']),
    ('alpha:foo,ascii', ['aé'], []),
    // validateInteger (:1949-1956), validateNumeric (:2378-2385).
    ('integer', [1, '1', 1.0], ['1.5']),
    ('integer:strict', [1, 0, -3], ['1', 1.0, 1.5, true]),
    ('integer:foo', [1, '1'], ['x']),
    ('numeric', [1, 1.5, '1.5'], ['x']),
    ('numeric:strict', [1, 1.5, 0], ['1', '1.5', 'x']),
    ('numeric:foo', [1, '1'], ['x']),
    // validateUrl (:3138-3141): the schemes that may be used.
    ('url', ['http://a.test', 'https://a.test'], ['a.test']),
    (
      'url:https',
      ['https://a.test', 'HTTPS://a.test/b?c=d'],
      ['http://a.test', 'ftp://a.test'],
    ),
    ('url:http,https', ['http://a.test', 'https://a.test'], ['ftp://a.test']),
    ('url:minecraft,steam', ['steam://run/1'], ['https://a.test', 'steam:1']),
    // validateEmail (:1284-1315), validateImage (:1857-1866) and
    // validateDistinct (:908-912) ignore what they do not know.
    ('email:foo', ['a@b.test'], ['a']),
    ('distinct:foo', [1], []),
    ('boolean:foo', [true, '1'], ['x']),
    // Those without parameters do, too.
    ('string:foo', ['a'], [1]),
    // The rules as objects.
    (Rules.alpha(ascii: true), ['abc'], ['é']),
    (Rules.alphaNum(ascii: true), ['a1'], ['é1']),
    (Rules.alphaDash(ascii: true), ['a-1'], ['é-1']),
    (Rules.integer(strict: true), [1], ['1']),
    (Rules.numeric(strict: true), [1.5], ['1.5']),
    (Rules.url(protocols: ['https']), ['https://a.test'], ['http://a.test']),
    (Rules.uuid(version: 4), [], ['145a1e72-d11d-11e8-a8d5-f2801f1b9fd1']),
    (Rules.nullable().alpha(ascii: true), [null, 'a'], ['é']),
    (Rules.nullable().integer(strict: true), [1], ['1']),
    (Rules.required().url(protocols: ['ftp']), ['ftp://a.test'], ['http://a']),
  ];
  for (final (rule, good, bad) in cases) {
    final shown = rule is String
        ? rule
        : '$rule of ${cases.indexWhere((c) => identical(c.$1, rule))}';
    test('$shown passes $good', () async {
      for (final value in good) {
        expect(await passes(value, rule), isTrue, reason: '$value');
      }
    });
    test('$shown refuses $bad', () async {
      for (final value in bad) {
        expect(await passes(value, rule), isFalse, reason: '$value');
      }
    });
  }

  test('`integer:strict` measures as a number', () async {
    expect(await passes(500, 'integer:strict|max:100'), isFalse);
    expect(await passes(50, 'integer:strict|max:100'), isTrue);
  });

  group('uuid', () {
    // validUuidList, invalidUuidList and uuidVersionList of
    // ValidationValidatorTest.php (:9156-9235), and GUIDs of old Windows,
    // whose variant is not that of RFC 9562.
    const nil = '00000000-0000-0000-0000-000000000000';
    const max = 'FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF';
    const guid = '6B29FC40-CA47-1067-B31D-00DD010662DA';
    const microsoft = '00020906-0000-0000-C000-000000000046';
    const v1 = '145a1e72-d11d-11e8-a8d5-f2801f1b9fd1';
    const v4 = 'a0a2a2d2-0b87-4a18-83f2-2529882be2de';
    const v7 = '0192e4b9-92eb-7aec-8707-1becfb1e3eb7';
    const v8 = '07e80a1f-1629-831f-811f-c595103c91b5';

    const cases = <(String, List<String>, List<String>)>[
      (
        'uuid',
        [nil, max, guid, microsoft, v1, v4, v7, v8],
        [
          'not a valid uuid so we can test this',
          'zf6f8cb0-c57d-11e1-9b21-0800200c9a66',
          '$v1\n',
          '$v1 ',
          ' $v1',
          '3f6f8cb0-c57d-11e1-9b21-0800200c9a6',
          'af6f8cb0c57d11e19b210800200c9a66',
          'ff6f8cb0-c57da-51e1-9b21-0800200c9a66',
        ],
      ),
      ('uuid:0', [nil], [max, v1, v4]),
      ('uuid:1', [v1, guid], [nil, max, v4, v7]),
      ('uuid:4', [v4], [nil, max, v1, v7, microsoft]),
      ('uuid:7', [v7], [nil, v1, v4, v8]),
      ('uuid:8', [v8], [nil, v7, max]),
      ('uuid:max', [max, 'ffffffff-ffff-ffff-ffff-ffffffffffff'], [nil, v8]),
      ('uuid:42', [], [nil, max, v1, v4]),
      // `(int) 'x'` is 0, the nil UUID.
      ('uuid:x', [nil], [v1, v4]),
      // Only one parameter is a version (validateUuid, :3163-3176).
      ('uuid:1,4', [nil, v1, v4, v7], ['x']),
    ];
    for (final (rule, good, bad) in cases) {
      test(rule, () async {
        for (final value in good) {
          expect(await passes(value, rule), isTrue, reason: value);
        }
        for (final value in bad) {
          expect(await passes(value, rule), isFalse, reason: value);
        }
      });
    }

    test('Str.isUuid says the same as `uuid`', () {
      for (final value in cases.first.$2) {
        expect(Str.isUuid(value), isTrue, reason: value);
      }
      for (final value in cases.first.$3) {
        expect(Str.isUuid(value), isFalse, reason: value);
      }
    });
  });
}
