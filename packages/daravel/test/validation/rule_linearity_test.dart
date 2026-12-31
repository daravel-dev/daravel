import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_lints/daravel_lints.dart' show InvalidValidationRule;
import 'package:test/test.dart';

import '../support/growth.dart';
import 'support/counting.dart';
import 'support/rule_catalog.dart';

/// The work of validating grows in proportion to the input, for every rule
/// of the registry: measured here by counting, on the input itself, with
/// nothing added to the validator or to a rule.
///
/// Each rule of `support/rule_catalog.dart` runs under `items.*.v` on
/// [_items] items and on [_factor] times as many, and two things are
/// compared between the two runs (`Validator.run()` and `validated()`
/// together):
///
/// - **reads**: every read of a map or list of the input
///   (`support/counting.dart` says what a read is). Linear work reads
///   [_factor] times as much; work that looks at every item once for each
///   item reads [_factor] squared times as much. The total over all the
///   attributes is what counts, so a rule that reads the other items
///   (`distinct`, `in_array`) is held to the same bound;
/// - **output**: `validated()` never holds more values than the input.
///
/// The variants ([_Variant]): the items as a list and as a map, and a map
/// with one key that holds a dot and one that is an asterisk.
///
/// The length of a value is the second dimension: a list or a map as the
/// value is counted like the items; a string cannot be wrapped, so it is
/// timed ([_timeGrowth]), as a ratio between two lengths.
///
/// A rule measured over the bound has to be listed in [_overTheBound] with
/// its reason, and the cells measured over it must be exactly the listed
/// ones: none gets there unseen, and one that is back within the bound
/// comes off the list.
///
/// What this does not see: time spent without reading the input, memory,
/// and reads of anything that is not the wrapped input itself
/// (`support/counting.dart`).
void main() {
  final registry = {...InvalidValidationRule.knownRules, ...objectOnlyRules};
  final catalog = ruleCatalog();
  final listed = _overTheBound(catalog.keys);
  final report = _Report();
  late RuleEnvironment environment;

  setUpAll(() async {
    environment = await RuleEnvironment.start(rows: _items * _factor);
  });

  tearDownAll(() async {
    await environment.close();
    // ignore: avoid_print
    print(report.summary(listed));
  });

  // A rule of the registry that is not measured, and why. It must stay
  // empty: a rule that needs something (a database, a file, a resolver, the
  // signed-in user) gets it from [RuleEnvironment]. One that cannot get it
  // goes into [_cannotRun], by hand and with its reason.
  final skipped = <String, String>{};
  for (final name in registry.difference(_cannotRun.keys.toSet())) {
    final entry = catalog[name];
    final unmet = entry?.needs.difference(RuleEnvironment.provides);
    if (entry == null) {
      skipped[name] = 'no entry in the catalogue';
    } else if (unmet!.isNotEmpty) {
      skipped[name] = 'needs $unmet';
    }
  }

  group('the counters', () {
    test('count a read at any depth, and neither a size nor a write', () {
      final counter = ReadCounter();
      final data =
          counter.wrap({
                'a': [
                  {'b': 1},
                  {'b': 2},
                ],
                'c': 'text',
              })!
              as Map<String, Object?>;
      expect(counter.reads, 0, reason: 'wrapping reads nothing');
      final list = data['a']! as List<Object?>;
      final item = list[1]! as Map<String, Object?>;
      expect(item['b'], 2);
      expect(counter.reads, 3, reason: 'one for each level');
      expect(item.containsKey('b'), isTrue);
      expect(counter.reads, 4);

      expect(
        [data.length, data.isEmpty, data.isNotEmpty, list.length, list.isEmpty],
        [2, false, true, 2, false],
      );
      item['b'] = 3;
      list[0] = null;
      expect(counter.reads, 4, reason: 'sizes and writes cost nothing');

      data.keys.toList();
      expect(counter.reads, 6, reason: 'each key yielded');
      data.entries.toList();
      expect(counter.reads, 10, reason: 'an entry is its key and its value');
      for (final _ in list) {}
      expect(counter.reads, 12, reason: 'each element looked at');

      expect(counter.untracked(() => item['b']), 3);
      expect(counter.reads, 12, reason: 'the test looks without counting');
    });

    test('are the maps and lists the validator tests for', () {
      final plain = <String, Object?>{
        'a': [
          1,
          {'b': 'x'},
        ],
        'c': <String, String>{'d': 'e'},
      };
      final data = ReadCounter().wrap(plain);
      expect(data, isA<Map<String, Object?>>());
      expect(data, plain);
      final nested = (data! as Map<String, Object?>)['a'];
      expect(nested, isA<List<Object?>>());
      expect((nested! as List<Object?>)[1], isA<Map<String, Object?>>());
      expect((data as Map<String, Object?>)['c'], isA<Map<String, Object?>>());
      expect(nodeCount(plain), 6);
    });

    test('count the wrapped value only, not a plain one made from it', () {
      final counter = ReadCounter();
      final data =
          counter.wrap({
                'a': [1, 2],
              })!
              as Map<String, Object?>;
      final plain = {...data};
      expect(counter.reads, 2, reason: 'the spread reads the entry');
      final list = plain['a']! as List<Object?>;
      expect(counter.reads, 2, reason: 'the new map is a plain one');
      expect(list[0], 1);
      expect(counter.reads, 3, reason: 'the list in it is the counted one');
    });
  });

  group('the catalogue', () {
    test('holds every rule of the registry, and nothing else', () {
      expect(
        registry.difference(catalog.keys.toSet()),
        isEmpty,
        reason: 'rules of the registry without an entry in the catalogue',
      );
      expect(
        catalog.keys.toSet().difference(registry),
        isEmpty,
        reason: 'entries of the catalogue that are no rule of the registry',
      );
      expect(skipped, isEmpty);
      expect(registry, containsAll(_cannotRun.keys));
    });

    test('a rule on a field left out is one that runs without it', () {
      for (final MapEntry(key: name, value: entry) in catalog.entries) {
        if (!identical(entry.value(0), absent)) {
          continue;
        }
        expect(
          RuleParser.parseValue(entry.rules).every((rule) => rule.implicit),
          isTrue,
          reason: '$name would be skipped on every item',
        );
      }
    });

    test('a cell listed over the bound is one that is measured', () {
      for (final (rule, variant, shape, measure) in listed.keys) {
        expect(catalog, contains(rule));
        expect(_Measure.values.map((m) => m.name), contains(measure));
        if (variant == _valueLength) {
          expect(shape, _valueLength);
          expect(catalog[rule]!.long, isNotNull, reason: rule);
        } else {
          expect(
            _cells.map((cell) => (cell.$1.name, cell.$2.name)),
            contains((variant, shape)),
          );
        }
      }
    });
  });

  group('the number of items ($_items against ${_items * _factor})', () {
    for (final name in registry) {
      final entry = catalog[name];
      if (entry == null || skipped.containsKey(name)) {
        continue;
      }
      if (_cannotRun.containsKey(name)) {
        report.cannotRun[name] = _cannotRun[name]!;
        continue;
      }
      test(name, () async {
        final over = <_Cell, String>{};
        for (final (variant, shape) in _cells) {
          final small = await _run(entry, variant, shape, _items, environment);
          final large = await _run(
            entry,
            variant,
            shape,
            _items * _factor,
            environment,
          );
          void compare(_Measure measure, int few, int many) {
            expect(few, greaterThan(0), reason: '$name: no ${measure.name}');
            final ratio = many / few;
            final cell = (name, variant.name, shape.name, measure.name);
            report.ratios[cell] = ratio;
            // Every item is validated, so a count that grows less than the
            // items is one that does not see them: the instrument, not the
            // validator, is at fault.
            expect(
              ratio,
              greaterThan(_seen),
              reason: '$cell: $few to $many does not follow the items',
            );
            if (ratio > _bound) {
              over[cell] = '$few to $many, ${_times(ratio)}';
            }
          }

          compare(_Measure.reads, small.reads, large.reads);
          for (final run in [small, large]) {
            if (run.outputNodes > run.inputNodes) {
              over[(name, variant.name, shape.name, _Measure.output.name)] =
                  '${run.outputNodes} values from ${run.inputNodes}';
            }
            // The catalogue's values pass: the rule did its whole work,
            // on the item under a key that holds a dot or is an asterisk
            // too, which is one key (#832).
            expect(run.unreached, isEmpty, reason: name);
            expect(run.errors, isEmpty, reason: '$name: ${run.errors}');
          }
        }
        report.over.addAll(over.keys);
        expect(
          over.keys.toSet(),
          {
            for (final cell in listed.keys)
              if (cell.$1 == name && cell.$2 != _valueLength) cell,
          },
          reason:
              'The cells that grow more than ${_times(_bound)} must be the '
              'ones listed in _overTheBound: a listed cell that is within '
              'the bound now comes off the list, and one over it that is not '
              'listed is new. Measured over it: $over',
        );
      });
    }
  });

  group('the length of a value', () {
    for (final MapEntry(key: name, value: entry) in catalog.entries) {
      final long = entry.long;
      if (long == null || _cannotRun.containsKey(name)) {
        continue;
      }
      final timed = long(_factor) is String;
      test('$name, ${timed ? 'timed' : 'counted'}', () async {
        final over = <_Cell, String>{};
        if (timed) {
          final cell = (name, _valueLength, _valueLength, _Measure.time.name);
          final (:ratio, large: _, :spans) = await _timeGrowth(
            entry,
            environment,
            length: _lengthOf(name),
          );
          report.ratios[cell] = ratio;
          if (ratio > _lengthOf(name).limit) {
            over[cell] = '$spans, ${_times(ratio)}';
          }
        } else {
          final cell = (name, _valueLength, _valueLength, _Measure.reads.name);
          final few = await _valueReads(entry, _items, environment);
          final many = await _valueReads(entry, _items * _factor, environment);
          expect(few, greaterThan(0), reason: name);
          final ratio = many / few;
          report.ratios[cell] = ratio;
          if (ratio > _bound) {
            over[cell] = '$few to $many, ${_times(ratio)}';
          }
        }
        report.over.addAll(over.keys);
        expect(over.keys.toSet(), {
          for (final cell in listed.keys)
            if (cell.$1 == name && cell.$2 == _valueLength) cell,
        }, reason: 'Measured over the bound: $over');
      });
    }

    // What the timed tests above would miss, they would miss without a word.
    for (final (length, again) in [
      (_length, (String value) => value.contains('b')),
      (_patternLength, (String value) => !_letters.hasMatch(value)),
    ]) {
      test('the timed measure finds a rule quadratic in its value, up to '
          '${length.characters} characters', () async {
        final (:ratio, large: _, :spans) = await _timeGrowth(
          RuleCase(_Quadratic(again), long: (length) => 'a' * length),
          environment,
          length: length,
          patience: const Duration(seconds: 2),
        );
        expect(ratio, greaterThan(length.limit), reason: spans);
      });
    }
  });
}

