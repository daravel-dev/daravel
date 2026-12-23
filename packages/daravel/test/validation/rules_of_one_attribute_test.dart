import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The rules that reach one attribute through several keys (`items.*.qty`
/// and `items.0.qty`) are its rules together, as Laravel merges them; and
/// the rules of one element are not those of another.
void main() {
  Future<Validator> run(
    Map<String, Object?> data,
    Map<String, Object> rules, {
    Map<String, String> messages = const {},
  }) async {
    final validator = Validator(data, rules, messages: messages);
    await validator.run();
    return validator;
  }

  final items = {
    'items': [
      {'qty': '100', 'note': null},
      {'qty': '3'},
    ],
  };

  test('numeric under one key measures the size rule of another', () async {
    for (final rules in [
      {'items.*.qty': 'numeric', 'items.0.qty': 'max:5'},
      {'items.0.qty': 'max:5', 'items.*.qty': 'numeric'},
      {'items.*.qty': 'numeric', '*.*.qty': 'max:5'},
    ]) {
      final validator = await run(items, rules);
      expect(validator.failed(), {
        'items.0.qty': ['max'],
      }, reason: '$rules');
      expect(validator.errors['items.0.qty']!.single, isNot(contains('char')));
    }
  });

  test('so do nullable, sometimes and bail', () async {
    expect(
      (await run(items, {
        'items.*.note': 'nullable',
        'items.0.note': 'string',
      })).errors,
      isEmpty,
    );
    expect(
      (await run(items, {
        'items.*.note': 'sometimes',
        'items.1.note': 'required',
      })).errors,
      isEmpty,
    );
    expect(
      (await run(items, {
        'items.*.qty': 'bail|integer|max:5',
        'items.0.qty': 'in:1',
      })).failed(),
      {
        'items.0.qty': ['max'],
      },
    );
  });

  test('a required that fails under one key stops the rules of the '
      'other', () async {
    expect(
      (await run(items, {
        'items.*.qty': 'required',
        'items.*.note': 'required',
        'items.0.note': 'accepted',
      })).failed(),
      {
        'items.0.note': ['required'],
        'items.1.note': ['required'],
      },
    );
  });

  test('rules that a forEach gives join those written', () async {
    final validator = await run(items, {
      'items.*': Rules.forEachNested(
        (_) => {
          'qty': [Rules.numeric()],
        },
      ),
      'items.0.qty': 'max:5',
    });
    expect(validator.failed(), {
      'items.0.qty': ['max'],
    });
  });

  test('a message is found by the key its rule was written under', () async {
    final validator = await run(
      items,
      {'items.*.qty': 'numeric|in:1', 'items.0.qty': 'max:5'},
      messages: {'items.*.qty.in': 'pattern', 'items.0.qty.max': 'element'},
    );
    expect(validator.errors, {
      'items.0.qty': ['pattern', 'element'],
      'items.1.qty': ['pattern'],
    });
  });

  test('a boolean rule of one element is not one of another', () async {
    final validator = await run(
      {
        'items': [
          {'flag': true},
          {'flag': '1'},
        ],
      },
      {
        'items.*.flag': Rules.forEach(
          (item) => [item.value is bool ? Rules.boolean() : Rules.string()],
        ),
        'items.*.note': 'required_unless:items.*.flag,true',
      },
    );
    expect(validator.failed(), {
      'items.1.note': ['required_unless'],
    });
  });
}
