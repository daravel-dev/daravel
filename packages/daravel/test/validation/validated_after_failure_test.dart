import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Waits extends Rule {
  _Waits({this.broken = false});
  final bool broken;
  @override
  String get name => 'waits';
  @override
  Future<String?> passes(ValidationContext context) async =>
      broken ? throw const FormatException() : null;
}

/// `validated()` is what passed: after a run with errors it throws them, as
/// Laravel's does (`Validator::validated`, 12.x :656-662).
void main() {
  test(
    'after fails() it throws the errors, and gives no refused value',
    () async {
      final validator = Validator(
        {'age': 'abc', 'name': 'Ann'},
        {'age': 'required|integer', 'name': 'string'},
      );
      expect(await validator.fails(), isTrue);
      expect(
        validator.validated,
        throwsA(
          isA<ValidationException>().having((e) => e.errors, 'errors', {
            'age': ['The age field must be an integer.'],
          }),
        ),
      );
    },
  );

  test('an error that a hook added counts, one that a later run has not '
      'does not', () async {
    var closed = true;
    final validator = Validator({'a': 1}, {'a': 'integer'})
      ..after((validator) {
        if (closed) {
          validator.addError('a', 'Closed.');
        }
      });
    expect(await validator.passes(), isFalse);
    expect(validator.validated, throwsA(isA<ValidationException>()));
    closed = false;
    expect(await validator.passes(), isTrue);
    expect(validator.validated().toMap(), {'a': 1});
  });

  test('after a run that threw there is nothing validated', () async {
    final validator = Validator(
      {'age': 'abc'},
      {
        'age': [_Waits(broken: true), Rules.integer()],
      },
    );
    await expectLater(validator.run(), throwsFormatException);
    expect(validator.validated, throwsStateError);

    final hooked = Validator({'age': 7}, {'age': 'integer'})
      ..after((_) => throw const FormatException());
    await expectLater(hooked.run(), throwsFormatException);
    expect(hooked.validated, throwsStateError, reason: 'it may have refused');
  });

  test('before a run it runs the rules that need no wait', () async {
    Validator validator(Object? age, Object rule) =>
        Validator({'age': age}, {'age': rule});
    expect(
      validator('abc', 'integer').validated,
      throwsA(isA<ValidationException>()),
    );
    expect(validator(7, 'integer').validated().toMap(), {'age': 7});
    // What has to wait is not waited for.
    final waiting = validator(7, [_Waits()]);
    expect(waiting.validated, throwsStateError);
    expect(
      (validator(7, 'integer')..after((_) {})).validated,
      throwsStateError,
    );
  });

  test('a hook reads what the rules let through', () async {
    Map<String, Object?>? seen;
    final validator = Validator({'a': 1, 'b': 2}, {'a': 'integer'})
      ..after((validator) => seen = validator.validated().toMap());
    expect(await validator.passes(), isTrue);
    expect(seen, {'a': 1});
  });
}