/// The items of the smaller run; the larger has [_factor] times as many.
/// The same two numbers are the lengths of a counted value.
const int _items = 200;

/// How much larger the larger run is.
const int _factor = 4;

/// The most a count may grow from the smaller run to the larger: linear is
/// [_factor], once for each item is [_factor] squared.
const double _bound = 4.5;

/// The least a count grows from the smaller run to the larger when it sees
/// every item: below it the count is not looking at the items at all.
const double _seen = _factor * 0.75;

/// How the time of a rule is measured: from an eighth of [characters] to
/// all of them, and the most it may grow over that step (linear 8,
/// quadratic 64), beside work that is [linear] if that is given.
typedef _Length = ({
  int characters,
  double limit,
  Work Function(int length)? linear,
});

/// Both values are larger than a processor's cache, so that reading one
/// character costs the same in each. A rule that reads its value again only
/// once for every 256 000 characters is over the limit.
const _Length _length = (characters: 4000000, limit: 16, linear: null);

/// For the rules that match the value with a repeated class: the engine
/// keeps a stack that grows with the text, and past a million characters
/// that alone takes longer for each of them. The smaller value probably fits
/// into the cache of some processors: linear work was seen to grow 12.1 times
/// on one, 19 times on another, and 8.5 to 9.6 times elsewhere. So they are
/// measured beside a match that the engine does in one pass.
const _Length _patternLength = (
  characters: 1024000,
  limit: 16,
  linear: _onePass,
);

