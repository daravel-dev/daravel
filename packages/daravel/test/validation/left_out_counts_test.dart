import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `distinct` and `in_array` count the values of the input once for a run and
/// take off what an exclude rule leaves out afterwards. They have to answer as
/// if they read what is left again for every attribute, which the same rules
/// do when they are given nothing to keep ([ValidationContext.memo]).
///
/// `DARAVEL_LEFT_OUT_CASES` runs more cases than the usual, and
/// `DARAVEL_LEFT_OUT_FIRST` starts at another one.
void main() {
  int setting(String name, int otherwise) =>
      int.parse(Platform.environment[name] ?? '$otherwise');
  final first = setting('DARAVEL_LEFT_OUT_FIRST', 0);
  final cases = setting('DARAVEL_LEFT_OUT_CASES', 6000);

  test('distinct and in_array answer as if they read again what the exclude '
      'rules left', () async {
    // The checks that ran on an input with something left out, and those of
    // them that failed.
    var ran = 0;
    var failed = 0;
    for (var seed = first; seed < first + cases; seed++) {
      final afresh = await _outcome(_caseOf(seed, _Afresh.new));
      final kept = await _outcome(
        _caseOf(
          seed,
          (rule) => _Noted(rule, (context, failure) {
            if (!identical(context.data, _given)) {
              ran++;
              failed += failure == null ? 0 : 1;
            }
          }),
        ),
      );
      if (kept != afresh) {
        final (:data, :rules) = _caseOf(seed, (rule) => rule);
        fail(
          'Case $seed\n${jsonEncode(data)}\n'
          '${rules.map((key, list) => MapEntry(key, [for (final rule in list as List) _written[rule] ?? rule]))}\n'
          'read again: $afresh\nkept:       $kept',
        );
      }
    }
    expect(ran, greaterThan(cases ~/ 2));
    expect(failed, greaterThan(cases ~/ 20));
  });

  // The values are read anew once something is left out for the first time.
  // Only what is left out after that is followed, so each of these two runs
  // with an exclusion before the values are read, and without.
  for (final (first, moment) in [(true, 'after'), (false, 'before')]) {
    test('a map that an exclude rule has emptied counts as an empty one from '
        'then on, emptied $moment the values are read', () async {
      final validator = Validator(
        {
          'gone': 1,
          'items': [
            {'a': 1},
          ],
          'before': <Object?>[],
          'after': <Object?>[],
        },
        {
          if (first) 'gone': 'exclude',
          'before': 'in_array:items.*',
          'items.*.a': 'exclude',
          'after': 'in_array:items.*',
        },
      );
      expect((await validator.run()).keys, ['before']);
    });

    test('a map that an exclude rule has emptied is a duplicate of another '
        'one and not of itself, emptied $moment the values are read', () async {
      Future<Iterable<String>> failing(List<Map<String, int>> items) async =>
          (await Validator(
            {
              'gone': 1,
              'others': ['x', 'y'],
              'items': items,
            },
            {
              'gone': 'exclude',
              // `others` has its `distinct` here, before the maps are empty.
              if (first) 'others.*': 'required',
              'items.*.a': 'exclude',
              '*.*': 'distinct',
            },
          ).run()).keys;

      expect(
        await failing([
          {'a': 1},
        ]),
        isEmpty,
      );
      expect(
        await failing([
          {'a': 1},
          {'a': 2},
        ]),
        ['items.0', 'items.1'],
      );
    });
  }

  test('a validation that runs in the middle of another one leaves the count '
      'of that one alone', () async {
    Future<Iterable<String>> failing(
      List<String> items,
      Future<void> Function() meanwhile,
    ) async => (await Validator(
      {'items': items},
      {
        'items.*': [Rules.distinct(), _Meanwhile(meanwhile), 'exclude'],
      },
    ).run()).keys;

    final others = <String>[];
    expect(
      await failing(['x', 'a', 'b', 'b'], () async {
        others.addAll(await failing(['b', 'b'], () async {}));
      }),
      ['items.2'],
    );
    expect(others, List.filled(4, 'items.0'));
  });

  test('a rule that keeps what it read under the input, as the memo is '
      'described, reads again what each exclusion leaves', () async {
    final sums = <Object?>[];
    await Validator(
      {
        'items': [1, 2, 4],
      },
      {
        'items.*': [
          _Noted(Rules.distinct(), (context, _) {
            final ValidationContext(:data, :memo) = context;
            sums.add(
              memo!.putIfAbsent(
                ('sum', data),
                () => (data['items']! as List<Object?>)
                    .whereType<int>()
                    .fold<int>(0, (sum, item) => sum + item),
              ),
            );
          }),
          'exclude',
        ],
      },
    ).run();
    expect(sums, [7, 6, 4]);
  });

  test(
    'the memo of a run has as many entries however much is left out',
    () async {
      Future<int> entries(int rows) async {
        var kept = 0;
        await Validator(
          {
            'items': [
              for (var i = 0; i < rows; i++) {'a': i, 'b': i % 2},
            ],
          },
          {
            'items.*.a': [
              'exclude_if:items.*.b,1',
              'in_array:items.*.a',
              _Noted(
                Rules.distinct(),
                (context, _) => kept = context.memo!.length,
              ),
            ],
          },
        ).run();
        return kept;
      }

      expect(await entries(100), await entries(10));
    },
  );

  test('a rule that asks about a place that was left out gets the answer of '
      'what is left', () async {
    final answers = <String?>[];
    final asks = _Noted(Rules.distinct(), (context, _) {
      final gone = ValidationContext(
        attribute: 'items.1',
        pattern: 'items.*',
        value: 2,
        present: true,
        data: context.data,
        memo: context.memo,
      );
      answers.add(const DistinctRule().passes(gone));
    });
    await Validator(
      {
        'items': [1, 2, 3, 2],
        'last': 1,
      },
      {
        'items.0': 'exclude',
        'items.3': [asks],
        'items.1': 'exclude',
        'last': [asks],
      },
    ).run();
    expect(answers, ['distinct', 'distinct']);
  });

  test('a rule that asks distinct about another input, with the memo of the '
      'run, gets the answer for that input', () async {
    final answers = <String?>[];
    final validator = Validator(
      {
        'items': [1, 1, 2],
      },
      {
        'items.0': 'exclude',
        'items.*': [
          Rules.distinct(),
          _Noted(const DistinctRule(), (context, _) {
            final other = ValidationContext(
              attribute: 'items.0',
              pattern: 'items.*',
              value: 7,
              present: true,
              data: const {
                'items': [7, 7],
              },
              memo: context.memo,
            );
            answers.add(const DistinctRule().passes(other));
          }),
        ],
      },
    );
    expect(await validator.run(), isEmpty);
    expect(answers, ['distinct', 'distinct']);
  });
}

