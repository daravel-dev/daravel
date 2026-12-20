import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `in_array` with data keys that hold a dot (#852). Laravel's
/// `Validator::parseData` puts a placeholder in place of such a dot before
/// any rule runs, so `validateInArray` (`Arr::dot`, then `Str::is` of the
/// parameter) sees a key that holds a dot as one key: a `*` of the
/// parameter takes it whole, as any text, and a dot of the parameter never
/// matches the dot inside it. Two leaves whose keys read alike once
/// written with dots (`{"a.b": 1, "a": {"b": 2}}`) are two values.
void main() {
  // Whether `in_array:[other]` finds [value] in [data].
  Future<bool> found(
    Object? value,
    Map<String, Object?> data,
    String other,
  ) async => (await Validator(
    {...data, 'value': value},
    {'value': 'in_array:$other'},
  ).run()).isEmpty;

  group('two leaves that read alike are two values', () {
    test('a `*` takes both, whichever comes first', () async {
      for (final data in <Map<String, Object?>>[
        {
          'a.b': 1,
          'a': {'b': 2},
        },
        {
          'a': {'b': 2},
          'a.b': 1,
        },
      ]) {
        expect(await found(1, data, '*'), isTrue, reason: '$data');
        expect(await found(2, data, '*'), isTrue, reason: '$data');
        expect(await found(1, data, 'a*'), isTrue, reason: '$data');
        expect(await found(2, data, 'a*'), isTrue, reason: '$data');
      }
    });

    test('`a.b` is the key `b` of `a`, never the key `a.b`', () async {
      for (final data in <Map<String, Object?>>[
        {
          'a.b': 1,
          'a': {'b': 2},
        },
        {
          'a': {'b': 2},
          'a.b': 1,
        },
      ]) {
        expect(await found(2, data, 'a.b'), isTrue, reason: '$data');
        expect(await found(1, data, 'a.b'), isFalse, reason: '$data');
      }
    });

    test('below a wildcard too', () async {
      final data = {
        'others': [
          {
            'x.y': 1,
            'x': {'y': 2},
          },
        ],
      };
      expect(await found(1, data, 'others.*'), isTrue);
      expect(await found(2, data, 'others.*'), isTrue);
      expect(await found(2, data, 'others.*.y'), isTrue);
      expect(await found(1, data, 'others.*.y'), isFalse);
      expect(await found(2, data, 'others.0.x.y'), isTrue);
      expect(await found(1, data, 'others.0.x.y'), isFalse);
    });
  });

  group('a key that holds a dot is one key', () {
    test('it is not below the key its first part names', () async {
      final data = {
        'a': [1],
        'a.x': 5,
      };
      expect(await found(1, data, 'a.*'), isTrue);
      expect(await found(5, data, 'a.*'), isFalse);
      expect(await found(5, data, 'a*'), isTrue);
      expect(await found(5, data, '*x'), isTrue);
    });

    test('a dot of the parameter matches a nesting dot only', () async {
      final data = {
        'others': {'x.y': 7, 'z': 8},
      };
      expect(await found(7, data, 'others.*'), isTrue);
      expect(await found(8, data, 'others.*'), isTrue);
      expect(await found(7, data, 'others.*.y'), isFalse);
      expect(await found(7, data, 'others.x.y'), isFalse);
      expect(await found(7, data, 'others.x*y'), isTrue);
    });

    test('no character of the parameter matches the dot in a key', () async {
      // Whatever stands for the dot in a key, a parameter that holds it
      // still does not match: only a `*` does.
      for (final unit in [0xE000, 0xE001, 0xFFFF, 0x0000, 0x0001]) {
        final char = String.fromCharCode(unit);
        expect(
          await found(1, {'a.b': 1}, 'a${char}b'),
          isFalse,
          reason: 'U+${unit.toRadixString(16)}',
        );
        expect(
          await found(1, {'a.b': 1}, 'a$char*'),
          isFalse,
          reason: 'U+${unit.toRadixString(16)}',
        );
      }
      expect(await found(1, {'a.b': 1}, 'a*b'), isTrue);
    });

    test('a key that holds such a character stays apart too', () async {
      for (final unit in [0xE000, 0xE001]) {
        final char = String.fromCharCode(unit);
        final data = {'a${char}b': 3, 'a.b': 4};
        expect(await found(3, data, 'a*b'), isTrue);
        expect(await found(4, data, 'a*b'), isTrue);
        expect(await found(3, data, 'a${char}b'), isTrue);
        expect(await found(4, data, 'a${char}b'), isFalse);
      }
    });
  });
}