Work _onePass(int length) {
  final text = 'a' * length;
  return () => _letters.hasMatch(text);
}

final RegExp _letters = RegExp(r'^[a-z]*$');

const Set<String> _patternRules = {
  'alpha',
  'alpha_num',
  'alpha_dash',
  'regex',
  'date',
  'date_equals',
  'before',
  'before_or_equal',
  'after',
  'after_or_equal',
};

_Length _lengthOf(String name) =>
    _patternRules.contains(name) ? _patternLength : _length;

/// The variants of the input.
enum _Variant {
  /// The items under ordinary keys.
  plain,

  /// A map of items in which one key holds a dot and one is an asterisk.
  keys,
}

/// What holds the items.
enum _Shape { list, map }

/// What is compared between the two runs.
enum _Measure { reads, output, time }

/// The variant and shape of a cell that measures the length of a value.
const String _valueLength = 'value';

/// The cells of the width dimension: a list has no keys, so the `keys`
/// variant is a map only.
const List<(_Variant, _Shape)> _cells = [
  (_Variant.plain, _Shape.list),
  (_Variant.plain, _Shape.map),
  (_Variant.keys, _Shape.map),
];

/// A measurement: the rule, the variant, the shape and what was compared,
/// by their names.
typedef _Cell = (String rule, String variant, String shape, String measure);

