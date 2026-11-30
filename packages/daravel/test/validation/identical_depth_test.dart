import 'dart:collection';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/php_compare.dart';
import 'package:test/test.dart';

/// Two whole values compared, on values nested very deep and on values
/// that contain themselves.
///
/// `same`, `confirmed` and `different` compare the value with another
/// field by PHP's `===` (`validateSame`, `validateConfirmed` and
/// `validateDifferent` of Laravel 13's `ValidatesAttributes`), and two
/// arrays are identical when they hold "the same key/value pairs in the
/// same order and of the same types" (PHP manual, Comparison Operators).
/// The comparison called itself for every level, so two values a few
/// thousand levels deep overflowed the stack: between about 3 000 and
/// 20 000 levels in our runs, by the shape of the value and by what the
/// process ran before. It now keeps its own stack.
///
/// `distinct` compares a list or map with itself in one case: the field
/// holds one, while a key written with a dot gives a leaf the same dotted
/// key (`{"a.b": 5, "a": {"b": [...]}}` under `a.b` or `a.*`). That went
/// through `phpIdentical` or `phpLooseEquals`, which called themselves the
/// same way and overflowed likewise.
///
/// A pair of lists or maps met again inside itself is not compared again
/// and decides nothing: two such values are identical unless they differ
/// somewhere else. A request body cannot give a value that contains
/// itself, and Laravel defines no answer to follow there; this is the rule
/// chosen here, as for `in_array`.
///
/// What the three comparisons decide is compared with the functions as
/// they were, kept below ([_rulesIdenticalBefore], [_identicalBefore],
/// [_looseEqualsBefore]).
void main() {
  // [depth] lists, one in the other, the innermost holding [leaf]. Built
  // with a loop, not recursion.
  List<Object?> nestedList(int depth, [Object? leaf = 1]) {
    var value = <Object?>[leaf];
    for (var i = 1; i < depth; i++) {
      value = <Object?>[value];
    }
    return value;
  }

  Map<String, Object?> nestedMap(int depth, [Object? leaf = 1]) {
    var value = <String, Object?>{'v': leaf};
    for (var i = 1; i < depth; i++) {
      value = <String, Object?>{'v': value};
    }
    return value;
  }

  // The rules that fail, of `same`, `confirmed` and `different`, each on a
  // field holding [value] against one holding [other].
  Future<Set<String>> failing(Object? value, Object? other) async =>
      (await Validator(
        {
          'same': value,
          'confirmed': value,
          'confirmed_confirmation': other,
          'different': value,
          'other': other,
        },
        {
          'same': 'same:other',
          'confirmed': 'confirmed',
          'different': 'different:other',
        },
      ).run()).keys.toSet();

  // What [failing] gives for two identical values, and for two that are
  // not.
  const identicalOnes = {'different'};
  const differing = {'same', 'confirmed'};

  group('deep values', () {
    for (final depth in [8000, 20000, 50000]) {
      for (final (name, chain) in <(String, Object? Function(int, [Object?]))>[
        ('lists', nestedList),
        ('maps', nestedMap),
      ]) {
        test(
          '$depth $name: no error, equal or not at the deepest leaf',
          () async {
            expect(await failing(chain(depth), chain(depth)), identicalOnes);
            final one = chain(depth);
            expect(await failing(one, one), identicalOnes);
            expect(await failing(chain(depth, 1), chain(depth, 2)), differing);
            // An int is not a float, nor a string.
            expect(
              await failing(chain(depth, 1), chain(depth, 1.0)),
              differing,
            );
            expect(
              await failing(chain(depth, 1), chain(depth, '1')),
              differing,
            );
            expect(
              await failing(chain(depth, 1.0), chain(depth, 1.0)),
              identicalOnes,
            );
            // One level less: a list or map against the leaf.
            expect(await failing(chain(depth), chain(depth - 1)), differing);
            expect(await failing(chain(depth - 1), chain(depth)), differing);
            // An empty list is not an empty map.
            expect(
              await failing(
                chain(depth, <Object?>[]),
                chain(depth, <String, Object?>{}),
              ),
              differing,
            );
            // The deepest list is longer on one side.
            expect(
              await failing(chain(depth, [1]), chain(depth, [1, 2])),
              differing,
            );
          },
        );
      }
    }

    test('a list against a map, deep', () async {
      expect(await failing(nestedList(20000), nestedMap(20000)), differing);
    });

    test('a leaf at every level', () async {
      // [0, [1, [2, ...]]] and, as maps, {n: 0, v: {n: 1, v: ...}}.
      List<Object?> lists(int depth, {int? changed}) {
        var value = <Object?>[depth - 1 == changed ? 'x' : depth - 1];
        for (var i = depth - 2; i >= 0; i--) {
          value = <Object?>[i == changed ? 'x' : i, value];
        }
        return value;
      }

      Map<String, Object?> maps(int depth, {int? changed}) {
        var value = <String, Object?>{
          'n': depth - 1 == changed ? 'x' : depth - 1,
        };
        for (var i = depth - 2; i >= 0; i--) {
          value = <String, Object?>{'n': i == changed ? 'x' : i, 'v': value};
        }
        return value;
      }

      const depth = 20000;
      for (final build in [lists, maps]) {
        expect(await failing(build(depth), build(depth)), identicalOnes);
        for (final changed in [0, 9999, depth - 1]) {
          expect(
            await failing(build(depth), build(depth, changed: changed)),
            differing,
            reason: 'the leaf at level $changed',
          );
        }
      }
    });

    test('different from several fields, each deep', () async {
      Future<bool> fails(Object? value, Object? b, Object? c) async =>
          (await Validator(
            {'a': value, 'b': b, 'c': c},
            {'a': 'different:b,c'},
          ).run()).isNotEmpty;
      const depth = 20000;
      expect(
        await fails(
          nestedList(depth),
          nestedList(depth, 2),
          nestedList(depth, 3),
        ),
        isFalse,
      );
      expect(
        await fails(nestedList(depth), nestedList(depth, 2), nestedList(depth)),
        isTrue,
      );
    });

    test('distinct on a deep value that a dotted key stands beside', () async {
      // The leaves of `a.b` and of `a.*` are those of the key written with
      // a dot; the field `a.b` itself holds the deep value, which the rule
      // compares with itself to leave it out of the count.
      for (final rule in [
        'distinct',
        'distinct:strict',
        'distinct:ignore_case',
        'distinct:strict,ignore_case',
      ]) {
        for (final pattern in ['a.b', 'a.*']) {
          for (final beside in <Object?>[5, true]) {
            for (final leaf in <Object?>[1, double.nan]) {
              Future<Set<String>> failed(Object? deep) async =>
                  (await Validator(
                    {
                      'a.b': beside,
                      'a': {'b': deep},
                    },
                    {pattern: rule},
                  ).run()).keys.toSet();
              final shallow = await failed(nestedList(3, leaf));
              for (final deep in [
                nestedList(50000, leaf),
                nestedMap(50000, leaf),
              ]) {
                expect(
                  await failed(deep),
                  shallow,
                  reason: '$rule on $pattern beside $beside, the leaf $leaf',
                );
              }
            }
          }
        }
      }
    });

    test('phpIdentical and phpLooseEquals, 50 000 levels', () {
      const depth = 50000;
      for (final chain in <Object? Function(int, [Object?])>[
        nestedList,
        nestedMap,
      ]) {
        expect(phpIdentical(chain(depth), chain(depth)), isTrue);
        expect(phpIdentical(chain(depth, 1), chain(depth, 1.0)), isFalse);
        expect(phpIdentical(chain(depth, 1), chain(depth, 2)), isFalse);
        expect(phpIdentical(chain(depth), chain(depth - 1)), isFalse);
        expect(phpLooseEquals(chain(depth), chain(depth)), isTrue);
        expect(phpLooseEquals(chain(depth, 1), chain(depth, '1.0')), isTrue);
        expect(phpLooseEquals(chain(depth, 1), chain(depth, 2)), isFalse);
        expect(phpLooseEquals(chain(depth), chain(depth - 1)), isFalse);
      }
      // A list and a map of the same keys are the same PHP array.
      var zeros = <String, Object?>{'0': 1};
      for (var i = 1; i < depth; i++) {
        zeros = <String, Object?>{'0': zeros};
      }
      expect(phpIdentical(nestedList(depth), zeros), isTrue);
      expect(phpLooseEquals(zeros, nestedList(depth)), isTrue);
      expect(phpIdentical(nestedList(depth, 2), zeros), isFalse);
    });
  });

  // The lists and maps here stop the test after a number of reads, so that
  // a comparison which goes round a cycle fails instead of running for
  // ever.
  group('values that contain themselves', () {
    // A list of [items] that holds itself where [items] holds [self].
    const self = #self;
    _BudgetList selfList(List<Object?> items) {
      final list = _BudgetList([...items]);
      for (var i = 0; i < items.length; i++) {
        if (items[i] == self) {
          list.items[i] = list;
        }
      }
      return list;
    }

    _BudgetMap selfMap(Map<String, Object?> entries) {
      final map = _BudgetMap({...entries});
      for (final key in entries.keys) {
        if (entries[key] == self) {
          map.entriesOf[key] = map;
        }
      }
      return map;
    }

    test('a list that contains itself, against itself', () async {
      final list = selfList(['a', self, 'b']);
      expect(await failing(list, list), identicalOnes);
    });

    test('two lists of one shape, each containing itself', () async {
      expect(
        await failing(selfList(['a', self, 'b']), selfList(['a', self, 'b'])),
        identicalOnes,
      );
      // They differ before, or after, the place where they hold themselves.
      expect(
        await failing(selfList(['a', self, 'b']), selfList(['x', self, 'b'])),
        differing,
      );
      expect(
        await failing(selfList(['a', self, 'b']), selfList(['a', self, 'x'])),
        differing,
      );
      expect(
        await failing(selfList([self, 1]), selfList([self, 1.0])),
        differing,
      );
      expect(
        await failing(selfList(['a', self]), selfList(['a', self, 'b'])),
        differing,
      );
    });

    test('a map that contains itself', () async {
      final map = selfMap({'id': 7, 'self': self, 'last': 8});
      expect(await failing(map, map), identicalOnes);
      expect(
        await failing(map, selfMap({'id': 7, 'self': self, 'last': 8})),
        identicalOnes,
      );
      expect(
        await failing(map, selfMap({'id': 7, 'self': self, 'last': 9})),
        differing,
      );
      // The same keys in another order.
      expect(
        await failing(map, selfMap({'self': self, 'id': 7, 'last': 8})),
        differing,
      );
      expect(await failing(map, selfList([7, self, 8])), differing);
    });

    test('a cycle through two lists', () async {
      _BudgetList cycle(Object? first, Object? second) {
        final a = _BudgetList([first, null]);
        final b = _BudgetList([second, a]);
        a.items[1] = b;
        return a;
      }

      final one = cycle('a', 'b');
      expect(await failing(one, one), identicalOnes);
      expect(await failing(one, cycle('a', 'b')), identicalOnes);
      expect(await failing(one, cycle('a', 'x')), differing);
      expect(await failing(one, cycle('x', 'b')), differing);
    });

    test('the same values written with cycles of two lengths', () async {
      // [1, itself] and [1, [1, itself]]: a 1 at every level in both.
      final short = selfList([1, self]);
      final long = _BudgetList([1, null]);
      long.items[1] = _BudgetList([1, long]);
      expect(await failing(short, long), identicalOnes);
      expect(await failing(long, short), identicalOnes);
    });

    test('a list inside itself against another list is compared', () async {
      // [1, itself] against [1, [2, itself]]: the left list is met again
      // inside itself, but beside a list it was not compared with yet.
      final short = selfList([1, self]);
      final long = _BudgetList([1, null]);
      long.items[1] = _BudgetList([2, long]);
      expect(await failing(short, long), differing);
      expect(await failing(long, short), differing);
    });

    test('the same two lists the other way round are another pair', () async {
      // x = [y, {1: null}] and y = [x, {'1': 5}]. Comparing x with y meets
      // y with x, which is not the pair being compared and is compared
      // too. There `{'1': 5}` stands on the left, and its key `'1'` reads
      // nothing in `{1: null}`: 5 against null, so x and y differ. The
      // two maps in the order of x against y would not tell: the key `1`
      // reads null on both sides.
      final x = _BudgetList([
        null,
        <Object?, Object?>{1: null},
      ]);
      final y = _BudgetList([
        x,
        <Object?, Object?>{'1': 5},
      ]);
      x.items[0] = y;
      expect(await failing(x, y), differing);
      expect(await failing(y, x), differing);
      expect(
        await failing(<Object?, Object?>{1: null}, <Object?, Object?>{'1': 5}),
        identicalOnes,
      );
      expect(
        await failing(<Object?, Object?>{'1': 5}, <Object?, Object?>{1: null}),
        differing,
      );
    });

    test('against a value that ends', () async {
      final list = selfList([1, self]);
      final ending = [
        1,
        [
          1,
          [1, 5],
        ],
      ];
      expect(await failing(list, ending), differing);
      expect(await failing(ending, list), differing);
    });

    test('a ring of 40 lists', () async {
      // Longer than the pairs searched one by one: found in the set.
      _BudgetList ring(Object? last) {
        final first = _BudgetList([null]);
        var list = first;
        for (var i = 1; i < 40; i++) {
          final next = _BudgetList(i == 39 ? [first, last] : [null]);
          list.items[0] = next;
          list = next;
        }
        return first;
      }

      final one = ring('x');
      expect(await failing(one, one), identicalOnes);
      expect(await failing(one, ring('x')), identicalOnes);
      expect(await failing(one, ring('y')), differing);
    });

    test('a list that contains itself, 40 levels down', () async {
      _BudgetList below(Object? leaf) {
        Object? value = selfList([self, leaf]);
        for (var i = 0; i < 40; i++) {
          value = _BudgetList([value]);
        }
        return value! as _BudgetList;
      }

      expect(await failing(below('x'), below('x')), identicalOnes);
      expect(await failing(below('x'), below('y')), differing);
    });

    test('a list that contains itself twice', () async {
      final list = selfList([self, 'x', self]);
      expect(await failing(list, list), identicalOnes);
      expect(await failing(list, selfList([self, 'x', self])), identicalOnes);
      expect(await failing(list, selfList([self, 'y', self])), differing);
    });

    test('NaN is not itself, in a list that contains itself too', () async {
      final list = selfList([self, double.nan]);
      expect(await failing(list, list), differing);
      final plain = [double.nan];
      expect(await failing(plain, plain), differing);
    });

    test('the same list twice side by side is not inside itself', () async {
      final shared = _BudgetList(['s']);
      expect(await failing([shared, shared], [shared, shared]), identicalOnes);
      expect(
        await failing(
          [shared, shared],
          [
            shared,
            ['t'],
          ],
        ),
        differing,
      );
    });

    test('phpIdentical and phpLooseEquals', () {
      final list = selfList(['a', self, 1]);
      final map = selfMap({'id': 7, 'self': self});
      for (final equal in [phpIdentical, phpLooseEquals]) {
        expect(equal(list, list), isTrue);
        expect(equal(list, selfList(['a', self, 1])), isTrue);
        expect(equal(list, selfList(['a', self, 2])), isFalse);
        expect(equal(map, map), isTrue);
        expect(equal(map, selfMap({'id': 7, 'self': self})), isTrue);
        expect(equal(map, selfMap({'id': 8, 'self': self})), isFalse);
        final nan = selfList([self, double.nan]);
        expect(equal(nan, nan), isFalse);
      }
      expect(phpIdentical(list, selfList(['a', self, '1'])), isFalse);
      expect(phpLooseEquals(list, selfList(['a', self, '1'])), isTrue);
      // The same keys in another order: equal, not identical.
      final other = selfMap({'self': self, 'id': 7});
      expect(phpIdentical(map, other), isFalse);
      expect(phpLooseEquals(map, other), isTrue);
    });

    test('distinct on a list that contains itself', () async {
      for (final rule in ['distinct', 'distinct:strict']) {
        final errors = await Validator(
          {
            'a.b': 5,
            'a': {
              'b': selfList([1, self]),
            },
          },
          {'a.b': rule},
        ).run();
        expect(errors, isEmpty, reason: rule);
      }
    });

    test('the open pairs, few and many', () {
      final pairs = OpenPairs();
      final lists = [for (var i = 0; i < 60; i++) <Object?>[]];
      for (var n = 0; n < lists.length; n++) {
        expect(pairs.enter(lists[n], lists[n]), isTrue, reason: 'pair $n');
        for (final open in {0, n ~/ 2, n}) {
          expect(
            pairs.enter(lists[open], lists[open]),
            isFalse,
            reason: 'pair $open of $n',
          );
        }
        if (n > 0) {
          // One side of an open pair beside another instance is another
          // pair.
          expect(pairs.enter(lists[n], lists[0]), isTrue, reason: 'left $n');
          // And so are the same two the other way round, while the first
          // is still open.
          expect(pairs.enter(lists[0], lists[n]), isTrue, reason: 'right $n');
          expect(pairs.enter(lists[n], lists[0]), isFalse, reason: 'left $n');
          expect(pairs.enter(lists[0], lists[n]), isFalse, reason: 'right $n');
          pairs.leave();
          pairs.leave();
          expect(pairs.enter(lists[n], lists[0]), isTrue, reason: 'again $n');
          pairs.leave();
        }
      }
      for (var n = lists.length - 1; n >= 0; n--) {
        pairs.leave();
        expect(pairs.enter(lists[n], lists[n]), isTrue, reason: 'closed $n');
        pairs.leave();
      }
    });
  });

  group('the same answers as the comparisons before', () {
    // [a] against [b] and [b] against [a], by the three rules and by the
    // two functions of `php_compare.dart`, each against what it was.
    void sameAnswers(Object? a, Object? b, [Map<String, int>? counts]) {
      for (final (x, y) in [(a, b), (b, a)]) {
        final context = ValidationContext(
          attribute: 'x',
          pattern: 'x',
          value: x,
          present: true,
          data: {'x': x, 'y': y},
        );
        final pair = '$x against $y';
        final before = _rulesIdenticalBefore(x, y);
        expect(
          const SameRule('y').passes(context) == null,
          before,
          reason: 'same: $pair',
        );
        expect(
          const ConfirmedRule('y').passes(context) == null,
          before,
          reason: 'confirmed: $pair',
        );
        expect(
          const SameRule('y', negate: true).passes(context) != null,
          before,
          reason: 'different: $pair',
        );
        final identicalBefore = _identicalBefore(x, y);
        expect(
          phpIdentical(x, y),
          identicalBefore,
          reason: 'phpIdentical: $pair',
        );
        final looseBefore = _looseEqualsBefore(x, y);
        expect(
          phpLooseEquals(x, y),
          looseBefore,
          reason: 'phpLooseEquals: $pair',
        );
        if (counts != null) {
          for (final (name, answer) in [
            ('rules', before),
            ('identical', identicalBefore),
            ('loose', looseBefore),
          ]) {
            counts['$name $answer'] = (counts['$name $answer'] ?? 0) + 1;
          }
        }
      }
    }

    // Two maps with keys that collide as text, each followed by a map of
    // the entries that are left of it once its keys are text.
    List<Map<Object?, Object?>> collidingKeys() => [
      <Object?, Object?>{1: 'a', '1': 'b'},
      <Object?, Object?>{'1': 'b'},
      <Object?, Object?>{
        1: [1, null],
        true: <Object?, Object?>{0: 2},
        '1': <Object?>[],
      },
      <Object?, Object?>{
        true: <Object?, Object?>{0: 2},
        '1': <Object?>[],
      },
    ];

    test('handwritten values, each against each', () {
      final object = Object();
      final values = <Object?>[
        ..._Trees.everyLeaf(),
        object,
        [1],
        [1.0],
        ['1'],
        [true],
        [null],
        [1, 2],
        [2, 1],
        [1, 2, 3],
        [double.nan],
        [object],
        [<Object?>[]],
        [<String, Object?>{}],
        [
          [1],
        ],
        [
          [1.0],
        ],
        [
          [1],
          [2],
        ],
        [
          [1],
          [3],
        ],
        // The keys of a list, as a map: another type for `same`, the same
        // PHP array for `phpIdentical`.
        {'0': 1},
        <Object?, Object?>{0: 1},
        {'0': 1, '1': 2},
        {'1': 2, '0': 1},
        <Object?, Object?>{0: 1, 1: 2},
        {'a': 1, 'b': 2},
        {'b': 2, 'a': 1},
        {'a': 1, 'b': 3},
        {'a': 1, 'c': 2},
        {'a': 1},
        {'a': 1.0},
        {'a': null},
        {'b': null},
        {
          'a': {'b': 1, 'c': 2},
        },
        {
          'a': {'c': 2, 'b': 1},
        },
        {
          'a': [1, 2],
        },
        {
          'a': {'0': 1, '1': 2},
        },
        // Two keys that are one as text: the key of the left map decides
        // what is read in the right one.
        <Object?, Object?>{1: 'x'},
        <Object?, Object?>{'1': 'x'},
        <Object?, Object?>{1: null},
        <Object?, Object?>{'1': 5},
        <Object?, Object?>{1: 'a', '1': 'b'},
        <Object?, Object?>{'1': 'a', 1: 'b'},
        <Object?, Object?>{'1': 'b', 1: 'a'},
        <Object?, Object?>{null: 1},
        <Object?, Object?>{'null': 1},
        <Object?, Object?>{true: 1, 1.5: 2},
        <Object?, Object?>{'true': 1, '1.5': 2},
        // Two keys that are one as text in one map: with its keys as text
        // it holds the later value at the place of the first, and has
        // fewer entries than the map has here.
        ...collidingKeys(),
      ];
      for (final a in values) {
        for (final b in values) {
          sameAnswers(a, b);
        }
        sameAnswers(a, _Trees.copy(a));
      }
    });

    test('a map with fewer keys as text than it has here', () {
      final [twoAsOne, one, threeAsTwo, two] = collidingKeys();
      // {1: 'a', '1': 'b'} is {'1': 'b'} once its keys are text.
      for (final (a, b) in [(twoAsOne, one), (one, twoAsOne)]) {
        expect(_identicalBefore(a, b), isTrue);
        expect(phpIdentical(a, b), isTrue);
        expect(_looseEqualsBefore(a, b), isTrue);
        expect(phpLooseEquals(a, b), isTrue);
        // `same` counts the keys as they are here: two against one.
        sameAnswers(a, b);
      }
      // {1: [1, null], true: {0: 2}, '1': []} is {'1': [], 'true': {'0':
      // 2}}: the entries of the other map, in another order.
      for (final (a, b) in [(threeAsTwo, two), (two, threeAsTwo)]) {
        expect(_identicalBefore(a, b), isFalse);
        expect(phpIdentical(a, b), isFalse);
        expect(_looseEqualsBefore(a, b), isTrue);
        expect(phpLooseEquals(a, b), isTrue);
        sameAnswers(a, b);
      }
    });

    test('4 000 seeded random pairs, most of them nearly equal', () {
      final trees = _Trees(20261130);
      final counts = <String, int>{};
      var deepest = 0;
      for (var i = 0; i < 4000; i++) {
        final a = trees.tree();
        deepest = max(deepest, _Trees.depthOf(a));
        final b = switch (i % 8) {
          // Equal, in other instances.
          0 => _Trees.copy(a),
          // One change somewhere, or two.
          1 || 2 || 3 => trees.changedSomewhere(a),
          4 => trees.changedSomewhere(trees.changedSomewhere(a)),
          5 => a,
          6 => [a, a],
          _ => trees.tree(),
        };
        sameAnswers(i % 8 == 6 ? [a, _Trees.copy(a)] : a, b, counts);
      }
      // Trees of every depth up to 8, and each function answering both
      // ways often: the comparison is not of values that have nothing in
      // common.
      expect(deepest, 8);
      for (final name in ['rules', 'identical', 'loose']) {
        expect(counts['$name true'], greaterThan(1500), reason: '$counts');
        expect(counts['$name false'], greaterThan(1500), reason: '$counts');
      }
    });
  });

  group('the cost', () {
    // `same` of [a] and [b], without the validator around it.
    bool same(Object? a, Object? b) =>
        const SameRule('b').passes(
          ValidationContext(
            attribute: 'a',
            pattern: 'a',
            value: a,
            present: true,
            data: {'a': a, 'b': b},
          ),
        ) ==
        null;

    // One comparison of [a] with [b]: the best of nine.
    int micros(Object? a, Object? b, [bool Function(Object?, Object?)? equal]) {
      var best = 1 << 62;
      for (var i = 0; i < 9; i++) {
        final watch = Stopwatch()..start();
        (equal ?? same)(a, b);
        best = min(best, watch.elapsedMicroseconds);
      }
      return best;
    }

    // Growth, not a wall-clock bound. Eight times the depth is eight times
    // the work when a pair met again is looked up in a set; searching the
    // pairs one by one at every level is 64 times.
    for (final (name, chain) in <(String, Object? Function(int, [Object?]))>[
      ('lists', nestedList),
      ('maps', nestedMap),
    ]) {
      test('a chain of $name: linear in its depth', () {
        micros(chain(500), chain(500));
        final small = micros(chain(2000), chain(2000));
        final large = micros(chain(16000), chain(16000));
        expect(
          large / max(small, 1),
          lessThan(30),
          reason: '2 000 levels: $small us, 16 000: $large us',
        );
      });
    }

    // Eight times the entries is eight times the work when the two arrays
    // are read side by side; finding the other array's key by its place,
    // or in the list of its keys, at every entry is 64 times.
    for (final (shape, wide) in <(String, Object? Function(int))>[
      ('list', (n) => [for (var i = 0; i < n; i++) i]),
      ('map', (n) => {for (var i = 0; i < n; i++) 'k$i': i}),
    ]) {
      for (final (name, equal) in <(String, bool Function(Object?, Object?))>[
        ('same', same),
        ('phpIdentical', phpIdentical),
        ('phpLooseEquals', phpLooseEquals),
      ]) {
        test('$name of a wide $shape: linear in its size', () {
          // Once at the size measured first, so that both are measured on
          // code as the VM has it after some thousands of entries.
          micros(wide(4000), wide(4000), equal);
          final small = micros(wide(4000), wide(4000), equal);
          final large = micros(wide(32000), wide(32000), equal);
          expect(
            // Under 5 ms the ratio is timer noise: linear either way.
            large < 5000 || large / max(small, 1) < 30,
            isTrue,
            reason: '4 000 entries: $small us, 32 000: $large us',
          );
        });
      }
    }
  });
}

