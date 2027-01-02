import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// The time and memory of a validation grow with the size of the input,
/// whatever its shape: also when one key is as long as all the elements below
/// it together, or one field as long as all the elements that a rule compares
/// with it.
///
/// The sizes are as large as the default limit of a JSON body allows in a
/// test: what is cheap for each element, such as to copy a name, shows only
/// there.
void main() {
  const size = 256 * 1024;

  // Half of [size] characters are one name or text, half are elements.
  List<Map<String, Object?>> rows(int size, Object? Function(int i) value) => [
    for (var i = 0; i < size ~/ 24; i++) {'a': value(i), 'b': i},
  ];

  Work validating(Map<String, Object?> data, Map<String, Object> rules) =>
      () => Validator(data, rules).run();

  group('below one long name', () {
    for (final (rule, value) in [
      ('distinct', (int i) => i),
      ('distinct:ignore_case', (int i) => 'x$i'),
      ('in_array:*.*.a', (int i) => i),
      ('in_array:*', (int i) => i),
      ('required_if:*.*.b,x', (int i) => i),
      ('required_unless:*.*.b,x', (int i) => i),
      ('exclude_unless:*.*.b,x', (int i) => i),
      ('accepted_if:*.*.b,x', (int i) => i),
      ('boolean', (int i) => i.isEven),
      ('boolean|exclude_if:*.*.b,x', (int i) => i.isEven),
      ('after:2020-01-01', (int i) => '2026-12-27'),
      ('date_format:Y-m-d|after:2020-01-01', (int i) => '2026-12-27'),
      ('date_format:Y-m-d|before_or_equal:*.*.a', (int i) => '2026-12-27'),
    ]) {
      test(
        '$rule takes time in proportion to the input',
        () => expectLinear(size, (size) {
          final data = {'k' * (size ~/ 2): rows(size, value)};
          return validating(data, {'*.*.a': rule});
        }),
      );
    }
  });

  group('below one long name of', () {
    for (final (what, unit) in [('digits', '9'), ('dots', 'k.')]) {
      for (final rule in [
        'distinct',
        'in_array:*.*.a',
        'exclude_unless:*.*.b,x',
        'present_if:*.*.b,x',
      ]) {
        test(
          '$what: $rule takes time in proportion to the input',
          () => expectLinear(size, (size) {
            final data = {
              unit * (size ~/ 2 ~/ unit.length): rows(size, (i) => i),
            };
            return validating(data, {'*.*.a': rule});
          }),
        );
      }
    }
  });

  group('left out one by one', () {
    // Each element of the list takes the values anew that are left.
    List<Map<String, Object?>> lines(int size) => [
      for (var i = 0; i < size ~/ 24; i++) {'sku': i},
    ];
    for (final (what, rule) in [
      ('distinct', 'distinct|exclude_if:kind,draft'),
      ('in_array', 'in_array:orders.*.sku|exclude_if:kind,draft'),
    ]) {
      test(
        'below a long name: $what takes time in proportion to the input',
        () => expectLinear(size ~/ 4, (size) {
          final data = {
            'kind': 'draft',
            'skus': [1],
            'orders': {
              'k' * (size ~/ 2): {'main': 1, 'items': lines(size)},
            },
          };
          return validating(data, {'orders.*.items.*.sku': rule});
        }),
      );
    }

    test('below two long names: in_array takes time in proportion', () {
      return expectLinear(size ~/ 4, (size) {
        final data = {
          'kind': 'draft',
          'k' * (size ~/ 4): {
            'n' * (size ~/ 4): {'main': 1, 'items': lines(size)},
          },
        };
        return validating(data, {
          '*.*.items.*.sku': 'in_array:*.*.sku|exclude_if:kind,draft',
        });
      });
    });
  });

  // A map that is copied to leave something out may have another hash code
  // for its keys than the one Dart keeps with a text.
  test('beside many other names, once a field is left out', () {
    return expectLinear(size ~/ 2, (size) {
      final data = {
        for (var i = 0; i < 100; i++) 'k$i': i,
        'k' * (size ~/ 2): List.filled(size ~/ 32, 1),
      };
      return validating(data, {'k0': 'exclude', '*.*': 'integer'});
    });
  });

  test('the validated data without the elements below one long name', () {
    return expectLinear(size ~/ 2, (size) {
      final data = {
        'k' * (size ~/ 2): List.filled(size ~/ 32, 1),
        'a': [1],
      };
      return () async =>
          (await Validator(data, {'*.*': 'exclude'}).validate()).toMap();
    });
  });

  group('once a field has failed', () {
    for (final (what, rules) in <(String, Map<String, Object>)>[
      ('missing', {'note': 'required'}),
      ('below the same name', {'orders.*.note': 'required'}),
    ]) {
      test('$what: no other long name is written for `exists`', () {
        return expectLinear(size ~/ 4, (size) {
          final data = {
            'orders': {
              'k' * (size ~/ 2): {'items': rows(size, (i) => i)},
            },
          };
          return validating(data, {
            ...rules,
            'orders.*.items.*.a': [const _Exists()],
          });
        });
      });
    }

    test(
      '`exists` is not asked for it again, whoever found the error',
      () async {
        final asked = <String>[];
        late final Validator validator;
        validator = Validator(
          {
            'items': ['x', 1, 2, 3],
          },
          {
            'items.*': [
              Rules.integer(),
              Rules.custom((context) {
                if (context.value == 1) {
                  validator.addError('items.2', 'Not this one.');
                  return 'wrong';
                }
                return null;
              }),
              _Exists(asked),
            ],
          },
        );
        expect((await validator.run()).keys, ['items.0', 'items.2', 'items.1']);
        expect(asked, ['items.3']);
      },
    );

    test('`exists` is asked for it again in the next run', () async {
      final asked = <String>[];
      final data = <String, Object?>{'kind': 'x', 'code': 'x', 'day': 'x'};
      late final Validator validator;
      validator = Validator(data, {
        'kind': 'integer',
        'code': [Rules.integer(), _Exists(asked)],
        'day': [
          Rules.custom((context) {
            if (context.value == 'x') {
              validator.addError('day', 'Not this one.');
            }
            return null;
          }),
          _Exists(asked),
        ],
      });
      expect((await validator.run()).keys, ['kind', 'code', 'day']);
      expect(asked, isEmpty);
      data['code'] = data['day'] = 1;
      expect((await validator.run()).keys, ['kind']);
      expect(asked, ['code', 'day']);
    });
  });

  group('beside a long name that no rule asks for', () {
    for (final other in ['others.*', 'others.*.a', '*']) {
      test(
        'in_array:$other takes time in proportion to the input',
        () => expectLinear(size, (size) {
          final data = {
            'items': [1],
            'others': [1],
            'k' * (size ~/ 2): rows(size, (i) => i),
          };
          return validating(data, {'items.*': 'in_array:$other'});
        }),
      );
    }
  });

  group('compared with one long text', () {
    final texts = <String, String Function(int length)>{
      'spaces and a letter': (n) => '${' ' * n}x',
      'a letter and spaces': (n) => 'x${' ' * n}',
      'spaces and a digit': (n) => '${' ' * n}1',
      'digits': (n) => '9' * n,
      'letters': (n) => 'x' * n,
      'a date with a long fraction': (n) => '2020-01-01T00:00:00.${'9' * n}',
      'a date and spaces': (n) => '2020-01-01${' ' * n}',
    };
    const sizes = [
      'spaces and a letter',
      'a letter and spaces',
      'spaces and a digit',
      'digits',
      'letters',
    ];
    const dates = ['a date with a long fraction', 'a date and spaces'];
    for (final (rule, value, those) in [
      ('gt:other', (int i) => i, sizes),
      ('numeric|lte:other', (int i) => '$i', sizes),
      ('string|gte:other', (int i) => 'x$i', sizes),
      ('required_with:other', (int i) => i, sizes.take(1)),
      ('required_without:other', (int i) => i, sizes.take(1)),
      ('required_with_all:other', (int i) => i, sizes.take(1)),
      ('required_without_all:other', (int i) => i, sizes.take(1)),
      ('exclude_without:other', (int i) => i, sizes.take(1)),
      ('prohibits:other', (int i) => i, sizes.take(1)),
      ('after:other', (int i) => '2026-12-27', dates),
      ('date_format:Y-m-d|before:other', (int i) => '2026-12-27', dates),
    ]) {
      for (final what in those) {
        test(
          '$rule, $what: takes time in proportion to the input',
          () => expectLinear(size, (size) {
            final data = {
              'other': texts[what]!(size ~/ 2),
              'items': rows(size, value),
            };
            return validating(data, {'items.*.a': rule});
          }),
        );
      }
    }

    test('is read again by a rule that reads it in another way', () async {
      // The one asks for its number, the other for its length. A number is
      // shown as it was sent, as Laravel's `getSize` gives it.
      final other = '${'0' * 70}5';
      expect(
        await Validator(
          {'other': other, 'number': 3, 'text': 'x' * 20},
          {'number': 'numeric|gt:other', 'text': 'string|gt:other'},
        ).run(),
        {
          'number': ['The number field must be greater than $other.'],
          'text': ['The text field must be greater than 71 characters.'],
        },
      );
      // 1 February to the one, 2 January to the other.
      final dashes = '-' * 60;
      expect(
        await Validator(
          {
            'other': '01/02/2026$dashes',
            'day': '01/02/2026$dashes',
            'month': '01/15/2026$dashes',
          },
          {
            'day': 'date_format:d/m/Y$dashes|date_equals:other',
            'month': 'date_format:m/d/Y$dashes|after:other',
          },
        ).run(),
        isEmpty,
      );
      // Nothing to the one, a text to the other.
      expect(
        (await Validator(
          {'other': '\u3000' * 70, 'number': 1},
          {'text': 'required_with:other', 'number': 'prohibits:other'},
        ).run()).keys,
        ['number'],
      );
    });

    test('is another one for each element', () async {
      final errors = await Validator(
        {
          'items': [
            for (final length in [70, 80, 90])
              {'text': 'x' * 75, 'other': 'x' * length},
          ],
        },
        {'items.*.text': 'string|lt:items.*.other'},
      ).run();
      expect(errors.keys, ['items.0.text']);
    });
  });

  group('compared with two long texts that are the same', () {
    for (final (rule, value) in [
      ('required_without:title,body', null),
      ('exclude_without:title,body', null),
      ('required_with_all:title,body', 1),
      ('required_with:title|required_with:body', 1),
      ('required_if:title,1|required_if:body,1', 1),
      ('gt:title|gt:body', 'x'),
      ('after:title|after:body', '2026-12-27'),
    ]) {
      test(
        '$rule takes time in proportion to the input',
        () => expectLinear(size, (size) {
          final text = '2020-01-01${' ' * (size ~/ 3)}';
          final data = {
            'title': text,
            // Another String, as it comes with a request.
            'body': String.fromCharCodes(text.codeUnits),
            'items': [
              for (var i = 0; i < size ~/ 10; i++) {'z': ?value},
            ],
          };
          return validating(data, {'items.*.z': rule});
        }),
      );
    }
  });

  int characters(Map<String, List<String>> errors) => errors.entries.fold(
    0,
    (sum, error) =>
        sum +
        error.key.length +
        error.value.fold(0, (sum, message) => sum + message.length),
  );

  group('errors below a long name', () {
    final name = 'k' * 8000;
    final data = {name: List<Object?>.filled(8000, 'x')};

    test('end before their text is many times the input', () async {
      // All of them would be 128 million characters.
      final validator = Validator(data, {'*.*': 'integer'});
      final errors = await validator.run();
      expect(characters(errors), inInclusiveRange(4 << 20, 5 << 20));
      expect(errors.keys.first, '$name.0');
      expect(errors.values.first, ['The $name.0 field must be an integer.']);

      // And the same once more: each run counts from the beginning.
      expect(await validator.run(), errors);
    });

    test('end there in a run that waits for its rules too', () async {
      final errors = await Validator(data, {
        '*.*': Rules.custom((context) async => 'integer'),
      }).run();
      expect(characters(errors), inInclusiveRange(4 << 20, 5 << 20));
    });
  });

  test('every error comes where the names are short, however many', () async {
    // Together they are longer than the limit for long ones.
    final errors = await Validator(
      {'items': List<Object?>.filled(100000, 'x')},
      {'items.*': 'integer'},
    ).run();
    expect(errors, hasLength(100000));
    expect(characters(errors), greaterThan(4 << 20));
  });

  test('every error comes where the messages of the application are long, '
      'however many', () async {
    final errors = await Validator(
      {
        'items': [
          for (var i = 0; i < 20000; i++) {'id': 'x'},
        ],
      },
      {'items.*.id': 'integer'},
      messages: {'items.*.id.integer': 'Please read this. ' * 40},
    ).run();
    expect(errors, hasLength(20000));
    expect(characters(errors), greaterThan(12 << 20));
  });

  group('forEach', () {
    Future<(Map<String, List<String>>, int asked)> run(
      Map<String, Object?> data,
      Map<String, Object> Function(Object Function() rule) rules,
    ) async {
      var asked = 0;
      final errors = await Validator(
        data,
        rules(
          () => Rules.forEach((ForEachItem item) {
            asked++;
            return [Rules.integer()];
          }),
        ),
      ).run();
      return (errors, asked);
    }

    test('is not asked about elements whose names are too long', () async {
      final data = {'k' * 8000: List<Object?>.filled(8000, 1)};
      final (errors, asked) = await run(data, (rule) => {'*.*': rule()});
      expect(errors, {
        '*.*': ['The names of these fields are too long.'],
      });
      expect(asked, lessThan(3000));
    });

    test('is asked about as many in the next run', () async {
      // The names of both runs together would be too long.
      final validator = Validator(
        {'k' * 8000: List<Object?>.filled(1200, 1)},
        {
          '*.*': Rules.forEach((ForEachItem item) => [Rules.integer()]),
        },
      );
      expect(await validator.run(), isEmpty);
      expect(await validator.run(), isEmpty);
    });

    test('the names of the fields below an element count too', () async {
      final data = {'k' * 8000: List<Object?>.filled(8000, const {})};
      var asked = 0;
      final errors = await Validator(data, {
        '*.*': Rules.forEachNested((ForEachItem item) {
          asked++;
          return {
            for (var i = 0; i < 9; i++) 'f$i': [Rules.integer()],
          };
        }),
      }).run();
      expect(errors, {
        '*.*': ['The names of these fields are too long.'],
      });
      expect(asked, lessThan(300));
    });

    test('is asked about every element with a short name', () async {
      final data = {'items': List<Object?>.filled(100000, 1)};
      final (errors, asked) = await run(data, (rule) => {'items.*': rule()});
      expect(errors, isEmpty);
      expect(asked, 100000);
    });
  });

  test('a rule is told the names of the fields with a boolean rule', () async {
    final told = <Set<String>>{};
    await Validator(
      {
        'flag': true,
        'items': [
          {'on': true, 'n': 1},
          {'on': false, 'n': 2},
        ],
      },
      {
        'flag': 'boolean',
        'items.*.on': 'boolean',
        'items.*.n': Rules.custom((context) {
          told.add(context.booleans);
          return null;
        }),
      },
    ).run();
    // Written once for the run.
    expect(told, [
      {'flag', 'items.0.on', 'items.1.on'},
    ]);
  });

  test('a context made by hand names those fields in either way', () {
    for (final (booleans, expected) in [
      ({'items.0.on'}, true),
      ({'items.*.on'}, true),
      ({'items.1.on'}, false),
      (<String>{}, false),
    ]) {
      final context = ValidationContext(
        attribute: 'items.0.n',
        pattern: 'items.*.n',
        value: 1,
        present: true,
        data: const {},
        booleans: booleans,
      );
      expect(context.isBoolean('items.*.on'), expected, reason: '$booleans');
    }
  });

  test(r'a number may stand between any of the spaces that \s is', () async {
    final space = RegExp(r'\s');
    // Those of no other meaning in a number.
    final units = [
      for (var unit = 0; unit < 0x10000; unit++)
        if (!RegExp(r'[0-9+.\-]').hasMatch(String.fromCharCode(unit))) unit,
    ];
    for (final (before, after) in [(true, false), (false, true)]) {
      final errors = await Validator(
        {
          'items': [
            for (final unit in units)
              '${before ? String.fromCharCode(unit) : ''}5'
                  '${after ? String.fromCharCode(unit) : ''}',
          ],
        },
        {'items.*': 'gte:5'},
      ).run();
      expect(errors.keys, [
        for (var i = 0; i < units.length; i++)
          if (!space.hasMatch(String.fromCharCode(units[i]))) 'items.$i',
      ]);
    }
  });
}

/// Asks no database, but has the name of the rule that does.
final class _Exists extends Rule {
  const _Exists([this._asked]);

  final List<String>? _asked;

  @override
  String get name => 'exists';

  @override
  String? passes(ValidationContext c) {
    _asked?.add(c.attribute);
    return null;
  }
}
