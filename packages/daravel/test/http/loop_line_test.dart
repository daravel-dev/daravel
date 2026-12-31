/// The line for the event loop by itself: who is begun in which turn. The
/// clock moves only when the work of the test does.
library;

import 'dart:async';

import 'package:daravel/src/http/loop_line.dart';
import 'package:test/test.dart';

const int _ms = 1000;

void main() {
  late _Worker worker;
  setUp(() => worker = _Worker());

  group('who comes', () {
    test('is begun at once while fewer than eight have been in this '
        'turn', () {
      worker.come(20);
      expect(worker.begun, _range(0, 8));
    });

    test('waits for none of those that were begun in another', () {
      worker
        ..waiting = 100
        ..come(20);
      expect(worker.begun, _range(0, 8));
    });

    test('waits behind those that are in line', () async {
      worker.come(9);
      await worker.microtasks();
      worker.come(1);
      expect(worker.begun, _range(0, 8));
      expect(await worker.turn(), [8, 9]);
      worker.come(1);
      expect(worker.begun, _range(0, 11));
    });

    test('waits for the next turn when this one has lasted for 5 ms', () async {
      worker
        ..now = 7 * _ms
        ..first = 5 * _ms - 1
        ..isDone = true
        ..come(5);
      expect(worker.begun, [0, 1]);
      expect(await worker.turn(), [2, 3]);
      expect(await worker.turn(), [4]);
      // Those of another turn have 5 ms of their own.
      worker
        ..first = 5 * _ms
        ..come(2);
      expect(worker.begun, _range(0, 6));
    });
  });

  group('a turn', () {
    test('begins twice as many while two such turns would fit, up to 64, in '
        'the order they came', () async {
      worker.come(300);
      final turns = [for (var n = 0; n < 5; n++) await worker.turn()];
      expect(turns.map((turn) => turn.length), [16, 32, 64, 64, 64]);
      expect(worker.begun, _range(0, 248));
    });

    test('begins eight when nobody was in the last, whatever took it so '
        'long', () async {
      worker
        ..waiting = 8
        ..wait(100)
        ..now += 100 * _ms;
      expect(await worker.turn(), hasLength(8));
      expect(await worker.turn(), hasLength(16));
    });

    test('begins as many as were done in 5 ms of the last', () async {
      worker
        ..later = _ms
        ..come(100);
      expect(await worker.turn(), hasLength(5));
      expect(await worker.turn(), hasLength(5));
      // Three milliseconds: twice as many would not fit.
      worker.later = 600;
      expect(await worker.turn(), hasLength(5));
      expect(await worker.turn(), hasLength(5));
      // Two.
      worker.later = 400;
      expect(await worker.turn(), hasLength(5));
      expect(await worker.turn(), hasLength(10));
      expect(await worker.turn(), hasLength(10));
    });

    test('begins up to 256 where it is a large one, or as many as are done in '
        '10 ms', () async {
      worker = _Worker(size: .large)..come(1000);
      final turns = [for (var n = 0; n < 6; n++) await worker.turn()];
      expect(turns.map((turn) => turn.length), [16, 32, 64, 128, 256, 256]);
      worker = _Worker(size: .large)
        ..first = _ms
        ..isDone = true
        ..come(100);
      expect(worker.begun, hasLength(10));
      expect(await worker.turn(), hasLength(10));
    });

    test('begins fewer than the last, if that was too long at all', () async {
      worker
        ..later = 900
        ..come(100);
      expect(await worker.turn(), hasLength(5));
    });

    test('begins one that takes longer than a turn', () async {
      worker
        ..later = 100 * _ms
        ..come(20);
      expect(await worker.turn(), hasLength(1));
      expect(await worker.turn(), hasLength(1));
    });

    test('ends after 5 ms of work that waits for nothing', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(100);
      expect(worker.begun, hasLength(5));
      expect(await worker.turn(), hasLength(5));
      expect(await worker.turn(), hasLength(5));
    });

    test('that was cut short says nothing about a larger one', () async {
      worker
        ..limit = 2
        ..come(100);
      expect(worker.begun, hasLength(2));
      expect(await worker.turn(), hasLength(2));
      worker.limit = null;
      expect(await worker.turn(), hasLength(8));
      expect(await worker.turn(), hasLength(16));
    });

    test('does not count those that are refused', () async {
      worker
        ..waiting = 8
        ..refuses = ((item) => item < 50)
        ..wait(200);
      expect(await worker.turn(), _range(0, 58));
    });

    test('in which all were refused says nothing about the next', () async {
      worker
        ..waiting = 8
        ..refusal = 1100
        ..refuses = ((item) => item < 10)
        ..wait(200);
      expect(await worker.turn(), _range(0, 5));
      expect(await worker.turn(), _range(5, 10));
      expect(await worker.turn(), _range(10, 18));
    });
  });

  group('when nobody is in line any more', () {
    test('as many are begun at once as fitted into a turn, for a second '
        'more', () async {
      worker.come(200);
      await worker.drain();
      worker.now += 1000 * _ms;
      worker.come(100);
      expect(worker.begun, _range(0, 264));
      await worker.drain();
      worker.now += 1000 * _ms + 1;
      worker.come(100);
      expect(worker.begun, _range(0, 308));
    });

    test('those that wait in the next line have the same', () async {
      worker.come(200);
      await worker.drain();
      worker.wait(100);
      expect(await worker.turn(), hasLength(64));
      await worker.drain();
      worker
        ..now += 1000 * _ms + 1
        ..wait(100);
      expect(await worker.turn(), hasLength(8));
    });

    test('they are fewer, if those were slow', () async {
      worker
        ..later = 2 * _ms
        ..come(20);
      await worker.drain();
      worker.come(20);
      expect(worker.begun, _range(0, 22));
    });

    test('and more again, once others were quick', () async {
      worker
        ..later = 2 * _ms
        ..come(20);
      await worker.drain();
      worker
        ..later = 0
        ..come(20);
      expect(worker.begun, _range(0, 22));
      expect(await worker.turn(), hasLength(4));
      expect(await worker.turn(), hasLength(8));
      await worker.drain();
      worker.come(20);
      expect(worker.begun, _range(0, 56));
    });

    test('a turn has begun with the first of the next that come', () async {
      worker.come(20);
      await worker.drain();
      worker
        ..now += 900 * _ms
        ..come(100);
      expect(worker.begun, _range(0, 36));
      expect(await worker.turn(), hasLength(32));
    });
  });

  group('a turn that leaves nobody in line', () {
    test('says how many the next may begin, if they were eight', () async {
      worker
        ..later = 2 * _ms
        ..come(8);
      await worker.turn();
      worker.come(8);
      expect(worker.begun, _range(0, 10));
    });

    test('says nothing if they were seven', () async {
      worker
        ..later = 2 * _ms
        ..come(7);
      await worker.turn();
      worker.come(9);
      expect(worker.begun, _range(0, 15));
    });

    test('nor if they were done as they were begun', () async {
      worker
        ..first = 500
        ..isDone = true
        ..come(8);
      await worker.turn();
      worker
        ..first = 0
        ..isDone = false
        ..come(10);
      expect(worker.begun, _range(0, 16));
    });

    test('says so as well where it was the last of a line', () async {
      worker.come(8 + 16 + 32 + 64);
      for (var n = 0; n < 3; n++) {
        await worker.turn();
      }
      expect(worker.begun, _range(0, 120));
      worker.now += 80 * _ms;
      await worker.turn();
      worker.come(8);
      expect(worker.begun, _range(0, 124));
    });

    test('and that all of a batch fit', () async {
      worker.come(64);
      await worker.drain();
      for (var batch = 1; batch < 5; batch++) {
        worker
          ..later = 70
          ..come(64);
        expect(worker.begun, _range(0, (batch + 1) * 64));
        await worker.turn();
      }
    });
  });

  group('how long the line will take', () {
    test('is what those in the last turns took, for each of them', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(100);
      expect(worker.aheadUs, 0, reason: 'nobody knows yet');
      await worker.turn();
      await worker.turn();
      expect(worker.line.length, 85);
      expect(worker.aheadUs, 85 * _ms);
    });

    test('is told anew in each turn, once, and with who comes '
        'meanwhile', () async {
      var asked = 0;
      worker
        ..first = _ms
        ..isDone = true
        ..isLost = ((_, _) {
          asked++;
          return false;
        })
        ..come(100);
      await worker.turn();
      await worker.turn();
      expect(asked, 0);
      expect(worker.aheadUs, 85 * _ms);
      worker.wait(5);
      expect(worker.aheadUs, 90 * _ms);
      worker.now += 2 * _ms;
      expect(worker.aheadUs, 88 * _ms);
      expect(asked, 90);
      await worker.turn();
      expect(worker.line.length, 85);
      expect(worker.aheadUs, greaterThan(85 * _ms));
      expect(asked, 175);
    });

    test('is not told to the end when it is long enough before', () async {
      var asked = 0;
      worker
        ..first = _ms
        ..isDone = true
        ..isLost = ((_, _) {
          asked++;
          return false;
        })
        ..come(1000);
      expect(worker.takesLonger(0), isFalse, reason: 'nobody knows yet');
      await worker.turn();
      await worker.turn();
      expect(worker.takesLonger(50 * _ms), isTrue);
      expect(asked, 51);
      expect(worker.takesLonger(20 * _ms), isTrue);
      expect(asked, 51);
      expect(worker.takesLonger(100 * _ms), isTrue);
      expect(asked, 101);
      expect(worker.line.length, 985);
      expect(worker.takesLonger(985 * _ms), isFalse);
      expect(asked, 985);
      worker.wait(1);
      expect(worker.takesLonger(985 * _ms), isTrue);
      expect(worker.aheadUs, 986 * _ms);
      expect(asked, 986);
    });

    test(
      'is that of refusals alone while nobody else has had a turn',
      () async {
        worker
          ..refuses = ((_) => true)
          ..isLost = ((_, _) => true)
          ..refusal = 100
          ..wait(1000);
        await worker.turn();
        expect(worker.aheadUs, 0, reason: 'nobody knows yet');
        await worker.turn();
        expect(worker.line.length, 900);
        expect(worker.aheadUs, 900 * 100);
      },
    );

    test('is what the last ones took that were let in, however long ago that '
        'was and whatever the loop did since', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..wait(100);
      await worker.turn();
      await worker.turn();
      expect(worker.line.length, 90);
      worker
        ..refuses = ((_) => true)
        ..refusal = _ms;
      await worker.turn();
      worker.now += 5 * _ms;
      await worker.turn();
      expect(worker.line.length, 80);
      expect(worker.aheadUs, 80 * _ms);
    });

    test('counts all that the event loop does meanwhile', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(100);
      for (var turns = 0; turns < 4; turns++) {
        await worker.turn();
        worker.now += 5 * _ms;
      }
      expect(worker.line.length, 75);
      expect(worker.aheadUs, 75 * 2 * _ms);
    });

    test('counts what those do that wait for something first', () async {
      worker
        ..later = _ms
        ..come(100);
      await worker.turn();
      await worker.turn();
      expect(worker.line.length, 82);
      expect(worker.aheadUs, 82 * _ms);
    });

    test('counts who will be refused for what that took', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(1000);
      for (var turns = 0; turns < 4; turns++) {
        await worker.turn();
      }
      worker
        ..refuses = ((item) => item < 500)
        ..isLost = ((item, _) => item < 500)
        ..refusal = 100;
      expect(await worker.turn(), hasLength(50));
      expect(await worker.turn(), hasLength(50));
      expect(worker.line.length, 875);
      expect(worker.aheadUs, 375 * 100 + 500 * _ms);
    });

    test('does not count that for those between them that are not', () async {
      // One of six is served.
      worker
        ..first = 500
        ..isDone = true
        ..refuses = ((item) => item % 6 != 0)
        ..isLost = ((item, _) => item % 6 != 0)
        ..refusal = 100
        ..come(1000);
      for (var turns = 0; turns < 4; turns++) {
        await worker.turn();
      }
      expect(
        worker.aheadUs,
        closeTo(worker.line.length * (500 + 5 * 100) / 6, _ms),
      );
    });

    test('counts nobody who will be refused by the time their turn '
        'comes', () async {
      final since = worker.now;
      worker
        ..first = _ms
        ..isDone = true
        ..isLost = ((_, atUs) => atUs - since > 50 * _ms)
        ..come(100);
      await worker.turn();
      await worker.turn();
      expect(worker.now - since, 15 * _ms);
      expect(worker.line.length, 85);
      expect(worker.aheadUs, 36 * _ms);
      // Nor of those that come after they were counted.
      worker.wait(1);
      expect(worker.aheadUs, 36 * _ms);
    });

    test('follows them soon', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(1000);
      for (var turns = 0; turns < 10; turns++) {
        await worker.turn();
      }
      worker.first = 100;
      for (var turns = 0; turns < 8; turns++) {
        await worker.turn();
      }
      expect(
        worker.aheadUs,
        inInclusiveRange(worker.line.length * 100, worker.line.length * 115),
      );
    });

    test('does not count the time in which nobody was in it', () async {
      worker
        ..first = _ms
        ..isDone = true
        ..come(20);
      await worker.drain();
      expect(worker.aheadUs, 0);
      worker.now += 100 * _ms;
      worker.wait(20);
      expect(worker.aheadUs, 20 * _ms, reason: 'as in the last one');
      await worker.turn();
      expect(worker.aheadUs, 15 * _ms);
    });
  });

  group('a server that is full', () {
    setUp(
      () => worker
        ..waiting = 5
        ..limit = 8
        ..refuses = ((_) => worker.isFull),
    );

    test('refuses who comes, at once', () async {
      worker
        ..waiting = 8
        ..come(100);
      expect(worker.begun, _range(0, 100));
      expect(worker.line.isNotEmpty, isFalse);
      worker.come(1);
      expect(worker.begun, _range(0, 101), reason: 'in the same turn');
      await worker.microtasks();
      worker
        ..waiting = 7
        ..come(2);
      expect(worker.begun, _range(0, 102));
    });

    test('has one more turn for those that came with the ones it is full '
        'of', () async {
      worker.come(10);
      expect(worker.begun, _range(0, 3));
      worker.waiting = 6;
      expect(await worker.turn(), [3, 4]);
      expect(await worker.turn(), [5, 6]);
    });

    test('and if it still is by then, gives them all up to be '
        'refused', () async {
      worker.come(100);
      worker.waiting = 8;
      expect(await worker.turn(), _range(3, 100));
      worker
        ..waiting = 0
        ..come(1);
      expect(worker.begun, _range(0, 101));
    });

    test('refuses who comes later before them', () async {
      worker.come(10);
      await worker.microtasks();
      worker
        ..waiting = 8
        ..come(2);
      expect(worker.begun, [0, 1, 2, 10, 11]);
      worker.waiting = 6;
      expect(await worker.turn(), [3, 4]);
    });

    test('takes no more than 5 ms of a turn for refusals either', () async {
      worker
        ..refusal = 600
        ..come(100);
      worker.waiting = 8;
      expect(await worker.turn(), hasLength(9));
      expect(await worker.turn(), hasLength(9));
      // Those that are still in line have their turn if there is room by then.
      worker.waiting = 7;
      expect(await worker.turn(), [21]);
    });
  });

  test('one that fails keeps nobody from their turn', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      worker
        ..fails = 1
        ..wait(4);
      expect(await worker.turn(), [0, 1]);
      expect(await worker.turn(), [2, 3]);
    }, (error, _) => errors.add(error));
    expect(errors, [isA<StateError>()]);
  });

  test('its turns are in the zone it is given', () async {
    final zone = Zone.current.fork(zoneValues: {#own: true});
    final seen = <Object?>[];
    final line = LoopLine<int>(
      begin: (_, _) {
        seen.add(Zone.current[#own]);
        return .atWork;
      },
      isFull: () => false,
      zone: () => zone,
    );
    line.add(1);
    await pumpEventQueue(times: 2);
    expect(seen, [true]);
  });
}

List<int> _range(int from, int to) => [for (var n = from; n < to; n++) n];

/// Begins whoever comes, or has their turn. All times are in microseconds.
final class _Worker {
  _Worker({TurnSize? size}) {
    if (size != null) {
      line.size = size;
    }
  }

  late final LoopLine<int> line = LoopLine(
    begin: _begin,
    isFull: () => isFull,
    isLost: (item, atUs) => isLost(item, atUs),
    zone: () => Zone.current,
    clock: () => now,
  );

  /// The clock has gone on for a while before the first of them comes.
  int now = 10000 * _ms;

  /// What each does before it waits for anything, and after an `await`.
  int first = 0;
  int later = 0;

  /// Whether they wait for nothing: done as they are begun.
  bool isDone = false;

  /// How many are at work that wait for a database, say: they were begun
  /// long ago.
  int waiting = 0;
  int _working = 0;

  /// Full with so many at work.
  int? limit;
  bool get isFull => waiting + _working >= (limit ?? 1 << 30);

  /// Who is refused, and what that takes, and who is known to be if their
  /// turn comes then.
  bool Function(int item) refuses = (_) => false;
  int refusal = 0;
  bool Function(int item, int atUs) isLost = (_, _) => false;

  int get aheadUs => line.aheadUs(now);
  bool takesLonger(int thanUs) => line.takesLonger(now, thanUs: thanUs);
  int? fails;

  /// Those that were begun or refused.
  final List<int> begun = [];
  int _come = 0;

  void come(int count) {
    for (var n = 0; n < count; n++) {
      final item = _come++;
      if (line.holds(waiting + _working, now)) {
        line.add(item);
      } else {
        _begin(item, now);
      }
    }
  }

  /// [count] come while the event loop is behind.
  void wait(int count) {
    for (var n = 0; n < count; n++) {
      line.add(_come++);
    }
  }

  LoopTurn _begin(int item, int nowUs) {
    expect(nowUs, now);
    begun.add(item);
    if (item == fails) {
      throw StateError('$item');
    }
    if (refuses(item)) {
      now += refusal;
      return .refused;
    }
    now += first;
    if (isDone) {
      return .done;
    }
    _working++;
    scheduleMicrotask(() {
      now += later;
      _working--;
    });
    return .atWork;
  }

  /// What follows from this turn of the event loop, and not the next one.
  Future<void> microtasks() async {
    for (var n = 0; n < 200; n++) {
      await null;
    }
  }

  /// Those begun or refused in the next turn of the event loop.
  Future<List<int>> turn() async {
    final before = begun.length;
    await Future<void>.delayed(Duration.zero);
    return begun.sublist(before);
  }

  /// Until nobody is in line, and what follows from the last of them.
  Future<void> drain() async {
    while (begun.length < _come) {
      await turn();
    }
    await turn();
  }
}
