import 'dart:io';

import 'package:daravel/daravel.dart' show Validator;
import 'package:daravel_lints/daravel_lints.dart' show InvalidValidationRule;
import 'package:test/test.dart';

import 'support/differential.dart';
import 'support/frozen/frozen.dart' as frozen;
import 'support/input_path_seed_cases.dart';
import 'support/rule_catalog.dart';

/// The validator behaves as its frozen copy does (`support/frozen/`, the
/// validator before it held an attribute's place in the input as a path
/// and not as a dotted string): for every generated input and set of
/// rules, the two give the same errors, in the same order and with the
/// same messages, the same `failed()`, `validated()` and
/// `ValidatedData.get`/`has`, do the same on a second run, show their
/// rules and hooks the same, and throw the same exception where one
/// throws. `support/differential.dart` says what is generated and what is
/// compared. A key of the input that the frozen copy reads otherwise
/// than the validator does since #832 (a dotted key a wildcard meets, and
/// the few others `plainKeys` names) is compared with its dots and
/// asterisks replaced; every other key, one with a dot or an asterisk
/// included, is compared as it is.
///
/// The cases are the same on every run: [_seed] and the number of the
/// chunk seed each chunk. A failure names its seed, chunk and case, and prints
/// the case. `DARAVEL_DIFFERENTIAL_CHUNKS` (how many chunks),
/// `DARAVEL_DIFFERENTIAL_FIRST` (the first one) and `RENDAM_SEED`, or
/// `DARAVEL_DIFFERENTIAL_SEED`, run more of them, or others; the seed is
/// printed.
void main() {
  // The catalogue less the rules added after the freeze, which the frozen
  // copy refuses as unknown (in the order the catalogue has without them,
  // so the generated cases stay those of before).
  final catalog = {
    for (final MapEntry(:key, :value) in ruleCatalog().entries)
      if (!_afterTheFreeze.contains(key)) key: value,
  };
  final twins = frozenCatalogTwins();
  final stats = DiffStats();
  int setting(String name, int otherwise) =>
      int.tryParse(Platform.environment[name] ?? '') ?? otherwise;
  final chunks = setting('DARAVEL_DIFFERENTIAL_CHUNKS', _chunks);
  final first = setting('DARAVEL_DIFFERENTIAL_FIRST', 0);
  final seed = setting(
    'RENDAM_SEED',
    setting('DARAVEL_DIFFERENTIAL_SEED', _seed),
  );
  var chunksRun = 0;
  late RuleEnvironment environment;
  late Differential differential;

  setUpAll(() async {
    // ignore: avoid_print
    print('RENDAM_SEED=$seed, chunks $first to ${first + chunks - 1}');
    // What `validated()` gave before 1.32, as the frozen copy does.
    Validator.includeUnvalidatedArrayKeys();
    environment = await RuleEnvironment.start(rows: 4);
    differential = Differential(environment.container);
  });

  tearDownAll(() async {
    Validator.excludeUnvalidatedArrayKeys();
    await environment.close();
    // ignore: avoid_print
    print(stats.summary());
  });

  // [c] as it is, and compared deep with a probe at the end of every rule
  // list, once implicit and once not.
  Future<String?> compareEach(DiffCase c) async {
    for (final variant in [
      c,
      c.probedEverywhere(implicit: true),
      c.probedEverywhere(implicit: false),
    ]) {
      final difference = await differential.compare(variant, stats);
      if (difference != null) {
        return '$difference\n$variant';
      }
    }
    return null;
  }

  test('every rule of the registry is generated, an object with its twin', () {
    expect(
      catalog.keys.toSet(),
      {
        ...InvalidValidationRule.knownRules,
        ...objectOnlyRules,
      }.difference(_afterTheFreeze),
    );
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

  test('the rules left out are the ones the frozen copy does not know', () {
    for (final name in _afterTheFreeze) {
      expect(InvalidValidationRule.knownRules, contains(name));
      expect(
        () => frozen.RuleParser.parseOne('$name:1'),
        throwsArgumentError,
        reason: '$name is in the frozen copy: drop it from _afterTheFreeze',
      );
    }
  });

  group('plainKeys renames only the keys the frozen copy reads otherwise', () {
    Map<String, Object?> plain(
      Map<String, Object?> data,
      Map<String, List<RuleSpec>> rules,
    ) => plainKeys(data, rules).data;

    test('a dotted key a wildcard meets, and no other', () {
      final data = {
        'items': {
          'a.b': {'c.d': 1},
        },
        'x.y': 2,
      };
      expect(
        plain(data, {
          'items.*.c': [const Dsl('string')],
        }),
        {
          'items': {
            'a\u00b7b': {'c.d': 1},
          },
          'x.y': 2,
        },
      );
      expect(
        plain(data, {
          'items.a': [const Dsl('string')],
        }),
        same(data),
      );
    });

    test('a dotted key a pattern below forEachNested meets', () {
      expect(
        plain(
          {
            'items': [
              {
                'm': {'a.b': 1},
              },
            ],
          },
          {
            'items.*': [
              const EachNested({
                'm.*': [Dsl('string')],
              }),
            ],
          },
        ),
        {
          'items': [
            {
              'm': {'a\u00b7b': 1},
            },
          ],
        },
      );
    });

    test('a key with an asterisk is kept unless confirmed reads it', () {
      final data = {
        'items': [
          {'a': 'x', 'b*': 'x'},
        ],
        'password': 'p',
        'password_confirmation': 'p',
      };
      final rules = {
        'items.*.a': [const Dsl('same:items.*.b*')],
      };
      final (data: out, :renamed, :kept) = plainKeys(data, rules);
      expect(out, same(data));
      expect((renamed, kept), (0, 1));
      // `confirmed` reads `items.0.a_confirmation` and `password_confirmation`
      // in both copies: `b*` is on neither path.
      expect(
        plain(data, {
          ...rules,
          'items.*.a': [const Dsl('required|confirmed')],
          'password': [const Dsl('confirmed')],
        }),
        same(data),
      );
      // `x.b*` has no wildcard: both copies read `x.b*_confirmation`.
      final literal = {
        'x': {'b*': 'v', 'b*_confirmation': 'v'},
      };
      expect(
        plain(literal, {
          'x.b*': [const Dsl('confirmed')],
        }),
        same(literal),
      );
      // `items.x*` reads `items.x*_confirmation` today; the frozen copy
      // put the key `x*` in place of the asterisk (`items.xx*_confirmation`)
      // and misses. `x*_confirmation` misses its own in both, and stays.
      expect(
        plain(
          {
            'items': {'x*': 'v', 'x*_confirmation': 'v'},
            'other': {'y*': 'v', 'y*_confirmation': 'v'},
          },
          {
            'items.*': [const Dsl('confirmed')],
          },
        ),
        {
          'items': {'x∗': 'v', 'x*_confirmation': 'v'},
          'other': {'y*': 'v', 'y*_confirmation': 'v'},
        },
      );
    });

    test('confirmed: only the key whose asterisk moves the lookup', () {
      // The frozen copy resolves `*.b*_confirmation` to
      // `*.bb*_confirmation`: the asterisk of `b*` takes the key `b*`.
      // Renaming `b*` alone makes both read `*` / `b∗_confirmation`; the
      // key `*` gives its own key back, and stays.
      expect(
        plain(
          {
            '*': {'b*': 'x', 'b*_confirmation': 'x'},
          },
          {
            '*.*': [const Dsl('confirmed')],
          },
        ),
        {
          '*': {'b∗': 'x', 'b*_confirmation': 'x'},
        },
      );
      // Both copies miss their `_confirmation` (`items.0.b*_confirmation`,
      // `items.0.b0_confirmation`): the rule fails alike, `b*` stays.
      final miss = {
        'items': [
          {'a': 'x', 'b*': 'x'},
        ],
      };
      expect(
        plain(miss, {
          'items.*.b*': [const Dsl('confirmed')],
          'items.*.a': [const Dsl('same:items.*.b*')],
        }),
        same(miss),
      );
    });

    test('confirmed on a key the input does not hold renames nothing', () {
      // `*.b*` writes the key `b*`, which `k` does not hold: the frozen
      // copy finds `k.bk_confirmation` and today's validator misses
      // `k.b*_confirmation`, but the rule does not run on an absent
      // attribute, and there is no key to rename.
      final data = {
        'k': {'bk_confirmation': 'v'},
      };
      expect(
        plain(data, {
          '*.b*': [const Dsl('confirmed')],
        }),
        same(data),
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a rule in the arm of when or unless that does not run', () {
      final data = {
        'items': {
          '*': {'a': 1},
        },
      };
      Map<String, List<RuleSpec>> rules({
        required bool constant,
        String? inputKey,
      }) => {
        'items.*': [
          Conditional(
            unless: false,
            constant: constant,
            inputKey: inputKey,
            rules: const [
              EachNested({
                'a': [Dsl('integer')],
              }),
            ],
            otherwise: const [Dsl('array')],
          ),
        ],
      };
      expect(plain(data, rules(constant: false)), same(data));
      expect(
        plain(data, rules(constant: true, inputKey: 'absent')),
        same(data),
      );
      final renamed = {
        'items': {
          '∗': {'a': 1},
        },
      };
      expect(plain(data, rules(constant: true)), renamed);
      expect(plain(data, rules(constant: false, inputKey: 'items')), renamed);
    });

    test('confirmed or distinct where the validator skips it', () {
      // Blank: `confirmed` does not run on `items.x*`.
      final blank = {
        'items': {'x*': ' ', 'xx*_confirmation': 'v'},
      };
      expect(
        plain(blank, {
          'items.*': const [Dsl('confirmed')],
        }),
        same(blank),
      );
      // Null under `nullable`: `distinct` does not run on `x.a.p`.
      final empty = {
        'x': {
          'a': {'p': null},
          'a.b': 1,
        },
      };
      expect(
        plain(empty, {
          'x.a.*': const [Dsl('nullable|distinct')],
        }),
        same(empty),
      );
      expect(
        plain(empty, {
          'x.a.*': const [Dsl('distinct')],
        }),
        {
          'x': {
            'a': {'p': null},
            'a·b': 1,
          },
        },
      );
    });

    group('nullable counts only in the rule list that holds it:', () {
      final data = {
        'x': {
          'a': {'p': null},
          'a.b': null,
        },
      };
      final renamed = {
        'x': {
          'a': {'p': null},
          'a·b': null,
        },
      };
      test('a rule key and a forEachNested key that give one pattern', () {
        expect(
          plain(data, {
            'x.a.*': const [Dsl('nullable')],
            'x.a': const [
              EachNested({
                '*': [Dsl('distinct')],
              }),
            ],
          }),
          renamed,
        );
      });
      test('two levels of forEachNested under one rule key', () {
        expect(
          plain(data, {
            'x.a': const [
              EachNested({
                '*': [Dsl('nullable')],
              }),
              Each([
                EachNested({
                  '*': [Dsl('distinct')],
                }),
              ]),
            ],
          }),
          renamed,
        );
      });
      test('confirmed', () {
        expect(
          plain(
            {
              'items': {
                'x*': {'a': null, 'a_confirmation': 'v'},
              },
            },
            {
              'items.*.a': const [Dsl('nullable')],
              'items.*': const [
                EachNested({
                  'a': [Dsl('confirmed')],
                }),
              ],
            },
          ),
          {
            'items': {
              'x∗': {'a': null, 'a_confirmation': 'v'},
            },
          },
        );
      });
    });

    test('distinct over a key that is not a String', () {
      // `1.5` holds a dot as text but cannot be renamed.
      final data = {
        'x': <Object?, Object?>{1.5: 1, 'p': 2},
      };
      expect(
        plain(data, {
          'x.*': const [Dsl('distinct')],
        }),
        same(data),
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a rule in an arm that a rename turns off', () {
      // `*` renames the root key `a.b`; the data compared then has no
      // `a.b`, so the arm that re-expands `*` under `items` does not run
      // and that `*` stays.
      final data = {
        'a.b': 1,
        'items': {
          '*': {'a': 1},
        },
      };
      final rules = <String, List<RuleSpec>>{
        '*': const [Dsl('integer')],
        'items.*': const [
          Conditional(
            unless: false,
            constant: false,
            inputKey: 'a.b',
            rules: [
              EachNested({
                'a': [Dsl('integer')],
              }),
            ],
            otherwise: [Dsl('array')],
          ),
        ],
      };
      expect(plain(data, rules), {
        'a·b': 1,
        'items': {
          '*': {'a': 1},
        },
      });
    });

    test('an arm choice that a rename keeps turning over', () {
      // With `a*` there, `confirmed` runs and `a*` must be renamed; with it
      // renamed, the arm is off and nothing needs it. That choice comes
      // back, so the rounds go on from the last result (here the input
      // itself), choosing the arms on each round's data, and the rename
      // stays.
      final data = {'a*': 'v', 'a*_confirmation': 'v'};
      final rules = <String, List<RuleSpec>>{
        '*': const [
          Conditional(
            unless: false,
            constant: false,
            inputKey: 'a*',
            rules: [Dsl('confirmed')],
            otherwise: [Dsl('string')],
          ),
        ],
      };
      expect(plain(data, rules), {'a∗': 'v', 'a*_confirmation': 'v'});
    });

    test('a rule that runs only once an earlier rename is made', () {
      // `*` renames the root key `a.b`; with it gone, the unless arm that
      // re-expands `*` under `items` runs, so a second round renames it.
      final data = {
        'a.b': 1,
        'items': {
          '*': {'a': 1},
        },
      };
      final rules = <String, List<RuleSpec>>{
        '*': const [Dsl('integer')],
        'items.*': const [
          Conditional(
            unless: true,
            constant: false,
            inputKey: 'a.b',
            rules: [
              EachNested({
                'a': [Dsl('integer')],
              }),
            ],
            otherwise: [Dsl('array')],
          ),
        ],
      };
      expect(plain(data, rules), {
        'a·b': 1,
        'items': {
          '∗': {'a': 1},
        },
      });
    });

    test('a key `*` that its own forEachNested re-expands', () {
      final data = {
        'items': {
          '*': {'a': 1},
        },
        'bag': {
          'k': {'z': 1},
        },
      };
      expect(
        plain(data, {
          'items.*': [const Dsl('array')],
        }),
        same(data),
      );
      // A forEachNested of another attribute re-expands `bag.k.z` only.
      expect(
        plain(data, {
          'items.*': [const Dsl('array')],
          'bag.*': [
            const EachNested({
              'z': [Dsl('integer')],
            }),
          ],
        }),
        same(data),
      );
      expect(
        plain(data, {
          'items.*': [
            const EachNested({
              'a': [Dsl('integer')],
            }),
          ],
        }),
        {
          'items': {
            '∗': {'a': 1},
          },
          'bag': {
            'k': {'z': 1},
          },
        },
      );
    });

    test('a dotted key whose leaf text a distinct pattern matches', () {
      final data = {
        'x': {
          'a.b': 1,
          'a': {'p': 1},
        },
        'y': {
          'z': {'a.b': 1},
        },
        'meta': {'a.b': 1},
      };
      // `x.a.*` runs on `x.a.p`; the frozen copy reads `x.a.b` among its
      // values too. `y.z.a.b` and `meta.a.b` it does not, in either copy.
      expect(
        plain(data, {
          'x.a.*': [const Dsl('distinct')],
          'meta': [const Dsl('required_array_keys:a.b')],
        }),
        {
          'x': {
            'a·b': 1,
            'a': {'p': 1},
          },
          'y': {
            'z': {'a.b': 1},
          },
          'meta': {'a.b': 1},
        },
      );
      expect(
        plain(data, {
          'x.a': [const Dsl('string')],
        }),
        same(data),
      );
      // `x.a.*` meets no attribute here, so `distinct` does not run.
      final idle = {
        'x': {'a.b': 1},
      };
      expect(
        plain(idle, {
          'x.a.*': [const Dsl('distinct')],
          'x': [const Dsl('required_array_keys:a.b')],
        }),
        same(idle),
      );
    });

    test('a map that holds itself is copied as a cycle', () {
      final map = <String, Object?>{'a.b': 'x'};
      map['self'] = map;
      // `root.self.a.b` is met by the wildcards of `root.*.*`: renamed in
      // the copy, which holds itself where the map did.
      final out = plain(
        {'root': map},
        {
          'root.*.*': [const Dsl('string')],
        },
      );
      final copy = out['root']! as Map<String, Object?>;
      expect(copy, isNot(same(map)));
      expect(copy.keys, ['a·b', 'self']);
      expect(copy['self'], same(copy));
      expect(map.keys, ['a.b', 'self']);
    });
  });

  test('the seed cases', () async {
    final seeds = inputPathSeedCases();
    expect(seeds, hasLength(83));
    for (var i = 0; i < seeds.length; i++) {
      final difference = await compareEach(
        DiffCase(
          kind: 'seed',
          data: seeds[i].data,
          rules: seedRules(seeds[i]),
          messages: seeds[i].messages,
          attributes: seeds[i].attributes,
        ),
      );
      if (difference != null) {
        fail('Seed case $i differs in $difference');
      }
    }
  });

  test('inputs whose attributes read back as another place', () async {
    final cases = _readBackCases();
    for (var i = 0; i < cases.length; i++) {
      final difference = await compareEach(cases[i]);
      if (difference != null) {
        fail('Read-back case $i differs in $difference');
      }
    }
  });

  for (var chunk = first; chunk < first + chunks; chunk++) {
    test('generated cases, chunk $chunk ($_perChunk cases)', () async {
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
            stats: stats,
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
          fail('Seed $seed, chunk $chunk, case $i differs in $difference\n$c');
        }
      }
      chunksRun++;
    }, timeout: const Timeout(Duration(minutes: 5)));
  }

  // Declared last: it speaks of the cases the chunks above ran, and not
  // of a run of some of them. Each floor is a share of the generated
  // cases, so it holds for any number of chunks: at the committed twelve
  // (120 000 cases) a rule of the catalogue is drawn about 230 times and
  // has to be drawn more than 80 (`run ~/ 1500`).
  test('the cases reached what the comparison is for', () {
    if (chunksRun < chunks) {
      markTestSkipped('needs every chunk to have run');
      return;
    }
    final run = chunks * _perChunk;
    expect(stats.cases + stats.direct, greaterThanOrEqualTo(run));
    // Both outcomes, and the exceptions: a comparison of validations that
    // all pass, or all fail, sees half of the validator.
    expect(stats.withErrors, greaterThan(stats.cases ~/ 5));
    expect(stats.clean, greaterThan(stats.cases ~/ 10));
    expect(stats.threw, greaterThan(run ~/ 3000));
    expect(stats.validatedSomething, greaterThan(stats.cases ~/ 5));
    expect(stats.shown, greaterThan(stats.cases ~/ 5));
    expect(stats.direct, greaterThan(run ~/ 20));
    // Keys with a dot or an asterisk that both copies read as they are
    // ([plainKeys] renames only those the frozen copy reads otherwise).
    expect(stats.keptKeys, greaterThan(run ~/ 2));
    expect(stats.renamedKeys, greaterThan(run ~/ 20));
    for (final name in catalog.keys) {
      expect(stats.byKind[name] ?? 0, greaterThan(run ~/ 1500), reason: name);
    }
    // The data keys with a dot or an asterisk are generated; those the
    // frozen copy reads otherwise are renamed first, the others compared
    // as they are ([Differential.compare], `plainKeys`).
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
      'rule unique or exists without a column',
      'confirmed on a key holding an asterisk',
      'probe of the context',
      'deep, a probe in every rule list',
      'forEach',
      'forEach with keys',
      'forEach that returns itself',
      'when or unless',
      'custom messages',
      'custom attribute names',
    ];
    expect(stats.byFeature.keys.toSet(), reached.toSet());
    for (final feature in reached) {
      expect(
        stats.byFeature[feature],
        greaterThan(run ~/ 600),
        reason: feature,
      );
      expect(
        stats.failedByFeature[feature] ?? 0,
        greaterThan(run ~/ 6000),
        reason: feature,
      );
    }
  });
}

/// Inputs in which an attribute, written out as its dotted form, was read
/// back as another place than the one it was found at: a key that is an
/// asterisk or holds one, a key that holds a dot. [Differential.compare]
/// renames such a key only where the frozen copy reads it otherwise since
/// #832 (`plainKeys`; `wildcard_dotted_keys_test.dart` tests those keys),
/// so `same:items.*.b*` reads the key `b*` as it is in both copies. Some
/// name no column for `unique` and `exists`, which then read the last part
/// of the rule key, a wildcard.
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
      'items': {'a*': 'x', 'a*_confirmation': 'x', 'b': 'y'},
    },
    rules: {
      'items.*': [const Dsl('confirmed')],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      '01': {'00': 'x', 'code': 'row1'},
    },
    rules: {
      '01.*': [const Dsl('unique:$rulesTable')],
    },
  ),
  DiffCase(
    kind: 'seed',
    data: {
      'items': [
        {'code': 'row1'},
      ],
    },
    rules: {
      'items.*.*': [const Dsl('exists:$rulesTable')],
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

/// The chunks and the cases of each: 120 000 generated cases. Chunks 12
/// to 29 of the same seed were run once besides (see the commit that set
/// this number).
const int _chunks = 12;
const int _perChunk = 10000;

/// Rules added to the registry after the frozen copy was taken: a leaf
/// rule on one value, which reads its place in the input as every other
/// rule does.
const Set<String> _afterTheFreeze = {'max_bytes'};
