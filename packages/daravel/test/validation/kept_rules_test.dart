import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Later extends Rule {
  const _Later(this.log, this.answer);
  final List<String> log;
  final String? answer;
  @override
  String get name => 'later';
  @override
  Future<String?> passes(ValidationContext context) async {
    log.add('${context.attribute} asked');
    await Future<void>.delayed(const Duration(milliseconds: 2));
    log.add('${context.attribute} answered');
    return answer;
  }
}

final class _Now extends Rule {
  const _Now(this.log, this.answer);
  final List<String> log;
  final String? answer;
  @override
  String get name => 'now';
  @override
  String? passes(ValidationContext context) {
    log.add('${context.attribute} now');
    return answer;
  }
}

final class _Fails extends Rule {
  const _Fails({required this.later});
  final bool later;
  @override
  String get name => 'fails';
  @override
  FutureOr<String?> passes(ValidationContext context) =>
      later ? Future.error(StateError('later')) : throw StateError('now');
}

void main() {
  test('the rules of a text are the caller\'s own list', () {
    const dsl = 'required|string|max:255';
    final first = RuleParser.parse(dsl);
    first
      ..clear()
      ..add(Rules.integer());
    expect(
      [for (final rule in RuleParser.parse(dsl)) rule.name],
      ['required', 'string', 'max'],
    );
    final validator = Validator({'a': 'x'}, {'a': dsl});
    validator.rules['a']!.add(Rules.integer());
    expect(Validator({'a': 'x'}, {'a': dsl}).rules['a'], hasLength(3));
  });

  test('a text that is refused is refused every time', () {
    for (var i = 0; i < 2; i++) {
      expect(() => RuleParser.parse('required|strng'), throwsArgumentError);
      expect(() => RuleParser.parse('max:many'), throwsFormatException);
    }
  });

  test('texts with a value in them each keep their own', () async {
    for (var i = 0; i < 1500; i++) {
      final validator = Validator({'n': i}, {'n': 'integer|in:$i'});
      expect(await validator.passes(), isTrue, reason: '$i');
    }
    expect(await Validator({'n': 1}, {'n': 'integer|in:0'}).passes(), isFalse);
  });

  test('a rule that waits holds the rules and attributes after it', () async {
    final log = <String>[];
    final validator = Validator(
      {'a': 1, 'b': 2},
      {
        'a': [
          _Now(log, 'number one'),
          _Later(log, 'number two'),
          _Now(log, 'number three'),
        ],
        'b': [_Now(log, null), _Later(log, null)],
      },
    );
    expect(await validator.run(), {
      'a': ['number one', 'number two', 'number three'],
    });
    expect(log, [
      'a now', 'a asked', 'a answered', 'a now', //
      'b now', 'b asked', 'b answered',
    ]);
    expect(validator.failed(), {
      'a': ['now', 'later', 'now'],
    });
  });

  test('bail and exclude end the rules after a wait too', () async {
    final log = <String>[];
    expect(
      await Validator(
        {'a': 1},
        {
          'a': [Rules.bail(), _Later(log, 'too late'), _Now(log, 'never')],
        },
      ).run(),
      {
        'a': ['too late'],
      },
    );
    expect(log, ['a asked', 'a answered']);
    final excluded = Validator(
      {'a': 1, 'b': 2},
      {
        'a': [_Later(log, null), Rules.exclude(), _Now(log, 'never')],
        'b': 'required_with:a|integer',
      },
    );
    expect((await excluded.validate()).toMap(), {'b': 2});
    expect(log, hasLength(4));
  });

  test('an error of a rule is the run\'s, thrown at once or later', () async {
    for (final later in [false, true]) {
      final future = Validator(
        {'a': 1},
        {
          'a': [_Fails(later: later)],
        },
      ).run();
      await expectLater(future, throwsStateError);
    }
  });

  test('a validator run twice answers for the input as it is then', () async {
    final data = <String, Object?>{
      'tags': ['a', 'a'],
    };
    final validator = Validator(data, {'tags.*': 'distinct'});
    expect((await validator.run()).keys, ['tags.0', 'tags.1']);
    data['tags'] = ['a', 'b'];
    expect(await validator.run(), isEmpty);
  });
}
