import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The type, lengths and pattern in the JSON schema of rules that say more
/// than one thing of a field: what the server takes, the schema takes.
void main() {
  Object? property(String rules) =>
      (rulesToJsonSchema({'n': rules})['properties']!
          as Map<String, Object?>)['n'];
  Future<bool> takes(Object? value, String rules) =>
      Validator({'n': value}, {'n': rules}).passes();

  group('a text of digits', () {
    test('is a text, wherever the rule for it stands', () async {
      for (final rules in const [
        'string|numeric|digits:6',
        'numeric|string|digits:6',
        'string|integer|digits:6',
        r'integer|regex:/^\d+$/|digits:6',
        r'regex:/^\d+$/|integer|digits:6',
      ]) {
        expect(property(rules), containsPair('type', 'string'), reason: rules);
        expect(await takes('123456', rules), isTrue, reason: rules);
        expect(await takes(123456, rules), isFalse, reason: rules);
      }
    });

    test('has no length from a rule that bounds its number', () async {
      const rules = 'string|numeric|min:10|max:99';
      expect(property(rules), {'type': 'string'});
      expect(await takes('12', rules), isTrue);
      expect(await takes('123456789012', rules), isFalse);
      expect(property('string|decimal:2|min:10'), {'type': 'string'});
      expect(await takes('12.50', 'string|decimal:2|min:10'), isTrue);
    });

    test('has the values of `in` as texts', () {
      expect(property('string|integer|in:1,2'), {
        'type': 'string',
        'enum': ['1', '2'],
      });
      expect(property('integer|string|in:1,2'), {
        'type': 'string',
        'enum': ['1', '2'],
      });
    });
  });

  test('a number under date_format stays a number', () async {
    for (final rules in const [
      'integer|date_format:Y',
      'date_format:Y|integer',
    ]) {
      expect(property(rules), {'type': 'integer'});
      expect(await takes(2026, rules), isTrue);
    }
  });

  group('a pattern', () {
    test(
      'that a schema cannot say as the server reads it is left out',
      () async {
        for (final (rule, value) in const [
          (r'regex:/^[a-z]+$/i', 'ABC'),
          (r'regex:/^b$/m', 'a\nb'),
          (r'regex:/^a.b$/s', 'a\nb'),
          // No pattern of the dialect, which reads it with `u`: a validator
          // refuses the whole document for it.
          (r'regex:/^[a-z\_]+$/', 'a_b'),
        ]) {
          expect(property('required|$rule'), {'type': 'string'}, reason: rule);
          expect(await takes(value, rule), isTrue, reason: rule);
        }
      },
    );

    test('is there otherwise', () {
      for (final pattern in const [r'^[a-z\-]+$', r'^\d{4}$', r'^\p{L}+$']) {
        expect(property('regex:/$pattern/u'), {
          'type': 'string',
          'pattern': pattern,
        });
      }
      expect(property(r'regex:/^\d{4}$/'), {
        'type': 'string',
        'pattern': r'^\d{4}$',
      });
    });
  });

  test('a length is a whole number and not below zero', () async {
    expect(property('string|min:1.5|max:3.5'), {
      'type': 'string',
      'minLength': 2,
      'maxLength': 3,
    });
    expect(await takes('ab', 'string|min:1.5|max:3.5'), isTrue);
    expect(await takes('a', 'string|min:1.5|max:3.5'), isFalse);
    expect(property('list|between:-1,2.5'), {
      'type': 'array',
      'minItems': 0,
      'maxItems': 2,
    });
    // A number keeps its bounds.
    expect(property('numeric|between:-1.5,2.5'), {
      'type': 'number',
      'minimum': -1.5,
      'maximum': 2.5,
    });
  });
}
