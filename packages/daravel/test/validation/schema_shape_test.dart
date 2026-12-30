import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A JSON schema of rules takes what the rules take: a map below a wildcard,
/// the confirming field by its name, null among the values of `in`.
void main() {
  Map<String, Object?> schema(Map<String, Object> rules) =>
      rulesToJsonSchema(rules);
  Object? property(String key, Map<String, Object> rules) =>
      (schema(rules)['properties']! as Map<String, Object?>)[key];

  group('a wildcard below a `map`', () {
    test('says what each value of it is', () async {
      const rules = {'labels': 'map', 'labels.*': 'integer'};
      expect(property('labels', rules), {
        'type': 'object',
        'additionalProperties': {'type': 'integer'},
      });
      expect(
        await Validator(const {
          'labels': {'red': 1},
        }, rules).passes(),
        isTrue,
      );
      expect(
        await Validator(const {
          'labels': [1],
        }, rules).passes(),
        isFalse,
      );
    });

    test('beside named keys, below another wildcard, and nullable', () {
      expect(
        property('prices', {
          'prices': 'nullable|map',
          'prices.base': 'numeric',
          'prices.*': 'integer',
        }),
        {
          'type': ['object', 'null'],
          'properties': {
            'base': {'type': 'number'},
          },
          'additionalProperties': {'type': 'integer'},
        },
      );
      expect(property('rows', {'rows.*': 'map', 'rows.*.*': 'string'}), {
        'type': 'array',
        'items': {
          'type': 'object',
          'additionalProperties': {'type': 'string'},
        },
      });
    });

    test('without `map` it is a list, as before', () {
      for (final rule in ['array', 'list', 'required']) {
        expect(property('tags', {'tags': rule, 'tags.*': 'string'}), {
          'type': 'array',
          'items': {'type': 'string'},
        });
      }
    });
  });

  group('confirmed', () {
    test('with a field asks for that one', () {
      final of = schema({'pin': 'required|string|confirmed:repeat'});
      expect(of['properties'], {
        'pin': {'type': 'string'},
        'repeat': {'type': 'string', 'description': 'Must match `pin`.'},
      });
      expect(of['required'], ['pin', 'repeat']);
    });

    test('with a field that has rules of its own keeps them', () {
      final of = schema({
        'repeat': 'required|string|max:9',
        'pin': 'required|string|confirmed:repeat',
      });
      expect(of['properties'], {
        'repeat': {'type': 'string', 'maxLength': 9},
        'pin': {'type': 'string'},
      });
      expect(of['required'], ['repeat', 'pin']);
    });

    test('with a field of another place, named from the root', () {
      final of = schema({
        'user.pin': 'required|string|confirmed:check.pin',
        'rows.*.pin': 'string|confirmed:rows.*.again',
      });
      final properties = of['properties']! as Map<String, Object?>;
      expect(properties['check'], {
        'type': 'object',
        'properties': {
          'pin': {'type': 'string', 'description': 'Must match `user.pin`.'},
        },
        'required': ['pin'],
      });
      expect((properties['user']! as Map)['properties'], {
        'pin': {'type': 'string'},
      });
      expect(((properties['rows']! as Map)['items'] as Map)['properties'], {
        'pin': {'type': 'string'},
        'again': {'type': 'string', 'description': 'Must match `rows.*.pin`.'},
      });
    });

    test('null is taken for it where the field takes null', () {
      for (final (rule, other) in const [
        ('confirmed:repeat', 'repeat'),
        ('confirmed', 'pin_confirmation'),
      ]) {
        expect(property(other, {'pin': 'nullable|string|$rule'}), {
          'type': ['string', 'null'],
          'description': 'Must match `pin`.',
        });
        expect(property(other, {'pin': 'required|nullable|string|$rule'}), {
          'type': 'string',
          'description': 'Must match `pin`.',
        });
        expect(property(other, {'pin': 'nullable|$rule'}), {
          'nullable': true,
          'description': 'Must match `pin`.',
        });
      }
    });

    test('two fields with one: required where either is', () {
      for (final keys in const [
        ['pin', 'code'],
        ['code', 'pin'],
      ]) {
        final of = schema({
          for (final key in keys)
            key: key == 'pin'
                ? 'required|string|confirmed:repeat'
                : 'nullable|string|confirmed:repeat',
        });
        expect((of['properties']! as Map)['repeat'], {
          'type': 'string',
          'description': 'Must match `${keys.first}` and `${keys.last}`.',
        });
        expect(of['required'], ['pin', 'repeat']);
      }
      expect(
        property('repeat', {
          'n': 'integer|confirmed:repeat',
          's': 'nullable|string|confirmed:repeat',
        }),
        {'nullable': true, 'description': 'Must match `n` and `s`.'},
      );
    });

    test('without one asks for the `_confirmation`, as before', () {
      final of = schema({'pin': 'required|string|confirmed'});
      expect((of['properties']! as Map).keys, ['pin', 'pin_confirmation']);
      expect(of['required'], ['pin', 'pin_confirmation']);
    });
  });

  group('nullable beside in', () {
    test('null is one of the values', () async {
      const rules = {'color': 'nullable|string|in:red,blue'};
      expect(property('color', rules), {
        'type': ['string', 'null'],
        'enum': ['red', 'blue', null],
      });
      expect(await Validator(const {'color': null}, rules).passes(), isTrue);
    });

    test('without a type too, and of the elements', () {
      expect(property('color', {'color': 'nullable|in:red'}), {
        'nullable': true,
        'enum': ['red', null],
      });
      expect(
        property('colors', {
          'colors': 'nullable|array|in:red',
          'colors.*': 'nullable|string',
        }),
        {
          'type': ['array', 'null'],
          'items': {
            'type': ['string', 'null'],
            'enum': ['red'],
          },
        },
      );
    });

    test('where null is refused it is not one', () {
      expect(property('color', {'color': 'required|nullable|string|in:red'}), {
        'type': 'string',
        'enum': ['red'],
      });
    });
  });
}
