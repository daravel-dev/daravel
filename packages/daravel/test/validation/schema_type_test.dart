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
}
