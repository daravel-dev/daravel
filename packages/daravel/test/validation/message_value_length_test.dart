import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A value taken from the request is shown in a validation message up to
/// 255 characters (code points), then `...` (ADR-030, section 4). Laravel
/// shows it whole; for 255 characters or fewer the message is Laravel's,
/// which the goldens pin (`required_if_golden_test.dart`,
/// `dependent_messages_golden_test.dart`). What the developer writes in a
/// rule is never limited.
void main() {
  // U+1F600: one character, two UTF-16 code units.
  final astral = String.fromCharCode(0x1F600);
  // The first half of a surrogate pair alone, as JSON's "\ud83d" decodes.
  final loneHigh = String.fromCharCode(0xD83D);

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

      test('unchanged for null, a number and a bool', () async {
        expect(await shown(c, null, 'null'), 'empty');
        expect(await shown(c, 5, '5'), '5');
        expect(await shown(c, 2.5, '2.5'), '2.5');
        expect(await shown(c, true, 'true'), 'true');
      });
    });
  }

  test('a list or a map of the other field is still "array"', () async {
    // `required_if` never matches an array, so the five others.
    final list = List<Object?>.generate(300, (i) => i);
    final map = <String, Object?>{for (var i = 0; i < 300; i++) 'k$i': i};
    expect('$list'.length, greaterThan(255));
    for (final c in dependent.skip(1)) {
      expect(await shown(c, list, '$list'), 'array');
      expect(await shown(c, map, '$map'), 'array');
    }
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

  group('what the developer writes in the rule is shown whole', () {
    final words = [for (var i = 0; i < 400; i++) 'word$i'];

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

    test('the size of a compared field is its number', () async {
      final errors = await Validator(
        {'x': 'short', 'b': 'b' * 300},
        {'x': 'gt:b'},
      ).run();
      expect(errors['x'], ['The x field must be greater than 300 characters.']);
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