/// Seeded random input values, and copies of them changed in one place.
final class _Trees {
  _Trees(int seed) : random = Random(seed);

  final Random random;

  static final List<Object> _objects = [DateTime.utc(2026), Object()];
  static const List<String> _names = ['a', 'b', '0', '1', '', 'a.b'];
  static const List<Object?> _keys = [0, 1, '0', '1', 'a', null, 1.5, true];

  // The leaves that equal themselves; one of each.
  static List<Object?> _plainLeaves() => [
    null,
    true,
    false,
    0,
    1,
    2,
    -1,
    1.0,
    0.0,
    -0.0,
    1.5,
    double.infinity,
    '',
    '0',
    '1',
    '1.0',
    ' 1',
    '1e0',
    'a',
    'A',
    'null',
    <Object?>[],
    <String, Object?>{},
    <Object?, Object?>{},
  ];

  /// One of each leaf: those above, NaN, an object and a record.
  static List<Object?> everyLeaf() => [
    ..._plainLeaves(),
    double.nan,
    _objects.first,
    (1, 'a'),
  ];

  // Whether the tree being built may hold a leaf that is not identical to
  // itself, or only by instance (NaN, a record, an object). One tree in
  // eight: with them everywhere, hardly two trees would be identical.
  bool _odd = false;

