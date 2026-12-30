import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

typedef _Case = (
  String name,
  Map<String, Object?> Function(int n) input,
  Map<String, Object> rules,
);

/// An element of a list that an exclude rule left out is not there for the
/// rules after it, nor in `validated()`, as a key of a map is not. The
/// others keep their index.
void main() {
  Future<Map<String, Object?>> validated(
    Map<String, Object?> data,
    Map<String, Object> rules,
  ) async => (await Validator(data, rules).validate()).toMap();

  const letters = {
    'items': ['a', 'b', 'c'],
  };

  group('validated()', () {
    test('null in the place of an element with others after it', () async {
      expect(
        await validated(letters, {'items': 'array', 'items.1': 'exclude'}),
        {
          'items': ['a', null, 'c'],
        },
      );
    });

    test('the last ones leave no place', () async {
      expect(
        await validated(letters, {'items': 'array', 'items.2': 'exclude'}),
        {
          'items': ['a', 'b'],
        },
      );
    });

    test('all of them: an empty list', () async {
      expect(
        await validated(letters, {'items': 'array', 'items.*': 'exclude'}),
        {'items': <Object?>[]},
      );
    });

    test('by a condition on the element itself', () async {
      expect(
        await validated(letters, {
          'items': 'array',
          'items.*': 'exclude_if:items.*,a|string',
        }),
        {
          'items': [null, 'b', 'c'],
        },
      );
    });

    test('inside a parent that is given whole', () async {
      final data = {
        'user': {
          'tags': ['a', 'b'],
          'name': 'Ann',
        },
      };
      for (final parent in ['required', 'array:tags,name']) {
        final out = await validated(data, {
          'user': parent,
          'user.tags.0': 'exclude',
        });
        expect(out, {
          'user': {
            'tags': [null, 'b'],
            'name': 'Ann',
          },
        });
        // A list like any other: nothing of the validator is left in it.
        ((out['user']! as Map)['tags'] as List).add('c');
      }
      expect(data['user']!['tags'], ['a', 'b']);
    });

    test('with includeUnvalidatedArrayKeys too', () async {
      Validator.includeUnvalidatedArrayKeys();
      addTearDown(Validator.excludeUnvalidatedArrayKeys);
      expect(
        await validated(
          {
            'items': [
              {'id': 1, 'note': 'x'},
              {'id': 2, 'note': 'y'},
            ],
          },
          {'items': 'array', 'items.*.id': 'integer', 'items.0': 'exclude'},
        ),
        {
          'items': [
            null,
            {'id': 2, 'note': 'y'},
          ],
        },
      );
    });
  });

  group('the rules after it', () {
    Future<List<String>> failing(
      Map<String, Object?> data,
      Map<String, Object> rules,
    ) async => (await Validator(data, rules).run()).keys.toList();

    test('a rule that names it sees nothing', () async {
      expect(
        await failing(letters, {
          'items.0': 'exclude',
          'note': 'required_if:items.0,a',
        }),
        isEmpty,
      );
      expect(
        await failing(letters, {
          'items.0': 'exclude',
          'note': 'required_without:items.0',
        }),
        ['note'],
      );
      expect(
        await failing(letters, {
          'items.1': 'exclude',
          'note': 'required_without:items.0',
        }),
        isEmpty,
      );
    });

    test('nor does in_array', () async {
      expect(
        await failing(
          {...letters, 'pick': 'a'},
          {'items.0': 'exclude', 'pick': 'in_array:items.*'},
        ),
        ['pick'],
      );
      expect(
        await failing(
          {...letters, 'pick': 'b'},
          {'items.0': 'exclude', 'pick': 'in_array:items.*'},
        ),
        isEmpty,
      );
      // The place it leaves is no value either.
      expect(
        await failing(
          {...letters, 'pick': 0},
          {'items.0': 'exclude', 'pick': 'in_array:items.*'},
        ),
        ['pick'],
      );
    });

    test('distinct counts neither it nor its place', () async {
      expect(
        await failing(
          {
            'ids': [7, 7, 8],
          },
          {'ids.0': 'exclude', 'ids.*': 'distinct'},
        ),
        isEmpty,
      );
      expect(
        await failing(
          {
            'ids': [7, 0, 8],
          },
          {'ids.0': 'exclude', 'ids.*': 'distinct'},
        ),
        isEmpty,
      );
    });

    test('the caller\'s own maps and lists stay as given', () async {
      final data = {
        'items': [
          for (var i = 0; i < 4; i++)
            {
              'a': i,
              'b': [1, 2, 3],
            },
        ],
        'meta': {'x': 1, 'y': 2},
      };
      final before = jsonEncode(data);
      final validator = Validator(data, {
        'items': 'array',
        'items.*.a': 'exclude',
        'items.*.b.1': 'exclude',
        'items.2': 'exclude',
        'meta': 'array',
        'meta.*': 'exclude_if:meta.x,1|integer',
      });
      for (var run = 0; run < 2; run++) {
        expect((await validator.validate()).toMap(), {
          'items': [
            {
              'b': [1, null, 3],
            },
            {
              'b': [1, null, 3],
            },
            null,
            {
              'b': [1, null, 3],
            },
          ],
          'meta': <String, Object?>{'y': 2},
        });
        expect(jsonEncode(data), before);
      }
    });

    for (final (name, input, rules) in <_Case>[
      (
        'a field of each element of a list',
        (n) => {
          'items': [
            for (var i = 0; i < n; i++) {'a': i},
          ],
        },
        {'items.*.a': 'exclude'},
      ),
      (
        'each element of a list',
        (n) => {
          'items': [for (var i = 0; i < n; i++) i],
        },
        {'items.*': 'exclude'},
      ),
      (
        'each key of a map',
        (n) => {
          'items': {for (var i = 0; i < n; i++) 'k$i': i},
        },
        {'items.*': 'exclude'},
      ),
      for (final rules in const [
        'exclude_if:items.*.b,1|distinct',
        'distinct|exclude_if:items.*.b,1',
        'exclude_if:items.*.b,1|distinct:ignore_case',
        'exclude_if:items.*.b,1|in_array:items.*.a',
      ])
        (
          'every second element, with $rules',
          (n) => {
            'items': [
              for (var i = 0; i < n; i++) {'a': 'x$i', 'b': i % 2},
            ],
          },
          {'items.*.a': rules},
        ),
      (
        'every second element, which has no such field',
        (n) => {
          'items': [
            for (var i = 0; i < n; i++) {if (i.isEven) 'a': 'x$i', 'b': i % 2},
          ],
        },
        {'items.*.a': 'exclude_if:items.*.b,1|distinct'},
      ),
    ]) {
      test('the time grows with their number: $name', () async {
        await expectLinear(8000, (n) {
          final data = input(n);
          return () => Validator(data, rules).validate();
        });
      });
    }

    test('the list still counts its places, as in Laravel', () async {
      expect(
        await failing(letters, {'items.0': 'exclude', 'items': 'array|min:3'}),
        isEmpty,
      );
    });
  });

  test('a field of a map that code made, whatever the type of its keys, is '
      'left out too', () async {
    final data = <String, Object?>{
      'profile': <Object?, Object?>{'name': 'Ana', 'temporary': 42, 7: 'x'},
      'rows': [
        <dynamic, dynamic>{'id': 1, 'secret': 's'},
      ],
      'counts': <String, int>{'a': 1, 'b': 2},
    };
    final validator = Validator(data, {
      'profile.temporary': 'exclude',
      'profile': 'map',
      'rows.*.secret': 'exclude',
      'rows': 'required',
      'counts.a': 'exclude',
      'counts': 'map',
      'note': 'required_with:profile.temporary',
    });
    final validated = await validator.validate();
    expect(validated.toMap(), {
      'profile': {'name': 'Ana', 7: 'x'},
      'rows': [
        {'id': 1},
      ],
      'counts': {'b': 2},
    });
    expect((data['profile']! as Map)['temporary'], 42);
  });
}
