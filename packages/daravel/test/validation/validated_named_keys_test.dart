import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `validated()` gives what the rules name, at every depth. The rows marked
/// with nothing are what Laravel 12.75 and 13.42 answer for the same input
/// and rules (run there, `Validator::validated`); the few that differ say
/// how.
void main() {
  tearDown(Validator.excludeUnvalidatedArrayKeys);

  Future<Map<String, Object?>> validated(
    Map<String, Object?> data,
    Map<String, Object> rules,
  ) async => (await Validator(data, rules).validate()).toMap();

  const user = {
    'user': {'name': 'Ann', 'note': 'x'},
  };
  const items = {
    'items': [
      {'id': 1, 'note': 'x'},
      {'id': 2, 'note': 'y'},
    ],
  };
  const named = {
    'user': {'name': 'Ann'},
  };

  final rows =
      <
        String,
        (Map<String, Object?>, Map<String, Object>, Map<String, Object?>)
      >{
        'an array with rules below it': (
          user,
          {'user': 'array', 'user.name': 'string'},
          named,
        ),
        'the rule below written first': (
          user,
          {'user.name': 'string', 'user': 'array'},
          named,
        ),
        'a map (a rule of Daravel)': (
          user,
          {'user': 'map', 'user.name': 'string'},
          named,
        ),
        'Rules.array()': (
          user,
          {
            'user': [Rules.required(), Rules.array()],
            'user.name': 'string',
          },
          named,
        ),
        'an array a condition gives': (
          user,
          {
            'user': Rules.when(true, [Rules.array()]),
            'user.name': 'string',
          },
          named,
        ),
        'no rule below: all of it': (user, {'user': 'array'}, user),
        'the child is not in the input: no parent either': (
          {
            'user': {'note': 'x'},
          },
          {'user': 'array', 'user.name': 'string'},
          {},
        ),
        'nor when the parent is empty': (
          {'user': <String, Object?>{}},
          {'user': 'array', 'user.name': 'string'},
          {},
        ),
        'a parent that is null stays null': (
          {'user': null},
          {'user': 'nullable|array', 'user.name': 'string'},
          {'user': null},
        ),
        'array:name,note names its keys': (
          user,
          {'user': 'array:name,note', 'user.name': 'string'},
          user,
        ),
        'a parent without an array rule is named whole': (
          user,
          {'user': 'required', 'user.name': 'string'},
          user,
        ),
        'elements of a list': (
          items,
          {'items': 'array', 'items.*.id': 'integer'},
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'under the list rule': (
          items,
          {'items': 'list', 'items.*.id': 'integer'},
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'elements with an array rule of their own': (
          items,
          {'items': 'array', 'items.*': 'array', 'items.*.id': 'integer'},
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'elements whose array rule forEach gives': (
          items,
          {
            'items': 'array',
            'items.*': Rules.forEach((item) => [Rules.array()]),
            'items.*.id': 'integer',
          },
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'keys forEachNested gives': (
          items,
          {
            'items': 'array',
            'items.*': Rules.forEachNested(
              (item) => {
                'id': [Rules.integer()],
              },
            ),
          },
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'keys forEachNested gives, the parent without a rule': (
          items,
          {
            'items.*': Rules.forEachNested(
              (item) => {
                'id': [Rules.integer()],
              },
            ),
          },
          {
            'items': [
              {'id': 1},
              {'id': 2},
            ],
          },
        ),
        'an element forEachNested gave rules, and another rule': (
          items,
          {
            'items.*': Rules.forEachNested(
              (item) => {
                'id': [Rules.integer()],
              },
            ),
            'items.1': 'required',
          },
          {
            'items': [
              {'id': 1},
              {'id': 2, 'note': 'y'},
            ],
          },
        ),
        'an element with nothing named, before one that has: null in its '
            'place (Laravel leaves the index out)': (
          {
            'items': [
              {'note': 'x'},
              {'id': 2},
            ],
          },
          {'items': 'array', 'items.*.id': 'integer'},
          {
            'items': [
              null,
              {'id': 2},
            ],
          },
        ),
        'no element has a named key': (
          {
            'items': [
              {'note': 'x'},
            ],
          },
          {'items': 'array', 'items.*.id': 'integer'},
          {},
        ),
        'an empty list stays an empty list': (
          {'items': <Object?>[]},
          {'items': 'array', 'items.*.id': 'integer'},
          {'items': <Object?>[]},
        ),
        'every element named': (
          {
            'items': ['a', 'b'],
          },
          {'items': 'array', 'items.*': 'string'},
          {
            'items': ['a', 'b'],
          },
        ),
        'an element named whole beside the wildcard': (
          items,
          {'items': 'array', 'items.*.id': 'integer', 'items.0': 'required'},
          {
            'items': [
              {'id': 1, 'note': 'x'},
              {'id': 2},
            ],
          },
        ),
        'a wildcard below that meets nothing: nothing but the empty parent '
            '(Laravel gives the parent whole)': (
          user,
          {'user': 'array', 'user.tags.*': 'string'},
          {'user': <String, Object?>{}},
        ),
        'an array inside a parent named whole (Laravel gives the inner one '
            'whole)': (
          {
            'user': {
              'meta': {'x': 1, 'y': 2},
              'z': 1,
            },
          },
          {'user': 'required', 'user.meta': 'array', 'user.meta.x': 'integer'},
          {
            'user': {
              'meta': {'x': 1},
              'z': 1,
            },
          },
        ),
        'an array inside array:keys, the same': (
          {
            'user': {
              'name': 'Ann',
              'meta': {'x': 1, 'y': 2},
            },
          },
          {
            'user': 'array:name,meta',
            'user.meta': 'array',
            'user.meta.x': 'integer',
          },
          {
            'user': {
              'name': 'Ann',
              'meta': {'x': 1},
            },
          },
        ),
        'a child left out by exclude alone: the rest of the parent': (
          user,
          {'user': 'array', 'user.note': 'exclude'},
          named,
        ),
        'a child left out by exclude beside other rules: the same': (
          user,
          {'user': 'array', 'user.note': 'nullable|exclude|string'},
          named,
        ),
        'a child left out beside a named one': (
          {
            'user': {'name': 'Ann', 'note': 'x', 'more': 1},
          },
          {'user': 'array', 'user.note': 'exclude', 'user.name': 'string'},
          named,
        ),
        'a child a condition leaves out: the parent does not open for it '
            '(Laravel gives the rest of the parent)': (
          {
            'type': 'a',
            'user': {'name': 'Ann', 'note': 'x'},
          },
          {'user': 'array', 'user.note': 'exclude_if:type,a|string'},
          {'user': <String, Object?>{}},
        ),
        'a rule below a second wildcard that meets nothing: nor for that one '
            '(Laravel gives the whole element)': (
          {
            'items': [
              {'admin': true},
            ],
          },
          {'items.*': 'array', 'items.*.tags.*': 'string'},
          {
            'items': [<String, Object?>{}],
          },
        ),
        'three levels': (
          {
            'a': {
              'b': {
                'c': {'x': 1, 'y': 2},
                'd': 1,
              },
              'e': 1,
            },
          },
          {
            'a': 'array',
            'a.b': 'array',
            'a.b.c': 'array',
            'a.b.c.x': 'integer',
          },
          {
            'a': {
              'b': {
                'c': {'x': 1},
              },
            },
          },
        ),
      };

  group('what the rules name', () {
    for (final MapEntry(key: name, value: (data, rules, expected))
        in rows.entries) {
      test(name, () async {
        // The input is const or as good as: it is never written to.
        final before = jsonEncode(data);
        expect(await validated(data, rules), expected);
        expect(jsonEncode(data), before);
      });
    }
  });

  test('2000 seeded inputs: nothing comes out that no rule names', () async {
    const keys = ['a', 'b', 'c'];
    for (var seed = 0; seed < 2000; seed++) {
      final random = Random(seed);
      Object? node(int depth) => switch (random.nextInt(depth == 0 ? 1 : 4)) {
        0 => random.nextInt(9),
        1 => [for (var i = random.nextInt(4); i > 0; i--) node(depth - 1)],
        _ => {
          for (var i = random.nextInt(4); i > 0; i--)
            keys[random.nextInt(3)]: node(depth - 1),
        },
      };
      final data = {for (final key in keys) key: node(3)};
      // `nullable` names a value whole, `array` with a rule below it what
      // those name; `array` fails on a number, so the result is read with
      // validated() and not only where all rules pass.
      final rules = {
        for (var i = 1 + random.nextInt(5); i > 0; i--)
          [
            keys[random.nextInt(3)],
            for (var j = random.nextInt(3); j > 0; j--)
              ['*', ...keys, '0'][random.nextInt(5)],
          ].join('.'): random.nextBool()
              ? 'array'
              : 'nullable',
      };
      bool names(String rule, List<String> path) {
        final parts = rule.split('.');
        return parts.length <= path.length &&
            [
              for (final (i, part) in parts.indexed)
                part == '*' || part == path[i],
            ].every((same) => same);
      }

      // A rule that says no more than `array`, with a rule below it that
      // matches as far as [path] goes.
      bool opens(String rule, List<String> path) {
        final at = path.sublist(0, rule.split('.').length);
        Object? there = data;
        for (final key in at) {
          there = there is List ? there[int.parse(key)] : (there! as Map)[key];
        }
        if (there is! List && there is! Map) {
          return false;
        }
        return rules.entries
                .where(
                  (e) =>
                      e.key.split('.').length == at.length && names(e.key, at),
                )
                .any((e) => e.value == 'array') &&
            rules.keys.any((other) {
              final parts = other.split('.');
              return parts.length > at.length &&
                  names(parts.sublist(0, at.length).join('.'), at);
            });
      }

      void walk(Object? value, Object? source, List<String> path) {
        switch (value) {
          case final Map<Object?, Object?> map when map.isNotEmpty:
            for (final MapEntry(:key, :value) in map.entries) {
              walk(value, (source! as Map)[key], [...path, '$key']);
            }
          case final List<Object?> list when list.isNotEmpty:
            for (final (i, value) in list.indexed) {
              walk(value, (source! as List)[i], [...path, '$i']);
            }
          case int():
            expect(value, source, reason: 'seed $seed');
            // The longest rule that names it, and none that opens what is
            // above it without one.
            expect(
              rules.keys.any((r) => names(r, path) && !opens(r, path)),
              isTrue,
              reason: 'seed $seed: $path of $data under $rules',
            );
        }
      }

      final validator = Validator(data, rules);
      await validator.run();
      walk(validator.named().toMap(), data, []);
    }
  });

  test('everything that reads the validated data has the same', () async {
    final request = Request.fake(
      method: 'POST',
      path: '/',
      json: {
        'user': {'name': 'Ann', 'note': 'x'},
      },
    );
    const rules = {'user': 'array', 'user.name': 'required|string'};
    final data = await request.validate(rules);
    expect(jsonDecode(jsonEncode(data.toJson())), named);
    expect(data.only(['user']), named);
    expect(data.except(['x']), named);
    expect(data.map('user'), named['user']);
    expect(data.nested('user').toMap(), named['user']);
    expect(data.has('user.note'), isFalse);
    expect(data.get('user.note'), isNull);
    final form = await FormRequest.run(const _UserRequest(), request);
    expect(form.toMap(), named);
  });

  group('includeUnvalidatedArrayKeys', () {
    test('gives an array whole again', () async {
      Validator.includeUnvalidatedArrayKeys();
      expect(
        await validated(user, {'user': 'array', 'user.name': 'string'}),
        user,
      );
      expect(
        await validated(items, {'items': 'array', 'items.*.id': 'integer'}),
        items,
      );
      expect(
        await validated(
          {
            'user': {'note': 'x'},
          },
          {'user': 'array', 'user.name': 'string'},
        ),
        {
          'user': {'note': 'x'},
        },
      );
    });

    test('excludeUnvalidatedArrayKeys is the default again', () async {
      Validator.includeUnvalidatedArrayKeys();
      Validator.excludeUnvalidatedArrayKeys();
      expect(
        await validated(user, {'user': 'array', 'user.name': 'string'}),
        named,
      );
    });
  });
}

final class _UserRequest extends FormRequest {
  const _UserRequest();

  @override
  Map<String, Object> rules(Request request) => {
    'user': 'array',
    'user.name': 'required|string',
  };
}
