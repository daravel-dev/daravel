import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Numbers that an `int` or a `double` cannot hold: they are compared by
/// their digits, and never read as another number.
void main() {
  test('a number beyond 64 bits is not read as an int', () async {
    for (final value in <Object>[
      1e20,
      -1e20,
      9223372036854775808.0, // 2^63
      '1e20',
      '9223372036854775808',
      double.maxFinite,
    ]) {
      final data = await Validator(
        {
          'n': value,
          'list': [value],
        },
        {'n': 'numeric', 'list': 'array'},
      ).validate();
      expect(() => data.integer('n'), throwsStateError, reason: '$value');
      expect(data.maybeInteger('n'), isNull, reason: '$value');
      expect(() => data.list<int>('list'), throwsStateError, reason: '$value');
      expect(() => data.field(const Field<int>('n')), throwsStateError);
      expect(data.number('n'), num.parse('$value'), reason: '$value');
    }
  });

  test('the largest that fit are read as they are', () async {
    for (final (value, read) in const <(Object, int)>[
      (-9223372036854775808.0, -9223372036854775808),
      (9223372036854774784.0, 9223372036854774784),
      ('9223372036854775807', 9223372036854775807),
      (1e18, 1000000000000000000),
      (42.0, 42),
    ]) {
      final data = await Validator({'n': value}, {'n': 'numeric'}).validate();
      expect(data.integer('n'), read, reason: '$value');
    }
  });

  // What Laravel answers, which compares the digits (Brick's BigNumber).
  for (final (text, rule, passes) in const [
    // The bound is an int that no double is.
    ('9007199254740993.0', 'min:9007199254740993', true),
    ('9007199254740993.0', 'max:9007199254740992', false),
    ('9007199254740992.9', 'min:9007199254740993', false),
    ('9007199254740993.1', 'max:9007199254740993', false),
    ('9007199254740993.00', 'size:9007199254740993', true),
    ('9007199254740993.0', 'between:9007199254740993,9007199254740995', true),
    ('9223372036854775807.0', 'max:9223372036854775807', true),
    ('9223372036854775807.0', 'min:9223372036854775807', true),
    ('9223372036854775808', 'max:9223372036854775807', false),
    ('-9007199254740993.0', 'max:-9007199254740993', true),
  ]) {
    test("'$text' ${passes ? 'meets' : 'does not meet'} $rule", () async {
      final errors = await Validator(
        {'amount': text},
        {'amount': 'numeric|$rule'},
      ).run();
      expect(errors.isEmpty, passes, reason: '$errors');
    });
  }
}
