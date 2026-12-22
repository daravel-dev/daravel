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
      'properties': {'x': <String, Object?>{}},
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

  test('what can be excluded requires nothing of its parent', () async {
    final rules = {
      'a': 'exclude_without:none|array',
      'a.x': 'required',
      'b.x': 'exclude_without:none|required',
      'c': [
        Rules.whenInput((_) => true, [Rules.exclude()]),
        Rules.array(),
      ],
      'c.x': 'required',
    };
    expect(await Validator(const {}, rules).passes(), isTrue);
    expect(rulesToJsonSchema(rules), isNot(contains('required')));
  });

  test('digits and digits_between give a pattern', () {
    final rules = {'pin': 'string|digits:4', 'code': 'digits_between:2,3'};
    expect(rulesToJsonSchema(rules)['properties'], {
      'pin': {'type': 'string', 'pattern': r'^\d{4}$'},
      'code': {'pattern': r'^\d{2,3}$'},
    });
  });
}