  Object? leaf() {
    if (_odd && random.nextInt(6) == 0) {
      return switch (random.nextInt(3)) {
        0 => double.nan,
        1 => _objects[random.nextInt(_objects.length)],
        _ => (1, 'a'),
      };
    }
    final leaves = _plainLeaves();
    return leaves[random.nextInt(leaves.length)];
  }

  /// A value up to 8 levels deep.
  Object? tree() {
    _odd = random.nextInt(8) == 0;
    return _node(0, 1 + random.nextInt(8));
  }

  Object? _node(int depth, int deepest) {
    if (depth >= deepest || random.nextInt(6) == 0) {
      return leaf();
    }
    final size = random.nextInt(8) == 0 ? 0 : 1 + random.nextInt(3);
    switch (random.nextInt(5)) {
      case 0 || 1:
        return <Object?>[
          for (var i = 0; i < size; i++) _node(depth + 1, deepest),
        ];
      case 2 || 3:
        return <String, Object?>{
          for (var i = 0; i < size; i++)
            _names[random.nextInt(_names.length)]: _node(depth + 1, deepest),
        };
      default:
        // Keys of several types, some of them the same text.
        return <Object?, Object?>{
          for (var i = 0; i < size; i++)
            _keys[random.nextInt(_keys.length)]: _node(depth + 1, deepest),
        };
    }
  }

