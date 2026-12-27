import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// An asterisk that is only part of a key in a field a rule names
/// (`same:x*`): the key at the asterisk of the attribute's rule key takes its
/// place, as in Laravel (`laravel/framework` 12.75 `Validator.php` :822-828
/// `replaceAsterisksInParameters`).
void main() {
  Future<Map<String, List<String>>> errors(
    Map<String, Object?> data,
    Map<String, Object> rules,
  ) => Validator(data, rules).run();

  test('takes the key of the attribute', () async {
    expect(
      await errors(
        {
          'items': [1, 2],
          'x0': 1,
          'x1': 3,
        },
        {'items.*': 'same:x*'},
      ),
      {
        'items.1': ['The items.1 field must match x1.'],
      },
    );
  });

  test('in the middle of a key and of a path', () async {
    expect(
      (await errors(
        {
          'items': {
            'a': {'v': ''},
            'b': {'v': ''},
          },
          'on': {
            'is_a_set': {'at': 1},
            'is_b_set': {'at': 2},
          },
        },
        {'items.*.v': 'required_if:on.is_*_set.at,2'},
      )).keys,
      ['items.b.v'],
    );
  });

  test('a key of the input that holds a dot', () async {
    expect(
      await errors(
        {
          'items': {'a.b': 1},
          'xa.b': 1,
        },
        {'items.*': 'same:x*'},
      ),
      isEmpty,
    );
  });

  test('dates and `boolean` of that field', () async {
    expect(
      (await errors(
        {
          'from': ['2026-01-02'],
          'to_0': '2026-01-01',
          'on_0': '1',
          'why': [''],
        },
        {
          'from.*': 'before:to_*',
          'on_0': 'boolean',
          'why.*': 'required_if:on_*,true',
        },
      )).keys,
      ['from.0', 'why.0'],
    );
  });
}
