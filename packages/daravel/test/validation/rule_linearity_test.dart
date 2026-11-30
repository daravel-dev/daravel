import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_lints/daravel_lints.dart' show InvalidValidationRule;
import 'package:test/test.dart';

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
/// timed ([_timeGrowth]), as a ratio between two lengths and only above a
/// noise floor.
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
            if (variant == _Variant.keys) {
              // Today: see [_keysReadAsLevels].
              expect(run.unreached, _keysReadAsLevels, reason: name);
              expect(run.errors.keys.toSet(), {
                if (_failOnKeyReadAsLevels.contains(name))
                  for (final key in _keysReadAsLevels) 'items.$key.$field',
              }, reason: '$name: ${run.errors}');
            } else {
              // The catalogue's values pass: the rule did its whole work.
              expect(run.unreached, isEmpty, reason: name);
              expect(run.errors, isEmpty, reason: name);
            }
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
    var timedRules = 0;
    for (final MapEntry(key: name, value: entry) in catalog.entries) {
      final long = entry.long;
      if (long == null || _cannotRun.containsKey(name)) {
        continue;
      }
      final timed = long(_factor) is String;
      if (timed) {
        timedRules++;
      }
      test('$name, ${timed ? 'timed' : 'counted'}', () async {
        final over = <_Cell, String>{};
        if (timed) {
          final cell = (name, _valueLength, _valueLength, _Measure.time.name);
          final (:compared, :ratio) = await _timeGrowth(entry, environment);
          report.timed[name] = compared;
          report.ratios[cell] = ratio;
          if (compared && ratio > _timeBound) {
            over[cell] = _times(ratio);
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

    // A time under the noise floor is not compared, so on a machine fast
    // enough to keep every rule under it the timed tests above would pass
    // without having compared anything. Declared last: it speaks once
    // every timed rule has run, and not for a run of some of them.
    test('the timed rules: some were compared by their ratio', () {
      if (report.timed.length < timedRules) {
        markTestSkipped('needs every timed rule to have run');
        return;
      }
      expect(
        report.timed.values.where((compared) => compared),
        isNotEmpty,
        reason:
            'No rule took the noise floor ($_noiseFloor microseconds) on '
            'its value of ${_characters * _lengthFactor} characters, so no '
            'two times were compared and the timed tests checked nothing. '
            'The lengths are too small for this machine: raise _characters.',
      );
    });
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

/// The characters of the shorter timed value. With [_lengthFactor], long
/// enough for the longer value to take the slower rules several times
/// [_noiseFloor] on any machine: a rule under the floor is not compared.
const int _characters = 16000;

/// How much longer the longer timed value is: two steps of [_factor]. One
/// step is too noisy for a time (reading text allocates in proportion to
/// it, and a collection that falls in the longer run doubles it); over two
/// steps that evens out.
const int _lengthFactor = _factor * _factor;

/// Below this many microseconds for the longer value the ratio is timer
/// noise: linear either way.
const int _noiseFloor = 1000;

/// The most a time may grow from the shorter value to the longer. Wide on
/// purpose, as a time is not a count: linear is about [_lengthFactor], once
/// for each character about [_lengthFactor] squared.
const double _timeBound = 100;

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

/// Today a key of the input that holds a dot is read as two levels, so the
/// item under it is not reached: a rule does not see its fields, a rule
/// that needs the field fails on it, and `validated()` leaves it out. A
/// key that is an asterisk is read as the key it is. The keys of the
/// `keys` variant whose item a rule does not reach, for every rule; empty
/// once a key is a key whatever it holds.
const Set<String> _keysReadAsLevels = {_dottedKey};

/// The rules that fail on the item of such a key today: the ones that ask
/// for the field, which they do not find. Every other rule passes it by.
const Set<String> _failOnKeyReadAsLevels = {
  'required',
  'present',
  'accepted',
  'declined',
  'required_unless',
  'required_without',
  'required_without_all',
  'present_unless',
};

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

/// How many times longer validating a string of [_lengthFactor] times the
/// characters takes ([ratio]), and whether the two times were [compared]
/// at all: the rule fails when they were and the ratio is over
/// [_timeBound].
///
/// A time is not a count, so no time is a bound here: each one is the
/// median of five runs, the two lengths are compared as a ratio, a longer
/// run under [_noiseFloor] is not compared at all, and a ratio over the
/// bound is measured again before it counts (twice more: one run beside a
/// busy neighbour does not decide).
Future<({bool compared, double ratio})> _timeGrowth(
  RuleCase entry,
  RuleEnvironment environment,
) async {
  Future<int> median(int length) async {
    final data = _longInput(entry, length);
    final times = <int>[];
    for (var i = 0; i < 5; i++) {
      final watch = Stopwatch()..start();
      final validator = Validator(data, {
        ruleKey: entry.rules,
      }, container: environment.container);
      await validator.run();
      validator.validated();
      times.add(watch.elapsedMicroseconds);
    }
    return (times..sort())[2];
  }

  await median(_characters);
  var ratio = 0.0;
  for (var attempt = 0; attempt < 3; attempt++) {
    final short = await median(_characters);
    final long = await median(_characters * _lengthFactor);
    ratio = long / max(short, 1);
    if (long < _noiseFloor) {
      return (compared: false, ratio: ratio);
    }
    if (ratio <= _timeBound) {
      break;
    }
  }
  return (compared: true, ratio: ratio);
}

String _times(double ratio) => '${ratio.toStringAsFixed(1)} times';

/// What the suite measured, for the lines it prints at the end.
final class _Report {
  final Map<_Cell, double> ratios = {};

  /// The cells measured over their bound.
  final Set<_Cell> over = {};
  final Map<String, String> cannotRun = {};

  /// The timed rules, and whether the two times of each were compared (the
  /// longer value took the noise floor or more).
  final Map<String, bool> timed = {};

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
      if (measure == _Measure.time.name) {
        // What the timed part covered: a rule under the noise floor was
        // run, and not compared.
        final compared = [
          for (final cell in cells)
            if (timed[cell.key.$1] ?? false) cell,
        ];
        out.write(
          '  $label: ${cells.length} rules timed, ${compared.length} of '
          'them compared by their ratio',
        );
        if (compared.isNotEmpty) {
          final values = [for (final cell in compared) cell.value];
          out.write(
            ' (${_times(values.reduce(min))} to '
            '${_times(values.reduce(max))}): '
            '${compared.map((cell) => cell.key.$1).join(', ')}',
          );
        }
        out.write('; the others ran under the noise floor');
      } else {
        out.write('  $label: ${within.length} rules within the bound');
        if (within.isNotEmpty) {
          out.write(
            ' (${_times(within.reduce(min))} to '
            '${_times(within.reduce(max))})',
          );
        }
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
