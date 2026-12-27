import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/rule_names.dart';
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

  test('the arguments of a rule are the caller\'s own too', () {
    const dsl = 'required|in:red,blue';
    final values = (RuleParser.parse(dsl)[1] as InRule).values;
    values[0] = 'green';
    values.add('yellow');
    expect((RuleParser.parse(dsl)[1] as InRule).values, ['red', 'blue']);
    final modes = (RuleParser.parse('email:rfc').single as EmailRule).modes;
    modes.clear();
    expect((RuleParser.parse('email:rfc').single as EmailRule).modes, {'rfc'});
    final schemes = (RuleParser.parse('url:ftp').single as UrlRule).protocols;
    schemes.add('http');
    expect((RuleParser.parse('url:ftp').single as UrlRule).protocols, ['ftp']);
  });

  test('url is a rule of a plan, with schemes and without', () {
    for (final dsl in ['url', 'required|url|max:255', 'url:https']) {
      RuleParser.parse(dsl);
      expect(RuleParser.keptForPlan(dsl), isNotNull, reason: dsl);
    }
  });

  test('a rule that is kept has nothing in it that can be changed', () {
    final source = [
      for (final name in ['rules', 'rule'])
        File('lib/src/validation/$name.dart').readAsStringSync(),
    ].join('\n');
    // The fields a class declares, and those of what it extends.
    List<String> fieldsOf(String type) {
      final declared = RegExp(
        'class $type(?:<.*?>)?(?: extends (\\w+))?[^{]*\\{(.*?)\n\\}',
        dotAll: true,
      ).firstMatch(source);
      if (declared == null) {
        fail('$type is not in the sources read here');
      }
      return [
        for (final field in RegExp(
          r'^  (?!static |const |.* get )((?:late |final |var )?[A-Z_a-z][\w<>?, ]*) '
          r'\w+(?: =.*)?;$',
          multiLine: true,
        ).allMatches(declared[2]!))
          field[1]!,
        if (declared[1] case final parent?) ...fieldsOf(parent),
      ];
    }

    const unchanging = {
      'final String', 'final String?', 'final num', 'final num?', //
      'final int', 'final int?', 'final bool',
    };
    final shared = <String>{};
    for (final name in RuleNames.all) {
      for (final arguments in [
        '',
        ':1',
        ':1,2',
        ':a',
        ':a,b',
        ':a,b,c,d,e,f',
      ]) {
        final Rule first;
        try {
          first = RuleParser.parse('$name$arguments').single;
        } on Object {
          continue;
        }
        // A constant is the same object without being kept, and nothing in it
        // can be changed.
        final made = RuleParser.parseOne('$name$arguments');
        if (identical(made, RuleParser.parseOne('$name$arguments'))) {
          continue;
        }
        if (identical(first, RuleParser.parse('$name$arguments').single)) {
          shared.add(name);
          expect(
            fieldsOf('${first.runtimeType}').toSet().difference(unchanging),
            isEmpty,
            reason: '$name$arguments is a ${first.runtimeType}',
          );
        }
      }
    }
    expect(shared, containsAll(['max', 'between', 'digits']));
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