  /// How many lists and maps that are not empty [value] is deep.
  static int depthOf(Object? value) => switch (value) {
    final List<Object?> list when list.isNotEmpty =>
      1 + list.fold(0, (int d, Object? v) => max(d, depthOf(v))),
    final Map<Object?, Object?> map when map.isNotEmpty =>
      1 + map.values.fold(0, (int d, Object? v) => max(d, depthOf(v))),
    _ => 0,
  };

  /// [value] in new lists and maps of the same types, keys in order.
  static Object? copy(Object? value) => switch (value) {
    final List<Object?> list => <Object?>[for (final item in list) copy(item)],
    final Map<Object?, Object?> map => _mapLike(map, [
      for (final MapEntry(:key, value: item) in map.entries)
        MapEntry(key, copy(item)),
    ]),
    _ => value,
  };

  // A map of [entries], with string keys where [like] has them.
  static Map<Object?, Object?> _mapLike(
    Map<Object?, Object?> like,
    Iterable<MapEntry<Object?, Object?>> entries,
  ) => like is Map<String, Object?> && entries.every((e) => e.key is String)
      ? <String, Object?>{for (final e in entries) e.key! as String: e.value}
      : <Object?, Object?>{for (final e in entries) e.key: e.value};

  /// A copy of [value] with one change, at any level of it.
  Object? changedSomewhere(Object? value) {
    if (value is List<Object?> && value.isNotEmpty && random.nextInt(4) != 0) {
      final at = random.nextInt(value.length);
      return <Object?>[
        for (var i = 0; i < value.length; i++)
          i == at ? changedSomewhere(value[i]) : copy(value[i]),
      ];
    }
    if (value is Map<Object?, Object?> &&
        value.isNotEmpty &&
        random.nextInt(4) != 0) {
      final at = random.nextInt(value.length);
      var i = 0;
      return _mapLike(value, [
        for (final MapEntry(:key, value: item) in value.entries)
          MapEntry(key, i++ == at ? changedSomewhere(item) : copy(item)),
      ]);
    }
    return _changed(value);
  }

