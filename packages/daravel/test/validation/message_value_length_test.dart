import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A value taken from the request is shown in a validation message up to
/// 255 characters (code points), then `...` (ADR-030, section 4). Laravel
/// shows it whole; for 255 characters or fewer the message is Laravel's,
/// which the goldens pin (`required_if_golden_test.dart`,
/// `dependent_messages_golden_test.dart`). The limit is on what `:value`
/// of the six rules and `:unexpected` of `array_keys` show, whatever its
/// origin: a rule value of more than 255 characters that the input matches
/// is cut too. Everything else the developer writes in a rule is whole.
void main() {
  // U+1F600: one character, two UTF-16 code units.
  final astral = String.fromCharCode(0x1F600);
  // The first half of a surrogate pair alone, as JSON's "\ud83d" decodes.
  final loneHigh = String.fromCharCode(0xD83D);
  // The second half of a surrogate pair alone.
  final loneLow = String.fromCharCode(0xDE00);
  // The first BMP character after the surrogates, and the last but two.
  final privateUse = String.fromCharCode(0xE000);
  final replacement = String.fromCharCode(0xFFFD);

  /// One rule whose `:value` is the input of the other field `b`: the rule
  /// that turns on when `b` is [value], the input of `x` that then fails
  /// it (`#absent` for no key), and the message around `:value`.
  final dependent =
      <
        ({
          String name,
          Rule Function(String value) rule,
          Object? x,
          String before,
        })
      >[
        (
          name: 'required_if',
          rule: (value) => Rules.requiredIf('b', value),
          x: '#absent',
          before: 'The x field is required when b is ',
        ),
        (
          name: 'accepted_if',
          rule: (value) => Rules.acceptedIf('b', [value]),
          x: 'no',
          before: 'The x field must be accepted when b is ',
        ),
        (
          name: 'declined_if',
          rule: (value) => Rules.declinedIf('b', [value]),
          x: 'yes',
          before: 'The x field must be declined when b is ',
        ),
        (
          name: 'prohibited_if',
          rule: (value) => Rules.prohibitedIf('b', [value]),
          x: 'filled',
          before: 'The x field is prohibited when b is ',
        ),
        (
          name: 'missing_if',
          rule: (value) => Rules.missingIf('b', [value]),
          x: 'here',
          before: 'The x field must be missing when b is ',
        ),
        (
          name: 'present_if',
          rule: (value) => Rules.presentIf('b', [value]),
          x: '#absent',
          before: 'The x field must be present when b is ',
        ),
      ];

  /// What the message of [c] shows for `:value` when the other field's
  /// input is [b] and the rule compares it with [ruleValue].
  Future<String> shown(
    ({String name, Rule Function(String value) rule, Object? x, String before})
    c,
    Object? b,
    String ruleValue,
  ) async {
    final errors = await Validator(
      {'b': b, if (c.x != '#absent') 'x': c.x},
      {
        'x': [c.rule(ruleValue)],
      },
    ).run();
    expect(errors.keys, ['x'], reason: c.name);
    final message = errors['x']!.single;
    expect(message, startsWith(c.before), reason: c.name);
    expect(message, endsWith('.'), reason: c.name);
    return message.substring(c.before.length, message.length - 1);
  }

  for (final c in dependent) {
    group('${c.name} shows the other field', () {
      test('whole at 255 characters and below', () async {
        for (final value in ['paid', 'a' * 254, 'a' * 255]) {
          expect(await shown(c, value, value), value);
        }
      });

      test('as its first 255 characters and ... from 256 on', () async {
        expect(await shown(c, 'a' * 256, 'a' * 256), '${'a' * 255}...');
        final long = '${'a' * 200}${'b' * 100000}';
        expect(await shown(c, long, long), '${'a' * 200}${'b' * 55}...');
      });

      test('counting an astral character once, never cut in half', () async {
        // 255 characters in 256 code units: whole.
        final at255 = '${'a' * 254}$astral';
        expect(await shown(c, at255, at255), at255);
        // The 255th character is astral and a 256th follows.
        final past = '${'a' * 254}${astral}b';
        expect(await shown(c, past, past), '${'a' * 254}$astral...');
        // The 256th character is astral: it goes, both halves.
        final at256 = '${'a' * 255}$astral';
        expect(await shown(c, at256, at256), '${'a' * 255}...');
        // 255 astral characters are 510 code units, and whole.
        expect(await shown(c, astral * 255, astral * 255), astral * 255);
        expect(
          await shown(c, astral * 256, astral * 256),
          '${astral * 255}...',
        );
      });

      test('with a lone surrogate counted as one character', () async {
        final lone = '${'a' * 254}${loneHigh}b';
        expect(await shown(c, lone, lone), '${'a' * 254}$loneHigh...');
        final whole = '${'a' * 254}$loneHigh';
        expect(await shown(c, whole, whole), whole);
      });

      test('whole at 255 characters in 256 code units that end in the first '
          'half of a pair', () async {
        // Nothing follows the last unit: there is no second half to read.
        final whole = '$astral${'a' * 253}$loneHigh';
        expect(whole.length, 256);
        expect(whole.runes, hasLength(255));
        expect(await shown(c, whole, whole), whole);
        // The same shape with a 256th character: cut after the lone half.
        final past = '$astral${'a' * 253}${loneHigh}b';
        expect(past.runes, hasLength(256));
        expect(await shown(c, past, past), '$astral${'a' * 253}$loneHigh...');
        final further = '$astral${'a' * 253}$loneHigh${'b' * 40}$loneHigh';
        expect(
          await shown(c, further, further),
          '$astral${'a' * 253}$loneHigh...',
        );
      });

      test('with two second halves in a row counted as two characters, 255 '
          'kept', () async {
        // The 254th and 255th characters, and a 256th after them.
        final value = '${'a' * 253}$loneLow${loneLow}b';
        expect(value.runes, hasLength(256));
        final cut = await shown(c, value, value);
        expect(cut, '${'a' * 253}$loneLow$loneLow...');
        expect(cut.runes, hasLength(255 + 3));
        // The 255th and 256th: the second one goes.
        final at256 = '${'a' * 254}$loneLow$loneLow';
        expect(at256.runes, hasLength(256));
        final cutAt256 = await shown(c, at256, at256);
        expect(cutAt256, '${'a' * 254}$loneLow...');
        expect(cutAt256.runes, hasLength(255 + 3));
      });

      test('with a first half before a character above U+DFFF counted as '
          'two characters, 255 kept', () async {
        for (final bmp in [privateUse, replacement]) {
          // The 254th and 255th characters, and a 256th after them.
          final value = '${'a' * 253}$loneHigh${bmp}b';
          expect(value.runes, hasLength(256));
          final cut = await shown(c, value, value);
          expect(cut, '${'a' * 253}$loneHigh$bmp...');
          expect(cut.runes, hasLength(255 + 3));
          // The 255th and 256th: the character after the half goes.
          final at256 = '${'a' * 254}$loneHigh$bmp';
          expect(at256.runes, hasLength(256));
          final cutAt256 = await shown(c, at256, at256);
          expect(cutAt256, '${'a' * 254}$loneHigh...');
          expect(cutAt256.runes, hasLength(255 + 3));
        }
      });

      test('unchanged for null, a number and a bool', () async {
        expect(await shown(c, null, 'null'), 'empty');
        expect(await shown(c, 5, '5'), '5');
        expect(await shown(c, 2.5, '2.5'), '2.5');
        expect(await shown(c, true, 'true'), 'true');
      });
    });
  }

  // A list, a map or an object of the other field equals no rule value as
  // PHP's loose `==` compares them. It is taken for `true` under a
  // `boolean` rule on the other field, which it then fails as well, as in
  // Laravel: that is where its text reaches a message.
  Future<String> shownAsTrue(
    ({String name, Rule Function(String value) rule, Object? x, String before})
    c,
    Object? b,
  ) async {
    final errors = await Validator(
      {'b': b, if (c.x != '#absent') 'x': c.x},
      {
        'b': 'boolean',
        'x': [c.rule('true')],
      },
    ).run();
    expect(errors.keys, unorderedEquals(['b', 'x']), reason: c.name);
    final message = errors['x']!.single;
    expect(message, startsWith(c.before), reason: c.name);
    expect(message, endsWith('.'), reason: c.name);
    return message.substring(c.before.length, message.length - 1);
  }

  test('a list or a map of the other field is still "array"', () async {
    final list = List<Object?>.generate(300, (i) => i);
    final map = <String, Object?>{for (var i = 0; i < 300; i++) 'k$i': i};
    expect('$list'.length, greaterThan(255));
    for (final c in dependent) {
      expect(await shownAsTrue(c, list), 'array');
      expect(await shownAsTrue(c, map), 'array');
    }
  });

  test('an object of the other field is limited by its text', () async {
    // In a Validator built in code the input can be any object. It is
    // shown as its `toString()`.
    for (final c in dependent) {
      expect(await shownAsTrue(c, const _Text(5000)), '${'o' * 255}...');
      expect(await shownAsTrue(c, const _Text(255)), 'o' * 255);
    }
    final errors = await Validator(
      {'b': const _Text(5000), 'x': 'no'},
      {
        'b': 'boolean',
        'x': [
          Rules.acceptedIf('b', ['true']),
        ],
      },
    ).run();
    expect(errors['x']!.single, hasLength(298));
  });

  test('a rule value of more than 255 characters that the input matches is '
      'shown cut: :value is the input', () async {
    final value = 'v' * 300;
    final errors = await Validator(
      {'b': value},
      {'x': 'required_if:b,$value'},
    ).run();
    expect(errors['x'], ['The x field is required when b is ${'v' * 255}....']);
  });

  group('array_keys :unexpected, the keys of the request', () {
    Future<String> unexpected(Map<String, Object?> value) async {
      final errors = await Validator(
        {'m': value},
        {'m': 'array_keys:a,b'},
        messages: const {'array_keys': ':unexpected|:values'},
      ).run();
      return errors['m']!.single;
    }

    test('are shown whole up to 255 characters', () async {
      expect(await unexpected({'a': 1, 'x': 1, 'y': 1}), 'x, y|a, b');
      final key = 'k' * 255;
      expect(await unexpected({key: 1}), '$key|a, b');
    });

    test('are shown as 255 characters and ... beyond', () async {
      expect(await unexpected({'k' * 256: 1}), '${'k' * 255}...|a, b');
      // The limit is on the list, not on each key.
      expect(
        await unexpected({'k' * 200: 1, 'l' * 200: 1}),
        '${'k' * 200}, ${'l' * 53}...|a, b',
      );
      expect(
        await unexpected({'${'k' * 254}${astral}z': 1}),
        '${'k' * 254}$astral...|a, b',
      );
    });
  });

  group('everything else the developer writes in a rule is shown whole', () {
    final words = [for (var i = 0; i < 400; i++) 'word$i'];

    test('the values of prohibited_unless', () async {
      final errors = await Validator(
        {'b': 'none', 'x': 'filled'},
        {
          'x': [Rules.prohibitedUnless('b', words)],
        },
      ).run();
      expect(words.join(', ').length, greaterThan(255));
      expect(errors['x'], [
        'The x field is prohibited unless b is in ${words.join(', ')}.',
      ]);
    });

    test('the fields of required_with, required_without, required_with_all '
        'and required_without_all', () async {
      final fields = [for (var i = 0; i < 40; i++) 'field$i'];
      final list = fields.join(' / ');
      expect(list.length, greaterThan(255));
      final present = {for (final field in fields) field: 'here'};
      expect(
        await Validator(present, {
          'w': [Rules.requiredWith(fields)],
          'a': [Rules.requiredWithAll(fields)],
        }).run(),
        {
          'w': ['The w field is required when $list is present.'],
          'a': ['The a field is required when $list are present.'],
        },
      );
      expect(
        await Validator(const <String, Object?>{}, {
          'o': [Rules.requiredWithout(fields)],
          'n': [Rules.requiredWithoutAll(fields)],
        }).run(),
        {
          'o': ['The o field is required when $list is not present.'],
          'n': ['The n field is required when none of $list are present.'],
        },
      );
    });

    test('the fields of missing_with, present_with and prohibits', () async {
      final fields = [for (var i = 0; i < 40; i++) 'field$i'];
      final list = fields.join(' / ');
      final present = {for (final field in fields) field: 'here'};
      expect(
        await Validator(
          {...present, 'm': 'here', 'h': 'here'},
          {
            'm': [Rules.missingWith(fields)],
            'p': [Rules.presentWith(fields)],
            'h': [Rules.prohibits(fields)],
          },
        ).run(),
        {
          'm': ['The m field must be missing when $list is present.'],
          'p': ['The p field must be present when $list is present.'],
          'h': ['The h field prohibits $list from being present.'],
        },
      );
    });

    test('a long in: list', () async {
      final errors = await Validator(
        {'x': 'other'},
        {'x': 'in:${words.join(',')}'},
        messages: const {'in': 'One of: :values'},
      ).run();
      expect(words.join(', ').length, greaterThan(255));
      expect(errors['x'], ['One of: ${words.join(', ')}']);
    });

    test('a long starts_with list, in its own message', () async {
      final errors = await Validator(
        {'x': 'other'},
        {
          'x': [Rules.startsWith(words)],
        },
      ).run();
      expect(errors['x'], [
        'The x field must start with one of the following: '
            '${words.join(', ')}.',
      ]);
    });

    test('the values of required_unless and of array_keys', () async {
      final errors = await Validator(
        {
          'b': 'none',
          'm': {'z': 1},
        },
        {
          'x': [Rules.requiredUnlessIn('b', words)],
          'm': [Rules.arrayKeys(words)],
        },
      ).run();
      expect(errors['x'], [
        'The x field is required unless b is in ${words.join(', ')}.',
      ]);
      expect(errors['m'], [
        'The m field must only contain the following keys: '
            '${words.join(', ')}.',
      ]);
    });

    test(
      ':value of missing_unless and present_unless, the rule value',
      () async {
        final value = 'v' * 300;
        final errors = await Validator(
          {'b': 'none', 'x': 'here'},
          {
            'x': [
              Rules.missingUnless('b', [value]),
            ],
            'y': [
              Rules.presentUnless('b', [value]),
            ],
          },
        ).run();
        expect(errors['x'], [
          'The x field must be missing unless b is $value.',
        ]);
        expect(errors['y'], [
          'The y field must be present unless b is $value.',
        ]);
      },
    );

    test('a long field name and a long custom attribute name', () async {
      final field = 'f' * 300;
      final name = 'The other field ${'n' * 300}';
      final rules = {
        field: [Rules.requiredIf('b', 'on')],
        'x': [Rules.requiredIf(field, 'on')],
      };
      expect(await Validator({'b': 'on'}, rules).run(), {
        field: ['The $field field is required when b is on.'],
      });
      expect(
        await Validator({field: 'on'}, rules, attributes: {field: name}).run(),
        {
          'x': ['The x field is required when $name is on.'],
        },
      );
    });

    test('gt shows the size of the other field, or its name when it is '
        'absent', () async {
      final errors = await Validator(
        {'x': 'short', 'b': 'b' * 300},
        {'x': 'gt:b'},
      ).run();
      expect(errors['x'], ['The x field must be greater than 300 characters.']);
      final field = 'f' * 300;
      expect(await Validator({'x': 'short'}, {'x': 'gt:$field'}).run(), {
        'x': ['The x field must be greater than $field characters.'],
      });
    });
  });

  test('500 attributes that depend on one field of 100 001 characters: the '
      'messages stay below 200 000 characters', () async {
    final errors = await Validator(
      {
        'b': '1${' ' * 100000}',
        'items': [for (var i = 0; i < 500; i++) <String, Object?>{}],
      },
      {'items.*.x': 'required_if:b,1'},
    ).run();
    expect(errors, hasLength(500));
    final total = errors.values
        .expand((messages) => messages)
        .fold<int>(0, (sum, message) => sum + message.length);
    // It was 50 022 890: each of the 500 messages held the whole field.
    expect(total, lessThan(200000));
    expect(errors['items.0.x'], [
      'The items.0.x field is required when b is 1${' ' * 254}....',
    ]);
  });
}

/// An input that is no string, number, bool, list or map: its text is
/// [length] times `o`.
final class _Text {
  const _Text(this.length);

  final int length;

  @override
  String toString() => 'o' * length;
}
