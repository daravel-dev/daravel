import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Asks extends Rule {
  _Asks(this.answers);
  final List<Completer<String?>> answers;
  int _asked = 0;
  @override
  String get name => 'asks';
  @override
  Future<String?> passes(ValidationContext c) => answers[_asked++].future;
}

/// A validator holds the answer of one run.
void main() {
  test('a run begun while another is under way is refused, and the first '
      'keeps its answer', () async {
    final answers = [Completer<String?>(), Completer<String?>()];
    final validator = Validator(
      {'email': 'a@example.com'},
      {
        'email': [_Asks(answers)],
      },
    );
    final first = validator.run();
    await expectLater(validator.run(), throwsStateError);
    await expectLater(validator.validate(), throwsStateError);
    answers.first.complete('taken');
    expect(await first, {
      'email': ['The email field is invalid.'],
    });

    answers.last.complete(null);
    expect(await validator.run(), isEmpty, reason: 'one after the other');
  });

  test('a run that throws does not block the next', () async {
    var broken = true;
    final validator = Validator({'a': 1}, {'a': 'integer'})
      ..after((_) => broken ? throw const FormatException() : null);
    await expectLater(validator.run(), throwsFormatException);
    broken = false;
    expect(await validator.passes(), isTrue);
  });

  group('validate() gives what its own run read, also when the next begins '
      'before its caller goes on', () {
    var hidden = true;
    setUp(() => hidden = true);
    // `price` is left out of the first run only.
    Validator validator(Map<String, Object> rules) => Validator(
      {'price': 42, 'email': 'a@example.com'},
      {
        'price': Rules.whenInput(
          (_) => hidden,
          [Rules.exclude()],
          otherwise: [Rules.integer()],
        ),
        ...rules,
      },
    );

    test('at once', () async {
      final both = validator(const {});
      final first = both.validate();
      hidden = false;
      final second = both.validate();
      expect((await first).toMap(), isEmpty);
      expect((await second).toMap(), {'price': 42});
    });

    test('after a rule that waits', () async {
      final answers = [Completer<String?>(), Completer<String?>()];
      final both = validator({
        'email': [_Asks(answers)],
      });
      final first = both.validate();
      hidden = false;
      answers.first.complete(null);
      // The next one, in the first moment that the validator takes it.
      Object? second;
      while (second == null) {
        try {
          second = both.validateNow();
        } on StateError {
          await null;
        }
      }
      expect((await first).toMap(), {'email': 'a@example.com'});
      answers.last.complete(null);
      expect((await (second as Future<ValidatedData>)).toMap(), {
        'price': 42,
        'email': 'a@example.com',
      });
    });
  });
}