  // [value] itself changed: an entry more or less, another order, a list
  // for a map, a leaf that is nearly the same.
  Object? _changed(Object? value) {
    switch (value) {
      case final List<Object?> list:
        final items = <Object?>[for (final item in list) copy(item)];
        return switch (random.nextInt(6)) {
          0 => items..add(leaf()),
          1 when items.isNotEmpty => items..removeLast(),
          2 => items.reversed.toList(),
          3 => <String, Object?>{
            for (var i = 0; i < items.length; i++) '$i': items[i],
          },
          4 => <Object?, Object?>{
            for (var i = 0; i < items.length; i++) i: items[i],
          },
          _ => leaf(),
        };
      case final Map<Object?, Object?> map:
        final entries = <MapEntry<Object?, Object?>>[
          for (final MapEntry(:key, value: item) in map.entries)
            MapEntry(key, copy(item)),
        ];
        switch (random.nextInt(7)) {
          case 0:
            return _mapLike(map, [...entries, MapEntry('z', leaf())]);
          case 1 when entries.isNotEmpty:
            return _mapLike(map, entries.sublist(1));
          case 2:
            return _mapLike(map, entries.reversed);
          case 3:
            // The same keys as text, of another type.
            return <Object?, Object?>{
              for (final e in entries)
                (switch (e.key) {
                  final String s => int.tryParse(s) ?? s,
                  final int n => '$n',
                  final other => other,
                }): e.value,
            };
          case 4:
            return <Object?>[for (final e in entries) e.value];
          case 5 when entries.length > 1:
            return _mapLike(map, [
              MapEntry(entries[0].key, entries[1].value),
              MapEntry(entries[1].key, entries[0].value),
              ...entries.skip(2),
            ]);
          default:
            return leaf();
        }
      default:
        return _near(value);
    }
  }

