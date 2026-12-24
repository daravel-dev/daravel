import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A number sent as text is compared with `min`, `max`, `between` and `size`
/// by all its digits, as Laravel does, not by the double nearest to it.
void main() {
  // What Laravel 13.42 answers.
  for (final (text, rule, passes) in const [
    ('1.0000000000000001', 'max:1', false),
    ('1.0000000000000000', 'max:1', true),
    ('0.9999999999999999999', 'max:1', true),
    ('0.9999999999999999999', 'min:1', false),
    ('1.0000000000000001', 'min:1', true),
    ('1.0000000000000001', 'size:1', false),
    ('1.000', 'size:1', true),
    ('0.1', 'max:0.1', true),
    ('0.10000000000000000001', 'max:0.1', false),
    ('0.09999999999999999999', 'min:0.1', false),
    ('1.0000000000000001', 'between:0,1', false),
    ('0.9999999999999999999', 'between:1,2', false),
    ('1.5', 'between:1,2', true),
    ('9007199254740993', 'max:9007199254740992', false),
    ('9007199254740992.5', 'max:9007199254740992', false),
    ('-1.0000000000000001', 'min:-1', false),
    ('-0.0', 'size:0', true),
    (' 1.0000000000000001 ', 'max:1', false),
    ('1e0', 'size:1', true),
    ('10000000000000001e-16', 'max:1', false),
  ]) {
    test("'$text' ${passes ? 'meets' : 'does not meet'} $rule", () async {
      for (final kind in ['numeric|$rule', '$rule|numeric']) {
        final errors = await Validator(
          {'amount': text},
          {'amount': kind},
        ).run();
        expect(errors.isEmpty, passes, reason: kind);
      }
    });
  }

  test('a text that is no number is measured by its length', () async {
    final validator = Validator(
      {'a': 'abc', 'b': '1.'},
      {'a': 'size:3', 'b': 'size:2'},
    );
    expect(await validator.run(), isEmpty);
  });
}