const String _dottedKey = 'a.b';
const String _asteriskKey = '*';

/// The rules that cannot be run here, each with its reason. Empty: every
/// need of the catalogue is met by `RuleEnvironment`.
const Map<String, String> _cannotRun = <String, String>{};

/// The cells measured over the bound, each with its reason: a rule that is
/// measured over it must be listed here, and the suite fails when the
/// cells it measures over the bound are not exactly the listed ones.
Map<_Cell, String> _overTheBound(Iterable<String> rules) => {};

/// A rule that passes and looks around: placed first in the rule list, it
/// runs on every attribute, also one that is absent.
///
/// It notes the `id` field of the item its attribute is in ([reached]), as
/// a rule reads a sibling field: an item whose key the validator does not
/// read as one key is not reached.
///
/// What it reads is not counted.
final class _Witness extends Rule {
  _Witness(this._counter);

  final ReadCounter _counter;

  /// The `id` of each item reached.
  final Set<Object?> reached = <Object?>{};

  @override
  String get name => 'linearity_witness';

  @override
  bool get implicit => true;

  @override
  String? passes(ValidationContext context) {
    _counter.untracked(() => reached.add(context.sibling('id')));
    return null;
  }
}

typedef _Result = ({
  int reads,
  int inputNodes,
  int outputNodes,
  Map<String, List<String>> errors,
  Set<Object?> unreached,
});

/// The input of [entry] with [n] items, each with an `id` (its key, or its
/// index in a list).
Map<String, Object?> _input(
  RuleCase entry,
  _Variant variant,
  _Shape shape,
  int n,
) {
  String key(int i) => switch (variant) {
    _Variant.keys when i == n ~/ 3 => _dottedKey,
    _Variant.keys when i == 2 * n ~/ 3 => _asteriskKey,
    _ => 'k$i',
  };
  Map<String, Object?> item(int i, Object id) => {'id': id, ...entry.item(i)};
  return {
    'items': switch (shape) {
      _Shape.list => [for (var i = 0; i < n; i++) item(i, i)],
      _Shape.map => {for (var i = 0; i < n; i++) key(i): item(i, key(i))},
    },
    ...entry.root(n),
  };
}

/// Validates [n] items with the rule of [entry] and reads `validated()`,
/// on an input whose every map and list is counted.
Future<_Result> _run(
  RuleCase entry,
  _Variant variant,
  _Shape shape,
  int n,
  RuleEnvironment environment,
) async {
  final plain = _input(entry, variant, shape, n);
  final counter = ReadCounter();
  final witness = _Witness(counter);
  final validator = Validator(counter.wrap(plain)! as Map<String, Object?>, {
    ruleKey: [witness, ...entry.rules],
  }, container: environment.container);
  final errors = await validator.run();
  final output = validator.validated();
  final reads = counter.reads;
  final ids = switch (plain['items']) {
    final Map<String, Object?> items => items.keys.toSet(),
    _ => {for (var i = 0; i < n; i++) i},
  };
  return (
    reads: reads,
    inputNodes: nodeCount(plain),
    outputNodes: nodeCount(output.toMap()),
    errors: errors,
    unreached: ids.difference(witness.reached),
  );
}

