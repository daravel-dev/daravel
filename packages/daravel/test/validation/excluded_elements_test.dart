import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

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

    test('the list still counts its places, as in Laravel', () async {
      expect(
        await failing(letters, {'items.0': 'exclude', 'items': 'array|min:3'}),
        isEmpty,
      );
    });
  });
}
