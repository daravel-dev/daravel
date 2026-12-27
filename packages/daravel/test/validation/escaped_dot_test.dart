import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `a\.b` in a rule key is the key `a.b` itself, not `b` below `a`, and so
/// in a field a rule names, as in Laravel (`laravel/framework` 12.75
/// `src/Illuminate/Validation/Validator.php` :1279-1296 and :1756-1759
/// `encodeAttributeWithPlaceholder`, :805-815 `replaceDotInParameters`).
/// Errors, messages and `validated()` have the key with its dot alone.
void main() {
  Future<Map<String, List<String>>> errors(
    Map<String, Object?> data,
    Map<String, Object> rules, {
    Map<String, String> messages = const {},
    Map<String, String> attributes = const {},
  }) =>
      Validator(data, rules, messages: messages, attributes: attributes).run();

  Future<Map<String, Object?>> validated(
    Map<String, Object?> data,
    Map<String, Object> rules,
  ) async => (await Validator(data, rules).validate()).toMap();

  group('the key of a rule', () {
    // testValidateWithDotInKey and testPassingSlashVulnerability of
    // ValidationValidatorTest.php (:7640-7780).
    final cases = <(Map<String, Object?>, String, List<String>)>[
      (
        {
          'foo': {'bar': 'valid'},
          'foo.bar': '',
        },
        r'foo\.bar',
        ['foo.bar'],
      ),
      (
        {
          'foo': {'bar': ''},
          'foo.bar': 'zxc',
        },
        r'foo\.bar',
        [],
      ),
      (
        {
          'foo': {'bar': ''},
          'foo.bar': 'valid',
        },
        'foo.bar',
        ['foo.bar'],
      ),
      (
        {
          'foo': {'bar.baz': ''},
        },
        r'foo.bar\.baz',
        ['foo.bar.baz'],
      ),
      (
        {
          'foo': [
            {'bar.baz': ''},
            {'bar.baz': 'x'},
            {
              'bar': {'baz': 'x'},
            },
          ],
        },
        r'foo.*.bar\.baz',
        ['foo.0.bar.baz', 'foo.2.bar.baz'],
      ),
      (
        {
          'a.b': {
            'c.d': [''],
          },
        },
        r'a\.b.c\.d.*',
        ['a.b.c.d.0'],
      ),
      // The first backslash is the key's.
      ({r'a\.b': ''}, r'a\\.b', [r'a\.b']),
    ];
    for (final (data, key, failing) in cases) {
      test('$key of $data', () async {
        expect((await errors(data, {key: 'required'})).keys, failing);
      });
    }

    test('the value is the one of the key', () async {
      final data = {
        'foo': {'bar': 'valid'},
        'foo.bar': 'invalid',
        'foo->bar': 'valid',
      };
      expect(await errors(data, {r'foo\.bar': 'required|in:valid'}), {
        'foo.bar': ['The selected foo.bar is invalid.'],
      });
    });

    test('failed() has the key with its dot', () async {
      final validator = Validator({}, {r'a\.b': 'required'});
      await validator.run();
      expect(validator.failed(), {
        'a.b': ['required'],
      });
    });

    test('in what forEachNested gives', () async {
      expect(
        (await errors(
          {
            'items': [
              {'a.b': 5},
            ],
          },
          {
            'items.*': Rules.forEachNested(
              (item) => {
                r'a\.b': [Rules.string()],
              },
            ),
          },
        )).keys,
        ['items.0.a.b'],
      );
    });
  });

  group('validated()', () {
    test('gives the key, not the one below', () async {
      expect(
        await validated(
          {
            'foo': {'bar': 1},
            'foo.bar': 'valid',
          },
          {r'foo\.bar': 'required|in:valid'},
        ),
        {'foo.bar': 'valid'},
      );
    });

    test('gives both when both have rules', () async {
      final data = {
        'a.b': 1,
        'a': {'b': 2, 'c': 3},
      };
      expect(await validated(data, {r'a\.b': 'integer', 'a.b': 'integer'}), {
        'a.b': 1,
        'a': {'b': 2},
      });
    });

    test('an array with rules below it has the keys of these', () async {
      expect(
        await validated(
          {
            'a.b': {'c': 1, 'd': 2},
          },
          {r'a\.b': 'array', r'a\.b.c': 'integer'},
        ),
        {
          'a.b': {'c': 1},
        },
      );
    });
  });

  group('messages', () {
    test('of the field are written with the dot alone', () async {
      expect(
        await errors(
          {},
          {r'a\.b': 'required'},
          messages: {'a.b.required': 'Own :attribute.'},
          attributes: {'a.b': 'name'},
        ),
        {
          'a.b': ['Own name.'],
        },
      );
    });

    // The names Laravel compares have no backslash any more.
    test('written with the escaped dot are nobody\'s', () async {
      expect(
        await errors(
          {},
          {r'a\.b': 'required'},
          messages: {r'a\.b.required': 'Own.'},
          attributes: {r'a\.b': 'name'},
        ),
        {
          'a.b': ['The a.b field is required.'],
        },
      );
    });

    test('of the rule key: `*` is the key at its place', () async {
      Future<List<String>?> of(Map<String, Object?> items) async =>
          (await errors(
            {'items': items},
            {r'items.*.a\.b': 'required'},
            messages: {'items.*.a.b.required': 'Own :attribute.'},
            attributes: {'items.*.a.b': 'name'},
          )).values.single;
      expect(
        await of({
          '0': {'a.b': ''},
        }),
        ['Own name.'],
      );
      // `[^.]*` does not match `x.y`.
      expect(
        await of({
          'x.y': {'a.b': ''},
        }),
        ['The items.x.y.a.b field is required.'],
      );
    });
  });

  group('a field that a rule names', () {
    // testParsingArrayKeysWithDotWhenTestingExistence (:7680-7706).
    final bar = {'foo.bar': 'valid'};
    final cases = <(String, String, bool)>[
      ('', r'required_with:bar.foo\.bar', false),
      ('', r'required_with_all:bar.foo\.bar', false),
      ('valid', r'required_without:bar.foo\.bar', true),
      ('', r'required_without:bar.foo\.bar', true),
      ('', r'required_without_all:bar.foo\.bar', true),
      ('valid', r'same:bar.foo\.bar', true),
      ('other', r'same:bar.foo\.bar', false),
      ('valid', r'different:bar.foo\.bar', false),
      ('', r'required_unless:bar.foo\.bar,valid', true),
      ('', r'required_if:bar.foo\.bar,valid', false),
      ('x', r'prohibited_if:bar.foo\.bar,valid', false),
      ('longer', r'gt:bar.foo\.bar', true),
      ('abc', r'gt:bar.foo\.bar', false),
    ];
    for (final (value, rule, passes) in cases) {
      test('$rule of "$value"', () async {
        final validator = Validator({'foo': value, 'bar': bar}, {'foo': rule});
        expect(await validator.passes(), passes);
      });
    }

    test('dates, `boolean` and `date_format` of the other field', () async {
      expect(
        (await errors(
          {'a.b': '01/02/2026', 'c': '31/01/2026', 'on.x': '1', 'd': ''},
          {
            r'a\.b': 'date_format:d/m/Y',
            'c': r'date_format:d/m/Y|after:a\.b',
            r'on\.x': 'boolean',
            'd': r'required_if:on\.x,true',
          },
        )).keys,
        ['c', 'd'],
      );
    });

    test('messages name it with the dot alone', () async {
      // testDotPlaceholdersInParametersAreReplacedIn (:7755-7775).
      expect(
        await errors({}, {'name': r'required_without:user\.name,admin\.name'}),
        {
          'name': [
            'The name field is required when user.name / admin.name is not '
                'present.',
          ],
        },
      );
      expect(
        await errors(
          {'x': 1},
          {'x': r'same:a\.b'},
          attributes: {'a.b': 'other name'},
        ),
        {
          'x': ['The x field must match other name.'],
        },
      );
    });

    test('below a wildcard', () async {
      expect(
        (await errors(
          {
            'items': [
              {'x': 1, 'a.b': 1},
              {'x': 1, 'a.b': 2},
            ],
          },
          {'items.*.x': r'same:items.*.a\.b'},
        )).keys,
        ['items.1.x'],
      );
    });
  });

  group('exclude', () {
    test('leaves out the key, not the one below', () async {
      final data = {
        'a.b': 1,
        'a': {'b': 2},
      };
      expect(await validated(data, {r'a\.b': 'exclude', 'a.b': 'integer'}), {
        'a': {'b': 2},
      });
      expect(await validated(data, {'a.b': 'exclude', r'a\.b': 'integer'}), {
        'a.b': 1,
      });
    });

    test('looks at the key', () async {
      expect(
        await validated(
          {'a.b': 'yes', 'p': 1, 'q': 2},
          {'p': r'exclude_if:a\.b,yes', 'q': r'exclude_with:c\.d|integer'},
        ),
        {'q': 2},
      );
    });
  });

  test('the JSON schema has the key as one property', () {
    expect(
      rulesToJsonSchema({
        r'a\.b': r'required|string',
        'a.b': 'integer',
      })['properties'],
      {
        'a.b': {'type': 'string'},
        'a': {
          'type': 'object',
          'properties': {
            'b': {'type': 'integer'},
          },
        },
      },
    );
  });
}
