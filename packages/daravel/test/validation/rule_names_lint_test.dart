import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/rule_names.dart';
import 'package:daravel_lints/daravel_lints.dart';
// ignore: implementation_imports
import 'package:daravel_lints/src/rule_parameters.dart';
import 'package:test/test.dart';

/// `daravel_lints` cannot depend on the framework, so the lint keeps its own
/// copy of the rule names; this keeps it equal to `RuleParser`.
void main() {
  final source = File('lib/src/validation/rule_parser.dart').readAsStringSync();
  final parserNames = {
    for (final arm in RegExp(
      r"^\s+((?:'[a-z0-9_]+'(?: \|\| )?)+) =>",
      multiLine: true,
    ).allMatches(source))
      for (final name in RegExp("'([a-z0-9_]+)'").allMatches(arm[1]!)) name[1]!,
  };

  test('the lint knows exactly the rules RuleParser parses', () {
    expect(parserNames, hasLength(greaterThan(60)));
    expect(InvalidValidationRule.knownRules, unorderedEquals(parserNames));
  });

  test('an unknown rule names the nearest known one, here and in the lint', () {
    String? parserSays(String dsl) {
      try {
        RuleParser.parse(dsl);
        return null;
      } on ArgumentError catch (error) {
        return '${error.message}';
      }
    }

    for (final (written, meant) in [
      ('emial', 'email'),
      ('requird', 'required'),
      ('requiredIf:a,b', 'required_if'),
      ('Required', 'required'),
      ('starts-with:a', 'starts_with'),
      ('uniqe:users', 'unique'),
      ('nulable', 'nullable'),
      ('mim:3', 'min'),
      ('date_formt:Y', 'date_format'),
    ]) {
      expect(parserSays(written), contains('did you mean "$meant"?'));
      expect(
        InvalidValidationRule.problemIn(written),
        contains('did you mean "$meant"?'),
      );
    }
    // Nothing near: no guess.
    for (final written in ['zzz', 'phone_number', 'x', '']) {
      expect(parserSays('$written:1') ?? '', isNot(contains('did you mean')));
      expect(
        InvalidValidationRule.problemIn('$written:1'),
        isNot(contains('did you mean')),
      );
    }
    // A name from outside does not make the search long.
    expect(parserSays('r' * 100000), isNot(contains('did you mean')));
  });

  test('the parser suggests from every rule it parses', () {
    expect(RuleNames.all, unorderedEquals(parserNames));
  });

  test('the lint flags the encodings EncodingRule does not check', () {
    expect(InvalidValidationRule.supportedEncodings, EncodingRule.supported);
    for (final ok in [
      'encoding:UTF-8',
      'encoding:ascii',
      'encoding:ISO-8859-1',
    ]) {
      expect(InvalidValidationRule.problemIn(ok), isNull, reason: ok);
    }
    for (final flagged in ['encoding:UTF-16', 'encoding:KLINGON']) {
      expect(
        InvalidValidationRule.problemIn(flagged),
        contains('not checked by Daravel'),
        reason: flagged,
      );
    }
  });

  test('the lint flags email modes EmailRule does not check', () {
    expect({
      ...InvalidValidationRule.emailModes,
      'spoof',
    }, EmailRule.knownModes);
    for (final ok in ['email', 'email:rfc,dns', 'email:filter_unicode']) {
      expect(InvalidValidationRule.problemIn(ok), isNull, reason: ok);
    }
    expect(
      InvalidValidationRule.problemIn('email:rfc,spoof'),
      contains('needs ICU'),
    );
    expect(
      InvalidValidationRule.problemIn('email:dsn'),
      contains('Unknown email mode "dsn"'),
    );
  });

  test('rules that need arguments parse with them and are flagged without', () {
    for (final MapEntry(key: rule, value: count)
        in InvalidValidationRule.requiredArguments.entries) {
      final args = switch (rule) {
        'regex' || 'not_regex' => '/x/',
        'encoding' => 'UTF-8',
        _ => List.filled(count, '1').join(','),
      };
      expect(
        () => RuleParser.parse('$rule:$args'),
        returnsNormally,
        reason: rule,
      );
      expect(
        InvalidValidationRule.problemIn('$rule:$args'),
        isNull,
        reason: rule,
      );
      // RuleParser accepts some of these with no list (`mimes` → no
      // extension ever matches); Laravel refuses them, and so does the lint.
      expect(InvalidValidationRule.problemIn(rule), isNotNull, reason: rule);
    }
  });

  test('the lint says nothing of quoted parameters that parse', () {
    for (final dsl in [
      'exists:users,email,name,"Doe, Jane"',
      'unique:users,email,NULL,id,name,"Doe, Jane"',
      'max:"5"',
      'digits_between:"1", "5"',
      'alpha:"ascii"',
      'uuid:"4"',
      'email:"rfc","dns"',
      'encoding:"UTF-8"',
      'required_if:status,""',
      'in:""',
    ]) {
      expect(() => RuleParser.parse(dsl), returnsNormally, reason: dsl);
      expect(InvalidValidationRule.problemIn(dsl), isNull, reason: dsl);
    }
    for (final (dsl, says) in [
      ('exists:users,email,"name,Jane"', 'column,value pairs'),
      ('max:"5,6"', 'expects a number, got "5,6"'),
      ('max:""', 'expects a number, got ""'),
    ]) {
      expect(() => RuleParser.parse(dsl), throwsA(anything), reason: dsl);
      expect(InvalidValidationRule.problemIn(dsl), contains(says), reason: dsl);
    }
    expect(
      InvalidValidationRule.problemIn('alpha:"ascii,x"'),
      contains('does not know the parameter "ascii,x"'),
    );
  });

  test('the lint reads the parameters of a rule as RuleParser does', () {
    for (final text in [
      ...['a', 'a,b', ' a , b ', '', ',', 'a,,b', 'a,', '"', 'a"b,c'],
      ...['"Doe, Jane"', 'x,"Doe, Jane",y', '"a" , "b"', ' "a, b" ,c'],
      ...['""', '"",a', 'a,""', '" a "', '"5"""', '"""a"""', '"a""b,c"'],
      ...['"a"b,c', '"a" b ,c', '"open, never closed', 'a,"b'],
      ...[r'"a\"b,c",d', r'"a\\",b', r'"a\', r'a\,b', '\t"a,b"', '"é,字"'],
    ]) {
      expect(
        [for (final parameter in ruleParameters(text)) parameter.value],
        (RuleParser.parseOne('in:$text') as InRule).values,
        reason: text,
      );
    }
  });
}