  // A leaf close to [value]: the same number of another type, the same
  // text in another case.
  Object? _near(Object? value) => switch (value) {
    null => random.nextBool() ? false : '',
    true => random.nextBool() ? 1 : '1',
    false => random.nextBool() ? null : 0,
    final int n => switch (random.nextInt(4)) {
      0 => n.toDouble(),
      1 => '$n',
      2 => n + 1,
      _ => n != 0,
    },
    final double d => switch (random.nextInt(3)) {
      0 => d.isFinite && d == d.truncateToDouble() ? d.toInt() : 0,
      1 => -d,
      _ => phpNumberString(d),
    },
    final String s => switch (random.nextInt(4)) {
      0 => phpNumeric(s) ?? '${s}x',
      1 => s == s.toUpperCase() ? s.toLowerCase() : s.toUpperCase(),
      2 => ' $s',
      _ => '${s}0',
    },
    _ => leaf(),
  };
}

/// `_phpIdentical` of `rules.dart` as it was before it kept its own stack
/// (at 98e00dbb), copied unchanged: the reference of the comparison for
/// `same`, `confirmed` and `different`. It calls itself for every level.
bool _rulesIdenticalBefore(Object? a, Object? b) => switch ((a, b)) {
  (null, null) => true,
  (final bool x, final bool y) => x == y,
  (final int x, final int y) => x == y,
  (final double x, final double y) => x == y,
  (final String x, final String y) => x == y,
  (final List<Object?> x, final List<Object?> y) =>
    x.length == y.length &&
        [for (var i = 0; i < x.length; i++) _rulesIdenticalBefore(x[i], y[i])]
            .every((same) => same),
  (final Map<Object?, Object?> x, final Map<Object?, Object?> y) =>
    x.length == y.length &&
        _sameKeyOrderBefore(x.keys, y.keys) &&
        x.keys.every((key) => _rulesIdenticalBefore(x[key], y[key])),
  _ => false,
};