typedef _Case = ({Map<String, Object?> data, Map<String, Object> rules});

/// The input of the case that runs.
Map<String, Object?>? _given;

Future<String> _outcome(_Case generated) async {
  final (:data, :rules) = generated;
  _given = data;
  final validator = Validator(data, rules);
  final errors = await validator.run();
  return jsonEncode([
    errors,
    validator.failed(),
    validator.validated().toMap(),
  ]);
}

/// The checks as they are written in the rules, for the text of a failure.
final Map<Object?, String> _written = Map.identity();

/// The case of [seed], with each `distinct` and `in_array` as [as] gives it.
/// The same for every [as].
_Case _caseOf(int seed, Rule Function(Rule rule) as) {
  final random = Random(seed);
  T pick<T>(List<T> from) => from[random.nextInt(from.length)];
  bool once(int in_) => random.nextInt(in_) == 0;

  // A few of them in each case, so that they meet: equal, equal in PHP only,
  // and equal in another case only.
  final scalars = [
    null, true, false, 0, 1, 1.0, 2, '0', '1', '01', '1.0', //
    'a', 'A', 'a\n', 'ss', 'ß', '', ' ', //
    const <Object?>[], const <String, Object?>{},
  ]..shuffle(random);
  scalars.length = 2 + random.nextInt(4);
  Object? value(int depth) => switch (depth == 0 ? 0 : random.nextInt(6)) {
    0 || 1 || 2 => pick(scalars),
    3 || 4 => {
      for (final key in const ['a', 'b', 'x.y', '0'])
        if (!once(3)) key: value(depth - 1),
    },
    _ => [for (var i = random.nextInt(4); i > 0; i--) value(depth - 1)],
  };
  // With `a` alone in most of its rows, a map is often empty once an exclude
  // rule had its field.
  final bare = once(3);
  Map<Object?, Object?> row() {
    final fields = {
      for (final key in const ['a', 'b', 'x.y'])
        if (bare && key != 'a' ? once(6) : !once(4))
          key: value(once(4) ? 2 : 0),
    };
    // Nothing is left out of a map without a key type, which is not JSON's.
    return once(12) ? <Object?, Object?>{...fields} : fields;
  }

  final data = {
    'items': once(3)
        ? {for (var i = random.nextInt(5); i > 0; i--) 'k$i': row()}
        : [for (var i = random.nextInt(6); i > 0; i--) row()],
    if (!once(3)) 'others': value(3),
    if (!once(3)) 'a': pick(scalars),
  };

  String exclusion() => pick(const [
    'exclude',
    'exclude_if:items.*.b,1',
    'exclude_if:items.*.a,a',
    'exclude_unless:items.*.b,1',
    'exclude_with:items.*.b',
    'exclude_without:items.*.a',
  ]);
  Rule check() {
    final written = pick(const [
      'distinct',
      'distinct:strict',
      'distinct:ignore_case',
      'in_array:items.*.a',
      'in_array:items.*',
      'in_array:items.*',
      'in_array:others.*',
      'in_array:*',
    ]);
    final rule = as(RuleParser.parse(written).single);
    _written[rule] = written;
    return rule;
  }

  // What is counted for one attribute is asked again for the next when both
  // have the same check: in half of the cases all of them do.
  final same = once(2) ? check() : null;

  final patterns = [
    'items.*.a', 'items.*.a', 'items.*.b', 'items.*', 'items.*.*', //
    'items.*.a.*', r'items.*.x\.y', 'items.0', 'items.1.b', 'items',
    'others.*', 'others.*.a', 'others', '*', '*.*', 'a',
  ]..shuffle(random);
  return (
    data: data,
    rules: {
      for (final pattern in patterns.take(2 + random.nextInt(4)))
        pattern: [
          if (!once(3)) exclusion(),
          if (!once(4)) same ?? check(),
          if (once(4)) exclusion(),
          if (once(4)) check(),
        ],
    },
  );
}

