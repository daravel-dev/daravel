import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Waits extends Rule {
  _Waits({this.broken = false});
  final bool broken;
  int asked = 0;
  @override
  String get name => 'waits';
  @override
  Future<String?> passes(ValidationContext context) async {
    asked++;
    return broken ? throw const FormatException() : null;
  }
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
    final broken = _Waits(broken: true);
    final validator = Validator(
      {'age': 'abc'},
      {
        'age': [broken, Rules.integer()],
      },
    );
    await expectLater(validator.run(), throwsFormatException);
    expect(validator.validated, throwsStateError);
    expect(broken.asked, 1, reason: 'the run that threw is not repeated');

    final hooked = Validator({'age': 7}, {'age': 'integer'})
      ..after((_) => throw const FormatException());
    await expectLater(hooked.run(), throwsFormatException);
    expect(hooked.validated, throwsStateError, reason: 'it may have refused');
  });

  test('before a run it is a StateError, and no rule is asked', () async {
    final waits = _Waits();
    for (final rule in <Object>[
      'integer',
      [waits],
    ]) {
      final validator = Validator({'age': 7}, {'age': rule});
      expect(validator.validated, throwsStateError);
      expect(waits.asked, 0);
      // Nothing is under way: what the message says to do works.
      expect((await validator.validate()).toMap(), {'age': 7});
      expect(validator.validated().toMap(), {'age': 7});
    }
  });

  test('while a run is under way it is a StateError', () async {
    final validator = Validator(
      {'age': 7},
      {
        'age': [_Waits()],
      },
    );
    final run = validator.run();
    expect(validator.validated, throwsStateError);
    expect(await run, isEmpty);
    expect(validator.validated().toMap(), {'age': 7});
  });

  test('a hook reads what the rules let through', () async {
    Map<String, Object?>? seen;
    final validator = Validator({'a': 1, 'b': 2}, {'a': 'integer'})
      ..after((validator) => seen = validator.validated().toMap());
    expect(await validator.passes(), isTrue);
    expect(seen, {'a': 1});
  });

  test(
    'a hook that read them, or a later one, can still refuse them',
    () async {
      Map<String, Object?>? seen;
      final validator = Validator({'a': 1}, {'a': 'integer'})
        ..after((validator) => seen = validator.validated().toMap())
        ..after((validator) => validator.addError('a', 'Closed.'));
      expect(await validator.passes(), isFalse);
      expect(seen, {'a': 1});
      expect(validator.validated, throwsA(isA<ValidationException>()));
    },
  );
}
