import 'dart:async';
import 'dart:io';

import 'package:test/test.dart' hide addTearDown, printOnFailure;

import 'in_time.dart';
import 'side_by_side.dart';

/// [sideBySide] hides nothing that a `test` of each case would show.
void main() {
  Future<List<String>> run(
    void Function(Cases cases) declare, {
    int atOnce = 8,
    Duration limit = const Duration(seconds: 30),
    Duration hangs = const Duration(minutes: 1),
  }) => runCases(Cases.of(declare), atOnce: atOnce, limit: limit, hangs: hangs);

  test('cases run beside each other, as many as were asked for, and all of '
      'them', () async {
    var now = 0, most = 0, ended = 0;
    final failed = await run(atOnce: 3, (cases) {
      for (var i = 0; i < 9; i++) {
        cases.test('$i', () async {
          most = most < ++now ? now : most;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          now--;
          ended++;
        });
      }
    });
    expect(failed, isEmpty);
    expect((most, ended), (3, 9));
  });

  test('each has the variables of the function that declares it for '
      'itself', () async {
    final seen = <List<int>>[];
    await run((cases) {
      final own = <int>[];
      for (var i = 0; i < 3; i++) {
        cases.test('$i', () async {
          own.add(i);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          seen.add(own);
        });
      }
    });
    expect(seen, [
      [0],
      [1],
      [2],
    ]);
  });

  test('each that failed is told by name, with what it said, and the others '
      'run on', () async {
    var ended = false;
    final elsewhere = Platform.isWindows ? '!windows' : 'windows';
    final failed = await run((cases) {
      final Cases(:test) = cases;
      test('expects', () {
        printOnFailure('said by the first');
        expect(1, 2);
      });
      test('throws later', () async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        throw StateError('later');
      });
      test('uncaught', () async {
        Timer.run(() => throw StateError('nobody waits for it'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      test('expects a future', () async {
        await expectLater(Future<int>.value(1), completion(2));
      });
      test('skipped', () => fail('it ran'), skip: 'not here');
      test('elsewhere', () => fail('it ran'), testOn: elsewhere);
      cases.group('a group that is not here', skip: 'not here', () {
        test('of it', () => fail('it ran'));
        cases.group('and one in it', () {
          test('of that', () => fail('it ran'));
        });
      });
      test('passes', () async {
        printOnFailure('said by the last');
        await Future<void>.delayed(const Duration(milliseconds: 40));
        ended = true;
      });
    });
    expect(failed, [
      allOf(contains('--- expects\n'), contains('said by the first')),
      allOf(contains('--- throws later'), contains('Bad state: later')),
      allOf(contains('--- uncaught'), contains('nobody waits for it')),
      allOf(contains('--- expects a future'), contains('<2>')),
    ]);
    expect(failed.join(), isNot(contains('said by the last')));
    expect(ended, isTrue);
  });

  test('what is set up and torn down has the order it has in a test, also '
      'after a failure, and one that fails is a failure', () async {
    final order = <String>[];
    final failed = await run(atOnce: 1, (cases) {
      final Cases(:test, :group, :setUp, :tearDown) = cases;
      tearDown(() => order.add('down'));
      setUp(() => order.add('up'));
      group('group', () {
        setUp(() => order.add('inner up'));
        tearDown(() => order.add('inner down 1'));
        tearDown(() => order.add('inner down 2'));
        test('one', () {
          addTearDown(() => order.add('added 1'));
          addTearDown(() => throw StateError('added 2'));
          fail('the body');
        });
      });
      test('two', () => order.add('two'));
    });
    expect(order, [
      ...['up', 'inner up'],
      ...['added 1', 'inner down 2', 'inner down 1', 'down'],
      ...['up', 'two', 'down'],
    ]);
    expect(
      failed.single,
      allOf(
        contains('--- group one'),
        contains('the body'),
        contains('Bad state: added 2'),
      ),
    );
  });

  test('a body does not run when what sets it up fails', () async {
    var ran = false;
    final failed = await run((cases) {
      cases
        ..setUp(() => throw StateError('no server'))
        ..test('one', () => ran = true);
    });
    expect(failed.single, contains('no server'));
    expect(ran, isFalse);
  });

  test('one that hangs is told, and torn down', () async {
    var down = false;
    final failed = await run(
      hangs: const Duration(milliseconds: 50),
      (cases) => cases.test('hangs', () {
        addTearDown(() => down = true);
        return Completer<void>().future;
      }),
    );
    expect(failed.single, contains('has not ended after'));
    expect(down, isTrue);
  });

  test('one that misses its time beside the others is timed again by itself, '
      'and fails if it misses it there', () async {
    var now = 0;
    final besides = <String, List<int>>{'busy': [], 'slow': []};
    Miss missed() => (by: const Duration(hours: 1), what: 'an hour late');
    final failed = await run((cases) {
      for (final MapEntry(key: name, value: beside) in besides.entries) {
        cases.timed(name, () async {
          now++;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          beside.add(--now);
          return name == 'slow' || beside.length == 1 ? missed() : null;
        });
      }
      cases.timed('expects', () async {
        expect(1, 2);
        return missed();
      });
    });
    expect(besides, {
      'busy': [1, 0],
      'slow': [0, 0],
    });
    expect(failed, [
      allOf(startsWith('--- slow\n'), contains('an hour late')),
      allOf(startsWith('--- expects\n'), contains('Expected: <2>')),
    ]);
  });

  test('one that took longer than a test may is run again by itself, and fails '
      'if it does there', () async {
    final runs = <String, int>{'busy': 0, 'slow': 0, 'has more time': 0};
    final failed = await run(limit: const Duration(milliseconds: 100), (cases) {
      Future<void> takes(String name, {bool always = true}) async {
        final again = runs.update(name, (times) => times + 1) > 1;
        await Future<void>.delayed(
          Duration(milliseconds: again && !always ? 0 : 200),
        );
      }

      cases
        ..test('busy', () => takes('busy', always: false))
        ..test('slow', () => takes('slow'))
        ..test(
          'has more time',
          () => takes('has more time'),
          timeout: const Timeout(Duration(minutes: 1)),
        );
    });
    expect(runs, {'busy': 2, 'slow': 2, 'has more time': 1});
    expect(failed.single, allOf(startsWith('--- slow'), contains('not ended')));
  });

  test('two cases of one name are refused, unless their groups differ', () {
    Cases.of((cases) {
      final Cases(:test, :group) = cases;
      test('one', () {});
      expect(() => test('one', () {}), throwsArgumentError);
      group('two', () => test('one', () {}));
      expect(() => test('two one', () {}), throwsArgumentError);
    });
  });
}