/// A rule that waits for something else, as `exists` does for the database.
final class _Meanwhile extends Rule {
  const _Meanwhile(this._work);

  final Future<void> Function() _work;

  @override
  String get name => 'meanwhile';

  @override
  Future<String?> passes(ValidationContext context) async {
    await _work();
    return null;
  }
}

/// [_rule] without anything to keep from one attribute to the next.
final class _Afresh extends Rule {
  const _Afresh(this._rule);

  final Rule _rule;

  @override
  String get name => _rule.name;

  @override
  Map<String, Object?> parametersFor(ValidationContext context) =>
      _rule.parametersFor(context);

  @override
  FutureOr<String?> passes(ValidationContext context) => _rule.passes(
    ValidationContext.at(
      path: context.inputPath,
      rulePattern: context.rulePattern,
      value: context.value,
      present: context.present,
      data: context.data,
      container: context.container,
      locale: context.locale,
      numeric: context.numeric,
      booleanFields: context.booleanFields,
      attributeNames: context.attributeNames,
      isArray: context.isArray,
    ),
  );
}

/// [_rule] as it is; [_note] is told each of its answers.
final class _Noted extends Rule {
  const _Noted(this._rule, this._note);

  final Rule _rule;
  final void Function(ValidationContext context, String? failure) _note;

  @override
  String get name => _rule.name;

  @override
  Map<String, Object?> parametersFor(ValidationContext context) =>
      _rule.parametersFor(context);

  @override
  FutureOr<String?> passes(ValidationContext context) {
    final failure = _rule.passes(context) as String?;
    _note(context, failure);
    return failure;
  }
}
