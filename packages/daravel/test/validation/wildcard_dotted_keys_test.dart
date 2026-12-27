import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A data key that holds a `.` or a `*` is one key, as in Laravel: its
/// `Validator::parseData` puts placeholders in such keys before any rule
/// runs and writes them back as they were in the error keys and in
/// `validated()` (`laravel/framework` 12.x
/// `src/Illuminate/Validation/Validator.php` :394-447, :1034-1057). A `*`
/// of a rule key matches it whole; its error key is the keys joined with
/// dots, as they are (#832).
void main() {
  Future<Map<String, List<String>>> errors(
    Map<String, Object?> data,
    Map<String, Object> rules, {
    Map<String, String> messages = const {},
    Map<String, String> attributes = const {},
  }) =>
      Validator(data, rules, messages: messages, attributes: attributes).run();

  group('a dotted key under a wildcard is one key', () {
    test('its rules run (the case of #832)', () async {
      expect(
        await errors(
          {
            'items': {
              'a.b': {'role': 'admin'},
            },
          },
          {'items.*.role': 'in:member'},
        ),
        {
          'items.a.b.role': ['The selected items.a.b.role is invalid.'],
        },
      );
    });

    test('a value that is there is found: `required` passes', () async {
      expect(
        await errors(
          {
            'items': {
              'a.b': {'role': 'member'},
            },
          },
          {'items.*.role': 'required|in:member'},
        ),
        isEmpty,
      );
    });

    test('a top-level wildcard matches a dotted key', () async {
      expect((await errors({'a.b': 5}, {'*': 'string'})).keys, ['a.b']);
    });

    test('nested wildcards: each dotted key is one level', () async {
      final data = {
        'items': {
          'x.y': {
            'tags': {'p.q': 5, 'r': 'ok'},
          },
        },
      };
      final rules = {'items.*.tags.*': 'string'};
      expect((await errors(data, rules)).keys, ['items.x.y.tags.p.q']);
      final validator = Validator({
        'items': {
          'x.y': {
            'tags': {'p.q': 'ok'},
          },
        },
      }, rules);
      expect((await validator.validate()).toMap(), {
        'items': {
          'x.y': {
            'tags': {'p.q': 'ok'},
          },
        },
      });
    });

    test('a key that holds an asterisk is that key, not a wildcard', () async {
      expect(
        (await errors(
          {
            'items': {
              'a.*': {'role': 'admin'},
              'c': {'role': 'member'},
            },
          },
          {'items.*.role': 'in:member'},
        )).keys,
        ['items.a.*.role'],
      );
    });

    test('the error bag of a failed validate() is keyed the same', () async {
      final validator = Validator(
        {
          'items': {
            'a.b': {'role': 'admin'},
          },
        },
        {'items.*.role': 'in:member'},
      );
      await expectLater(
        validator.validate(),
        throwsA(
          isA<ValidationException>().having(
            (e) => e.errors.keys,
            'errors.keys',
            ['items.a.b.role'],
          ),
        ),
      );
    });
  });

  group('validated() keeps the key as sent', () {
    test('a dotted key stays one key of its map', () async {
      final validator = Validator(
        {
          'items': {
            'a.b': {'role': 'member', 'extra': 'dropped'},
          },
        },
        {'items.*.role': 'in:member'},
      );
      final out = await validator.validate();
      expect(out.toMap(), {
        'items': {
          'a.b': {'role': 'member'},
        },
      });
    });

    test('an excluded field under a dotted key is left out', () async {
      final validator = Validator(
        {
          'items': {
            'a.b': {'secret': 's', 'name': 'n'},
          },
        },
        {'items.*.secret': 'exclude', 'items.*.name': 'string'},
      );
      expect((await validator.validate()).toMap(), {
        'items': {
          'a.b': {'name': 'n'},
        },
      });
    });

    test('a dotted key and the levels it reads like stay apart', () async {
      final validator = Validator(
        {
          'items': {
            'a.b': 'one',
            'a': {'b': 'two'},
          },
        },
        {'items.*': 'required', 'items.*.*': 'string'},
      );
      expect((await validator.validate()).toMap(), {
        'items': {
          'a.b': 'one',
          'a': {'b': 'two'},
        },
      });
    });
  });

  group('rules that read another field from a dotted key', () {
    test('a dependent rule resolves its `*` to the dotted key', () async {
      final rules = {'items.*.role': 'required_if:items.*.type,admin'};
      expect(
        (await errors({
          'items': {
            'a.b': {'type': 'admin'},
          },
        }, rules)).keys,
        ['items.a.b.role'],
      );
      expect(
        await errors({
          'items': {
            'a.b': {'type': 'admin', 'role': 'r'},
          },
        }, rules),
        isEmpty,
      );
    });

    test('confirmed reads the sibling of a dotted key', () async {
      final rules = {'items.*.pin': 'confirmed'};
      expect(
        await errors({
          'items': {
            'a.b': {'pin': '1', 'pin_confirmation': '1'},
          },
        }, rules),
        isEmpty,
      );
      expect(
        (await errors({
          'items': {
            'a.b': {'pin': '1', 'pin_confirmation': '2'},
          },
        }, rules)).keys,
        ['items.a.b.pin'],
      );
    });

    test('confirmed reads a key that holds an asterisk as it is', () async {
      // `items.x*.pin_confirmation`: the `*` of the key is not replaced by
      // the key again (`items.xx*.pin_confirmation`).
      final rules = {'items.*.pin': 'confirmed'};
      expect(
        await errors({
          'items': {
            'x*': {'pin': '1', 'pin_confirmation': '1'},
          },
        }, rules),
        isEmpty,
      );
      expect(
        (await errors({
          'items': {
            'x*': {'pin': '1', 'pin_confirmation': '2'},
            'xx*': {'pin_confirmation': '1'},
          },
        }, rules)).keys,
        ['items.x*.pin'],
      );
    });

    test('distinct compares the value under a dotted key', () async {
      expect(
        (await errors(
          {
            'items': {'a.b': 'x', 'c': 'x', 'd': 'y'},
          },
          {'items.*': 'distinct'},
        )).keys.toSet(),
        {'items.a.b', 'items.c'},
      );
      expect(
        await errors(
          {
            'items': {'a.b': 'x', 'c': 'y'},
          },
          {'items.*': 'distinct'},
        ),
        isEmpty,
      );
    });

    test('forEachNested gives its rules to the keys of a dotted key', () async {
      Map<String, Object> rules() => {
        'items.*': [
          Rules.forEachNested(
            (item) => {
              'role': [
                Rules.inList(const ['member']),
              ],
            },
          ),
        ],
      };
      expect(
        (await errors({
          'items': {
            'a.b': {'role': 'admin'},
          },
        }, rules())).keys,
        ['items.a.b.role'],
      );
      // `items.*` has rules for its keys only, so the element comes with
      // those, under its key as sent.
      final validator = Validator({
        'items': {
          'a.b': {'role': 'member', 'extra': 'left out'},
        },
      }, rules());
      expect((await validator.validate()).toMap(), {
        'items': {
          'a.b': {'role': 'member'},
        },
      });
    });

    test('forEachNested under a key `*` stays under that key', () async {
      // The concrete `items.*` is the key `*`, not every key of `items`.
      final seen = <String>[];
      await Validator(
        {
          'items': {
            '*': {'role': 'member'},
            'c': {'role': 'admin'},
          },
        },
        {
          'items.*': [
            Rules.forEachNested(
              (item) => {
                'role': [
                  Rules.custom((context) {
                    seen.add(context.attribute);
                    return null;
                  }),
                ],
              },
            ),
          ],
        },
      ).run();
      expect(seen, ['items.*.role', 'items.c.role']);
    });
  });

  group('names and messages, as Laravel finds them', () {
    // Laravel matches a `*` of a custom attribute or message key with
    // `[^.]*` against the attribute with its dots written back
    // (`FormatsMessages::getAttributeFromLocalArray`, `getFromLocalArray`,
    // 12.x :100-146, :352-369), so the rule key's own entries do not name
    // a dotted key; the attribute's own do.
    test('the :attribute of a dotted key is the key itself', () async {
      final result = await errors(
        {
          'items': {
            'a.b': {'role': 'admin'},
            'c': {'role': 'admin'},
          },
        },
        {'items.*.role': 'in:member'},
        attributes: {'items.*.role': 'role'},
      );
      expect(result, {
        'items.a.b.role': ['The selected items.a.b.role is invalid.'],
        'items.c.role': ['The selected role is invalid.'],
      });
    });

    test('a custom name for the dotted attribute itself applies', () async {
      final result = await errors(
        {
          'items': {
            'a.b': {'role': 'admin'},
          },
        },
        {'items.*.role': 'in:member'},
        attributes: {'items.a.b.role': 'the role of a.b'},
      );
      expect(result['items.a.b.role'], [
        'The selected the role of a.b is invalid.',
      ]);
    });

    test('a message for the rule key does not apply; one for the '
        'attribute does', () async {
      final data = {
        'items': {
          'a.b': {'role': 'admin'},
          'c': {'role': 'admin'},
        },
      };
      expect(
        await errors(
          data,
          {'items.*.role': 'in:member'},
          messages: {'items.*.role.in': 'Pick member.'},
        ),
        {
          'items.a.b.role': ['The selected items.a.b.role is invalid.'],
          'items.c.role': ['Pick member.'],
        },
      );
      expect(
        (await errors(
          data,
          {'items.*.role': 'in:member'},
          messages: {'items.a.b.role.in': 'Not a.b.'},
        ))['items.a.b.role'],
        ['Not a.b.'],
      );
    });

    test(':other of a dependent rule resolved to a dotted key', () async {
      final result = await errors(
        {
          'items': {
            'a.b': {'pin': '1', 'other': '2'},
          },
        },
        {'items.*.pin': 'same:items.*.other'},
        attributes: {'items.*.other': 'other pin'},
      );
      expect(result['items.a.b.pin'], [
        'The items.a.b.pin field must match items.a.b.other.',
      ]);
    });
  });

  // `$this->rules` is keyed by the placeholders too, so a rule that asks for
  // the rules of a field (`shouldConvertToBoolean`, `getDateFormat`) never
  // finds those of the other.
  group('`c` below the key `a.b` and below `b` of `a` are two fields', () {
    test('for a rule that asks whether the other is a boolean', () async {
      final data = {
        'a.b': {'c': '1'},
        'a': {
          'b': {'c': 'yes'},
        },
      };
      // PHP's `'yes' == true`, and `'yes' == 'true'` is false.
      expect(
        await errors(data, {
          '*.c': 'boolean',
          'note': 'required_if:a.b.c,true',
        }),
        isEmpty,
      );
      expect(
        (await errors(data, {
          'a.b.c': 'boolean',
          'note': 'required_if:a.b.c,true',
        })).keys,
        ['a.b.c', 'note'],
      );
    });

    test('for a date rule that asks for the format of its own', () async {
      final data = {
        'a.b': {'c': '05/02/2026'},
        'a': {
          'b': {'c': '2026-02-01'},
        },
      };
      expect(
        await errors(data, {
          '*.c': 'date_format:d/m/Y|after:01/01/2026',
          'a.b.c': 'after:2026-01-01',
        }),
        isEmpty,
      );
    });

    test('for `exists` once one of them has failed', () async {
      final asked = <Object?>[];
      final rule = Rules.custom((c) {
        asked.add(c.value);
        return null;
      });
      expect(
        await errors(
          {
            'a.b': {'c': 'x'},
            'a': {
              'b': {'c': 7},
            },
          },
          {
            '*.c': [Rules.integer(), _Exists(rule)],
            'a.b.c': [Rules.integer(), _Exists(rule)],
          },
        ),
        {
          'a.b.c': ['The a.b.c field must be an integer.'],
        },
      );
      expect(asked, [7]);
    });
  });
}

/// [_rule] under the name of the rule that asks the database.
final class _Exists extends Rule {
  const _Exists(this._rule);

  final Rule _rule;

  @override
  String get name => 'exists';

  @override
  FutureOr<String?> passes(ValidationContext c) => _rule.passes(c);
}
