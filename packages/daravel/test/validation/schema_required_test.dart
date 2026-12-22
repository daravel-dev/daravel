import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

typedef Json = Map<String, Object?>;

/// Rules, and an input they accept with every field in it.
final List<(String, Map<String, Object>, Json)> cases = [
  (
    'a required field below an undeclared parent',
    {'address.city': 'required|string'},
    {
      'address': {'city': 'Oslo'},
    },
  ),
  (
    'below an optional, a nullable and a sometimes parent',
    {
      'a': 'array',
      'a.x': 'required',
      'b': 'nullable|array',
      'b.x': 'required',
      'c': 'sometimes|array',
      'c.x': 'required',
    },
    {
      'a': {'x': 1},
      'b': {'x': 1},
      'c': {'x': 1},
    },
  ),
  (
    'optional below a parent',
    {
      'a.x': 'string',
      'b': 'nullable|array',
      'b.x': 'sometimes|required',
      'c': 'required|array',
      'c.x': 'nullable|string',
      // Without it `c` would be empty, which `required` refuses.
      'c.y': 'string',
    },
    {
      'a': {'x': 'v'},
      'b': {'x': 'v'},
      'c': {'x': 'v', 'y': 'v'},
    },
  ),
  (
    'three levels, one of them optional',
    {'a.b.c': 'required', 'a.d.e': 'string'},
    {
      'a': {
        'b': {'c': 1},
        'd': {'e': 'v'},
      },
    },
  ),
  (
    'below *: only the elements there are',
    {
      'items': 'nullable|array',
      'items.*.id': 'required|integer',
      'items.*.at.city': 'required|string',
      'items.*.tags.*.name': 'required|string',
      'order.lines.*.id': 'required|integer',
    },
    {
      'items': [
        {
          'id': 1,
          'at': {'city': 'Oslo'},
          'tags': [
            {'name': 'n'},
          ],
        },
      ],
      'order': {
        'lines': [
          {'id': 1},
        ],
      },
    },
  ),
  (
    'present, accepted and declined',
    {
      'note': 'present|nullable|string',
      'terms': 'accepted',
      'spam': 'declined',
      'maybe': 'sometimes|accepted',
      'later': 'accepted_if:note,x',
      'a.terms': 'accepted',
    },
    {
      'note': 'n',
      'terms': true,
      'spam': false,
      'maybe': true,
      'later': true,
      'a': {'terms': true},
    },
  ),
  (
    'nullable next to a rule that refuses null',
    {
      'a': 'nullable|string',
      'b': 'required|nullable|string',
      'c': 'sometimes|required|nullable|string',
      'd': 'accepted|nullable',
      'e': 'declined|nullable',
      'f': 'filled|nullable|string',
      'g': 'present|nullable|string',
      'h': 'required_if:a,x|nullable|string',
      'i.x': 'required|nullable',
    },
    {
      'a': 'v',
      'b': 'v',
      'c': 'v',
      'd': true,
      'e': false,
      'f': 'v',
      'g': 'v',
      'h': 'v',
      'i': {'x': 1},
    },
  ),
  (
    'confirmed below a parent',
    {'login.password': 'required|string|confirmed'},
    {
      'login': {'password': 'p', 'password_confirmation': 'p'},
    },
  ),
];

/// [input] with [edit] done to the map or list at [path].
Object? edited(Object? input, List<Object> path, void Function(Json at) edit) {
  if (path.isEmpty) {
    final copy = {...input! as Json};
    edit(copy);
    return copy;
  }
  final (first, rest) = (path.first, path.sublist(1));
  if (first is int) {
    return [...input! as List]
      ..[first] = edited((input as List)[first], rest, edit);
  }
  final map = input! as Json;
  return {...map, '$first': edited(map[first], rest, edit)};
}

