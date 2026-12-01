import 'dart:io';

import 'package:daravel_lints/daravel_lints.dart' show InvalidValidationRule;
import 'package:test/test.dart';

import 'support/differential.dart';
import 'support/input_path_seed_cases.dart';
import 'support/rule_catalog.dart';

/// The validator behaves as its frozen copy does (`support/frozen/`, the
/// validator before it held an attribute's place in the input as a path
/// and not as a dotted string): for every generated input and set of
/// rules, the two give the same errors, in the same order and with the
/// same messages, the same `failed()` and `validated()`, show their rules
/// the same `ValidationContext`, and throw the same exception where one
/// throws. `support/differential.dart` says what is generated and what is
/// compared.
///
/// The cases are the same on every run: [_seed] and the number of the
/// chunk seed each chunk. A failure names its chunk and case, and prints
/// the case. `DARAVEL_DIFFERENTIAL_CHUNKS` and `DARAVEL_DIFFERENTIAL_SEED`
/// run more of them, or others.
void main() {
  final catalog = ruleCatalog();
  final twins = frozenCatalogTwins();
  final stats = DiffStats();
  final chunks =
      int.tryParse(Platform.environment['DARAVEL_DIFFERENTIAL_CHUNKS'] ?? '') ??
      _chunks;
  final seed =
      int.tryParse(Platform.environment['DARAVEL_DIFFERENTIAL_SEED'] ?? '') ??
      _seed;
  var chunksRun = 0;
  late RuleEnvironment environment;
  late Differential differential;

  setUpAll(() async {
    environment = await RuleEnvironment.start(rows: 4);
    differential = Differential(environment.container);
  });

  tearDownAll(() async {
    await environment.close();
    // ignore: avoid_print
    print(stats.summary());
  });

  test('every rule of the registry is generated, an object with its twin', () {
    expect(catalog.keys.toSet(), {
      ...InvalidValidationRule.knownRules,
      ...objectOnlyRules,
    });
    final objects = <String>{};
    for (final MapEntry(key: name, value: entry) in catalog.entries) {
      expect(
        catalogSpecs(name, entry, twins),
        isNotNull,
        reason:
            'The rule list of "$name" in rule_catalog.dart holds a rule '
            'object: frozenCatalogTwins() needs the same rule, built from '
            'the frozen library, at the same place of its list.',
      );
      if (entry.rules.any((rule) => rule is! String)) {
        objects.add(name);
      }
    }
    expect(twins.keys.toSet(), objects);
  });

  test('the seed cases, as they are', () async {
    final seeds = inputPathSeedCases();
    expect(seeds, hasLength(83));
    for (var i = 0; i < seeds.length; i++) {
      final c = DiffCase(
        kind: 'seed',
        data: seeds[i].data,
        rules: seedRules(seeds[i]),
        messages: seeds[i].messages,
        attributes: seeds[i].attributes,
      );
      final difference = await differential.compare(c, stats);
      if (difference != null) {
        fail('Seed case $i differs in $difference\n$c');
      }
    }
  });

  test('inputs whose attributes read back as another place', () async {
    final cases = _readBackCases();
    for (var i = 0; i < cases.length; i++) {
      final difference = await differential.compare(cases[i], stats);
      if (difference != null) {
        fail('Read-back case $i differs in $difference\n${cases[i]}');
      }
    }
  });

  for (var chunk = 0; chunk < chunks; chunk++) {
    test(
      'generated cases, chunk $chunk of $chunks ($_perChunk cases)',
      () async {
        final generator = CaseGenerator(
          seed + chunk,
          catalog: catalog,
          twins: twins,
        );
        for (var i = 0; i < _perChunk; i++) {
          if (generator.nextIsDirect) {
            final direct = generator.direct();
            stats.direct++;
            final difference = differential.compareDirect(
              data: direct.data,
              path: direct.path,
              attribute: direct.attribute,
              pattern: direct.pattern,
              attributes: direct.attributes,
              probe: direct.probe,
            );
            if (difference != null) {
              fail(
                'Seed $seed, chunk $chunk, case $i differs in $difference\n'
                'data: ${describe(direct.data, types: true)}\n'
                'path: "${direct.path}"\n'
                'attribute: "${direct.attribute}" of "${direct.pattern}"\n'
                'attributes: ${direct.attributes}\n'
                '${direct.probe}',
              );
            }
            continue;
          }
          final c = generator.next();
          final difference = await differential.compare(c, stats);
          if (difference != null) {
            fail(
              'Seed $seed, chunk $chunk, case $i differs in $difference\n$c',
            );
          }
        }
        chunksRun++;
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  // Declared last: it speaks of the cases the chunks above ran, and not
  // of a run of some of them.
  test('the cases reached what the comparison is for', () {
    if (chunksRun < chunks || chunks < _chunks) {
      markTestSkipped('needs every chunk to have run');
      return;
    }
    expect(
      stats.cases + stats.direct,
      greaterThanOrEqualTo(_chunks * _perChunk),
    );
    // Both outcomes, and the exceptions: a comparison of validations that
    // all pass, or all fail, sees half of the validator.
    expect(stats.withErrors, greaterThan(stats.cases ~/ 5));
    expect(stats.clean, greaterThan(stats.cases ~/ 10));
    expect(stats.threw, greaterThan(100));
    expect(stats.validatedSomething, greaterThan(stats.cases ~/ 5));
    expect(stats.shown, greaterThan(stats.cases ~/ 20));
    expect(stats.direct, greaterThan(_chunks * _perChunk ~/ 20));
    for (final name in catalog.keys) {
      expect(stats.byKind[name] ?? 0, greaterThan(200), reason: name);
    }
    const reached = [
      'data key with a dot',
      'data key with an asterisk',
      'data key with a dot beside the path it reads as',
      'two places with one dotted form',
      'data key empty or blank',
      'data key with a backslash',
      'data key like an index (01, -1, 1.5)',
      'typed or int-keyed container',
      'nested five or six deep',
      'list of more than ten',
      'rule key with a wildcard',
      r'rule key with \. or \*',
      'rule key with an asterisk inside a part',
      'rule key with a leading, trailing or double dot',
      'rule key with no rule',
      'rule that names another field',
      'rule exclude*',
      'rule distinct or in_array',
      'rule confirmed',
      'probe of the context',
      'forEach',
      'forEach with keys',
      'forEach that returns itself',
      'when or unless',
      'custom messages',
      'custom attribute names',
    ];
    expect(stats.byFeature.keys.toSet(), reached.toSet());
    for (final feature in reached) {
      expect(stats.byFeature[feature], greaterThan(500), reason: feature);
      expect(
        stats.failedByFeature[feature] ?? 0,
        greaterThan(50),
        reason: feature,
      );
    }
  });
}

/// Inputs in which an attribute, written out as its dotted form, is read
/// back as another place than the one it was found at: a key that is an
/// asterisk or holds one, a key that holds a dot. Each one as it is.
List<DiffCase> _readBackCases() => [
  DiffCase(
    kind: 'seed',
    data: {'a*': 'x', 'a*_confirmation': 'x'},
    rules: {
      '*': [const Dsl('confirmed')],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      'items': {
        '*': {'a': 'x'},
        'k': {'a': 5},
      },
    },
    rules: {
      'items.*': [
        const EachNested({
          'a': [
            Dsl('string'),
            Probe(paths: ['items.*.a', 'a'], keys: ['a'], implicit: true),
          ],
        }),
      ],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      'items': [
        {'a': 'x', 'b*': 'x'},
      ],
    },
    rules: {
      'items.*.a': [const Dsl('same:items.*.b*')],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      'items': {
        'a.b': {'role': 'admin'},
      },
    },
    rules: {
      'items.*.role': [const Dsl('required')],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      'a.b': 'x',
      'a': {'b': 'y', 'c': 'z'},
    },
    rules: {
      '*': [const Dsl('exclude_if:a.c,z')],
      'a.c': [const Dsl('string')],
    },
  ),
];

/// The seed of the committed cases.
const int _seed = 20261201;

/// The chunks and the cases of each: 300 000 generated cases.
const int _chunks = 30;
const int _perChunk = 10000;