bool _sameKeyOrderBefore(Iterable<Object?> a, Iterable<Object?> b) {
  final left = a.toList();
  final right = b.toList();
  for (var i = 0; i < left.length; i++) {
    if ('${left[i]}' != '${right[i]}') {
      return false;
    }
  }
  return true;
}

/// `phpIdentical` of `php_compare.dart` as it was at 98e00dbb, copied
/// unchanged, with the helpers it used.
bool _identicalBefore(Object? a, Object? b) => switch ((a, b)) {
  (null, null) => true,
  (final bool x, final bool y) => x == y,
  (final int x, final int y) => x == y,
  (final double x, final double y) => x == y,
  (final String x, final String y) => x == y,
  _ when _isArrayBefore(a) && _isArrayBefore(b) => () {
    final (x, y) = (_entriesBefore(a), _entriesBefore(b));
    final keys = x.keys.toList();
    return x.length == y.length &&
        keys.indexed.every(
          (e) =>
              y.keys.elementAt(e.$1) == e.$2 &&
              _identicalBefore(x[e.$2], y[e.$2]),
        );
  }(),
  _ => _isObjectBefore(a) && identical(a, b),
};

/// `phpLooseEquals` of `php_compare.dart` as it was at 98e00dbb, copied
/// unchanged.
bool _looseEqualsBefore(Object? a, Object? b) {
  if (a is bool || b is bool) {
    return phpTruthy(a) == phpTruthy(b);
  }
  if (a == null && b == null) {
    return true;
  }
  if (a == null || b == null) {
    final other = a ?? b;
    return other is String ? other.isEmpty : !phpTruthy(other);
  }
  if (a is num && b is num) {
    return phpNumbersEqual(a, b);
  }
  if (a is String && b is String) {
    final (x, y) = (phpNumeric(a), phpNumeric(b));
    return x != null && y != null ? phpNumbersEqual(x, y) : a == b;
  }
  if (a is num && b is String) {
    final y = phpNumeric(b);
    return y != null ? phpNumbersEqual(a, y) : phpNumberString(a) == b;
  }
  if (a is String && b is num) {
    return _looseEqualsBefore(b, a);
  }
  if (_isArrayBefore(a) && _isArrayBefore(b)) {
    final (x, y) = (_entriesBefore(a), _entriesBefore(b));
    return x.length == y.length &&
        x.keys.every((k) => y.containsKey(k) && _looseEqualsBefore(x[k], y[k]));
  }
  return _isObjectBefore(a) && identical(a, b);
}