void main() {
  // The document a client is built from and the validator that answers it
  // are two programs: each field is really left out, and really null.
  group('what the schema requires is what the validator requires:', () {
    for (final (name, rules, input) in cases) {
      test(name, () async {
        Future<bool> accepts(Object? data) =>
            Validator(data! as Json, rules).passes();
        expect(await accepts(input), isTrue, reason: 'the case itself');

        Future<void> check(Json schema, Object? value, List<Object> at) async {
          if (schema['items'] case final Json items) {
            expect(value, isA<List<Object?>>());
            return check(items, (value! as List).first, [...at, 0]);
          }
          final required = schema['required'] as List<Object?>? ?? const [];
          final properties = schema['properties'] as Json? ?? const {};
          for (final MapEntry(key: field, value: below) in properties.entries) {
            final path = [...at, field].join('.');
            final without = edited(input, at, (map) => map.remove(field));
            expect(
              required.contains(field),
              !await accepts(without),
              reason: '$path left out',
            );
            below as Json;
            final type = below['type'];
            final nullable =
                below['nullable'] == true ||
                type is List && type.contains('null');
            // The rules of the field, when it has any.
            final key = path.replaceAll(RegExp(r'\b\d+\b'), '*');
            if (nullable || '${rules[key]}'.contains('nullable')) {
              final withNull = edited(input, at, (map) => map[field] = null);
              expect(nullable, await accepts(withNull), reason: '$path null');
            }
            if (below['properties'] != null || below['items'] != null) {
              await check(below, (value! as Json)[field], [...at, field]);
            }
          }
        }

        await check(rulesToJsonSchema(rules), input, const []);
      });
    }
  });

  test('sometimes in a condition: the field and its parent optional', () async {
    final rules = {
      'a': 'nullable|array',
      'a.x': [
        Rules.required(),
        Rules.when(true, [Rules.sometimes()]),
      ],
    };
    expect(await Validator(const {}, rules).passes(), isTrue);
    expect(await Validator(const {'a': null}, rules).passes(), isTrue);
    final schema = rulesToJsonSchema(rules);
    expect(schema, isNot(contains('required')));
    expect((schema['properties']! as Json)['a'], {
      'type': ['object', 'null'],
      'properties': {
        'x': {
          'description':
              'Required, unless a condition that only the server knows holds.',
        },
      },
    });
  });

  test(
    'nothing is required because of a field below an excluded one',
    () async {
      final rules = {
        'a': 'exclude_if:skip,1',
        'a.b.c': 'required',
        'items.*': 'exclude_if:skip,1',
        'items.*.a.b': 'required',
      };
      final input = {
        'skip': 1,
        'a': <String, Object?>{},
        'items': [<String, Object?>{}],
      };
      expect(await Validator(input, rules).passes(), isTrue);
      final properties = rulesToJsonSchema(rules)['properties']! as Json;
      expect(properties['a'], isNot(contains('required')));
      expect(
        (properties['items']! as Json)['items'],
        isNot(contains('required')),
      );
    },
  );

  // A condition has no word in a JSON Schema of single fields: the schema
  // allows what some request may do, and the description names the rest.
  group('a condition: optional when the server accepts it once,', () {
    for (final (name, rules, accepted, refused, description)
        in <(String, Map<String, Object>, Json, Json?, String?)>[
          (
            'exclude_if',
            {'x': 'exclude_if:kind,a,b|required|nullable'},
            {'kind': 'a'},
            {'kind': 'c'},
            'Ignored when `kind` is `a` or `b`. Required otherwise.',
          ),
          (
            'exclude_unless',
            {'x': 'exclude_unless:kind,a|required'},
            {'kind': 'c'},
            {'kind': 'a'},
            'Ignored unless `kind` is `a`. Required otherwise.',
          ),
          (
            'exclude_with',
            {'x': 'exclude_with:kind|required'},
            {'kind': 'a'},
            {},
            'Ignored when `kind` is sent. Required otherwise.',
          ),
          (
            'exclude_without',
            {'x': 'exclude_without:kind,other|required'},
            {'kind': 'a'},
            {'kind': 'a', 'other': 'b'},
            'Ignored when `kind` or `other` is empty. Required otherwise.',
          ),
          ('exclude', {'x': 'exclude|required'}, {}, null, 'Ignored.'),
          (
            'exclude after required: too late',
            {'x': 'required|exclude_if:kind,a'},
            {'kind': 'a', 'x': 1},
            {'kind': 'a'},
            'Ignored when `kind` is `a`.',
          ),
          (
            'required_if',
            {'x': 'required_if:kind,a|nullable'},
            {'kind': 'c'},
            {'kind': 'a'},
            'Required when `kind` is `a`.',
          ),
          (
            'required_unless',
            {'x': 'required_unless:kind,a,b'},
            {'kind': 'b'},
            {'kind': 'c'},
            'Required unless `kind` is `a` or `b`.',
          ),
          (
            'required_with',
            {'x': 'required_with:kind,other'},
            {},
            {'other': 'a'},
            'Required when `kind` or `other` is not empty.',
          ),
          (
            'required_with_all',
            {'x': 'required_with_all:kind,other'},
            {'other': 'a'},
            {'kind': 'a', 'other': 'a'},
            'Required when `kind` and `other` are not empty.',
          ),
          (
            'required_without',
            {'x': 'required_without:kind,other'},
            {'kind': 'a', 'other': 'a'},
            {'other': 'a'},
            'Required when `kind` or `other` is empty.',
          ),
          (
            'required_without_all',
            {'x': 'required_without_all:kind,other'},
            {'other': 'a'},
            {},
            'Required when `kind` and `other` are empty.',
          ),
          (
            'required_if_accepted',
            {'x': 'required_if_accepted:kind'},
            {'kind': false},
            {'kind': true},
            'Required when `kind` is accepted.',
          ),
          (
            'required_if_declined',
            {'x': 'required_if_declined:kind'},
            {'kind': true},
            {'kind': false},
            'Required when `kind` is declined.',
          ),
          (
            'present_if',
            {'x': 'present_if:kind,a'},
            {'kind': 'c'},
            {'kind': 'a'},
            'Required when `kind` is `a`.',
          ),
          (
            'present_unless',
            {'x': 'present_unless:kind,a'},
            {'kind': 'a'},
            {'kind': 'c'},
            'Required unless `kind` is `a`.',
          ),
          (
            'present_with',
            {'x': 'present_with:kind,other'},
            {},
            {'kind': null},
            'Required when `kind` or `other` is sent.',
          ),
          (
            'present_with_all',
            {'x': 'present_with_all:kind,other'},
            {'kind': 'a'},
            {'kind': 'a', 'other': 'a'},
            'Required when `kind` and `other` are sent.',
          ),
          (
            'accepted_if',
            {'x': 'accepted_if:kind,a'},
            {'kind': 'c'},
            {'kind': 'a'},
            'Must be accepted when `kind` is `a`.',
          ),
          (
            'required under a condition in code',
            {
              'x': [
                Rules.whenInput((input) => input['kind'] == 'a', [
                  Rules.required(),
                ]),
              ],
            },
            {'kind': 'c'},
            {'kind': 'a'},
            'Required under a condition that only the server knows.',
          ),
          (
            'sometimes under a condition in code',
            {
              'x': [
                Rules.required(),
                Rules.whenInput((input) => input['kind'] == 'c', [
                  Rules.sometimes(),
                ]),
              ],
            },
            {'kind': 'c'},
            {'kind': 'a'},
            'Required, unless a condition that only the server knows holds.',
          ),
          (
            'excluded under a condition in code',
            {
              'x': [
                Rules.whenInput((input) => input['kind'] == 'c', [
                  Rules.exclude(),
                ]),
                Rules.required(),
              ],
            },
            {'kind': 'c'},
            {'kind': 'a'},
            'Ignored under a condition that only the server knows. '
                'Required otherwise.',
          ),
          (
            'sometimes and required_if',
            {'x': 'sometimes|required_if:kind,a'},
            {'kind': 'a'},
            null,
            null,
          ),
        ]) {
      test(name, () async {
        final schema = rulesToJsonSchema(rules);
        final x = (schema['properties']! as Json)['x']! as Json;
        expect(await Validator(accepted, rules).passes(), isTrue);
        if (refused != null) {
          expect(await Validator(refused, rules).passes(), isFalse);
        }
        final required = schema['required'] as List<Object?>? ?? const [];
        expect(required.contains('x'), accepted.containsKey('x'));
        expect(x['description'], description);
        if ('${rules['x']}'.contains('nullable')) {
          expect(x['nullable'], isTrue);
          final withNull = Validator({...accepted, 'x': null}, rules);
          expect(await withNull.passes(), isTrue);
        }
      });
    }

    test('a field below an excluded one', () async {
      final rules = {'a': 'exclude_if:kind,a|array', 'a.x': 'required'};
      expect(
        await Validator(const {
          'kind': 'a',
          'a': {'y': 1},
        }, rules).passes(),
        isTrue,
      );
      expect(await Validator(const {'kind': 'c'}, rules).passes(), isFalse);
      expect(rulesToJsonSchema(rules), {
        'type': 'object',
        'properties': {
          'a': {
            'type': 'object',
            'properties': {
              'x': {'description': 'Required, unless `a` is ignored.'},
            },
            'description': 'Ignored when `kind` is `a`. Required otherwise.',
          },
        },
      });
    });

    test('of a file: after its size', () {
      final schema = rulesToJsonSchema({
        'scan': 'required_if:kind,a|file|max:10',
      });
      expect(
        ((schema['properties']! as Json)['scan']! as Json)['description'],
        'File size: at most 10 KB. Required when `kind` is `a`.',
      );
    });
  });

  test('digits and digits_between give a pattern', () {
    final rules = {'pin': 'string|digits:4', 'code': 'digits_between:2,3'};
    expect(rulesToJsonSchema(rules)['properties'], {
      'pin': {'type': 'string', 'pattern': r'^\d{4}$'},
      'code': {'pattern': r'^\d{2,3}$'},
    });
  });
}