/// The reads of validating one item whose value is a list or a map of
/// [length] entries.
Future<int> _valueReads(
  RuleCase entry,
  int length,
  RuleEnvironment environment,
) async {
  final counter = ReadCounter();
  final validator = Validator(
    counter.wrap(_longInput(entry, length))! as Map<String, Object?>,
    {ruleKey: entry.rules},
    container: environment.container,
  );
  await validator.run();
  validator.validated();
  return counter.reads;
}

Map<String, Object?> _longInput(RuleCase entry, int length) => {
  'items': [entry.item(0, held: entry.long!(length))],
  ...entry.root(1),
};

/// How many times longer validating the longer value of [_lengthOf] takes:
/// the rule fails when that is over the limit.
Future<Growth> _timeGrowth(
  RuleCase entry,
  RuleEnvironment environment, {
  _Length length = _length,
  Duration patience = const Duration(seconds: 10),
}) => measureGrowth(
  length.characters,
  factor: 8,
  limit: length.limit,
  patience: patience,
  linear: length.linear,
  (length) {
    final data = _longInput(entry, length);
    return () async {
      final validator = Validator(data, {
        ruleKey: entry.rules,
      }, container: environment.container);
      await validator.run();
      return validator.validated();
    };
  },
);

/// A rule that reads its value with a pattern and then [again], whole, once
/// for every 64 000 characters of it: quadratic work that costs little.
final class _Quadratic extends Rule {
  _Quadratic(this.again);

  final bool Function(String value) again;

  @override
  String get name => 'quadratic';

  @override
  String? passes(ValidationContext context) {
    final value = context.value! as String;
    if (!_letters.hasMatch(value)) {
      return name;
    }
    for (var i = 0; i < value.length; i += 64000) {
      if (again(value)) {
        return name;
      }
    }
    return null;
  }
}

String _times(double ratio) => '${ratio.toStringAsFixed(1)} times';

/// What the suite measured, for the lines it prints at the end.
final class _Report {
  final Map<_Cell, double> ratios = {};

  /// The cells measured over their bound.
  final Set<_Cell> over = {};
  final Map<String, String> cannotRun = {};

  String summary(Map<_Cell, String> listed) {
    final out = StringBuffer('Linearity of the validation rules\n');
    final groups = <(String, String, String), List<MapEntry<_Cell, double>>>{};
    for (final entry in ratios.entries) {
      final (_, variant, shape, measure) = entry.key;
      (groups[(variant, shape, measure)] ??= []).add(entry);
    }
    for (final MapEntry(key: (variant, shape, measure), value: cells)
        in groups.entries) {
      final within = [
        for (final cell in cells)
          if (!over.contains(cell.key)) cell.value,
      ];
      final beyond = [
        for (final cell in cells)
          if (over.contains(cell.key)) cell,
      ];
      final label = variant == _valueLength
          ? 'value length, $measure'
          : '$variant, $shape, $measure';
      out.write('  $label: ${within.length} rules within the bound');
      if (within.isNotEmpty) {
        out.write(
          ' (${_times(within.reduce(min))} to '
          '${_times(within.reduce(max))})',
        );
      }
      if (beyond.isNotEmpty) {
        final values = [for (final cell in beyond) cell.value];
        final all = beyond.every((cell) => listed.containsKey(cell.key));
        out.write(
          '; ${beyond.length} over it, ${all ? 'all listed' : 'NOT all '
                    'listed'} (${_times(values.reduce(min))} to '
          '${_times(values.reduce(max))})',
        );
        if (beyond.length <= 8) {
          out.write(': ${beyond.map((cell) => cell.key.$1).join(', ')}');
        }
      }
      out.writeln();
    }
    final rules = {for (final cell in ratios.keys) cell.$1};
    out.write('  rules measured: ${rules.length}');
    if (cannotRun.isNotEmpty) {
      out.write('; cannot be run here: $cannotRun');
    }
    return out.toString();
  }
}