bool _isArrayBefore(Object? value) =>
    value is List<Object?> || value is Map<Object?, Object?>;

bool _isObjectBefore(Object? value) =>
    value != null &&
    value is! bool &&
    value is! num &&
    value is! String &&
    value is! Record &&
    !_isArrayBefore(value);

Map<String, Object?> _entriesBefore(Object? array) => switch (array) {
  final List<Object?> list => {
    for (var i = 0; i < list.length; i++) '$i': list[i],
  },
  final Map<Object?, Object?> map => {
    for (final MapEntry(:key, :value) in map.entries) '$key': value,
  },
  _ => const {},
};

/// A list that fails the test once it has been read too often: a
/// comparison that goes round a cycle ends in an error, not in a loop
/// without end.
final class _BudgetList extends ListBase<Object?> {
  _BudgetList(this.items);

  final List<Object?> items;
  int _reads = 0;

  @override
  int get length => items.length;

  @override
  set length(int _) => throw UnsupportedError('fixed');

  @override
  Object? operator [](int index) {
    if (++_reads > 10000) {
      throw StateError('read $_reads times: went round a cycle');
    }
    return items[index];
  }

  @override
  void operator []=(int index, Object? value) =>
      throw UnsupportedError('fixed');
}

/// A map with the same budget of reads as [_BudgetList].
final class _BudgetMap extends MapBase<String, Object?> {
  _BudgetMap(this.entriesOf);

  final Map<String, Object?> entriesOf;
  int _reads = 0;

  @override
  bool get isEmpty => entriesOf.isEmpty;

  @override
  bool get isNotEmpty => entriesOf.isNotEmpty;

  @override
  int get length => entriesOf.length;

  @override
  Iterable<String> get keys {
    if (++_reads > 10000) {
      throw StateError('read $_reads times: went round a cycle');
    }
    return entriesOf.keys;
  }

  @override
  Object? operator [](Object? key) => entriesOf[key];

  @override
  void operator []=(String key, Object? value) =>
      throw UnsupportedError('fixed');

  @override
  void clear() => throw UnsupportedError('fixed');

  @override
  Object? remove(Object? key) => throw UnsupportedError('fixed');
}
