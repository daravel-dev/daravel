import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `in` in the JSON schema of rules: its values as the type of the field
/// has them, and beside the rules of the elements.
void main() {
  Object? property(String key, Map<String, Object> rules) =>
      (rulesToJsonSchema(rules)['properties']! as Map<String, Object?>)[key];

  test('the values are of the type of the field', () {
    expect(property('n', {'n': 'integer|in:1,2'}), {
      'type': 'integer',
      'enum': [1, 2],
    });
    expect(property('n', {'n': 'in:1,2|integer'}), {
      'type': 'integer',
      'enum': [1, 2],
    });
    expect(property('n', {'n': 'numeric|in:1,2.5'}), {
      'type': 'number',
      'enum': [1, 2.5],
    });
    expect(property('n', {'n': 'string|in:1,2'}), {
      'type': 'string',
      'enum': ['1', '2'],
    });
    expect(
      property('n', {
        'n': [
          Rules.string(),
          Rules.inList([1, 2]),
        ],
      }),
      {
        'type': 'string',
        'enum': ['1', '2'],
      },
    );
    expect(property('n', {'n': 'boolean|in:true'}), {
      'type': 'boolean',
      'enum': [true],
    });
    // `0` is the number or the text, never false: PHP writes that as ''.
    expect(property('n', {'n': 'boolean|in:1,0'}), {
      'type': 'boolean',
      'enum': [true],
    });
  });

  test('without a type they are as written', () {
    expect(property('n', {'n': 'in:1,2'}), {
      'enum': ['1', '2'],
    });
  });

  test('a value that no value of the type has is not among them', () {
    // `01` is compared as text, and 1 is `1`.
    expect(property('n', {'n': 'integer|in:01,2,x'}), {
      'type': 'integer',
      'enum': [2],
    });
  });

  test('of an array they are of the type of its elements', () {
    expect(property('tags', {'tags': 'array|in:1,2', 'tags.*': 'integer'}), {
      'type': 'array',
      'items': {
        'type': 'integer',
        'enum': [1, 2],
      },
    });
  });

  test('of an array and of its elements: those in both', () {
    expect(
      property('tags', {'tags': 'array|in:a,b,c', 'tags.*': 'string|in:b,c,d'}),
      {
        'type': 'array',
        'items': {
          'type': 'string',
          'enum': ['b', 'c'],
        },
      },
    );
  });
}
