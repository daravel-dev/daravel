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
    test('is begun at once while fewer than eight are at work', () {
      worker.come(20);
      expect(worker.begun, _range(0, 8));
    });

    test('waits behind those that are in line', () async {
      worker
        ..waiting = 8
        ..come(1)
        ..waiting = 0
        ..come(1);
      expect(worker.begun, isEmpty);
      expect(await worker.turn(), [0, 1]);
      worker.come(1);
      expect(worker.begun, [0, 1, 2]);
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

    test('begins no more than eight when those at work were begun in another, '
        'whatever they do', () async {
      worker
        ..waiting = 8
        ..come(100);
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
        ..come(200);
      expect(await worker.turn(), _range(0, 58));
    });

    test('in which all were refused says nothing about the next', () async {
      worker
        ..waiting = 8
        ..refusal = 1100
        ..refuses = ((item) => item < 10)
        ..come(200);
      expect(await worker.turn(), _range(0, 5));
      expect(await worker.turn(), _range(5, 10));
      expect(await worker.turn(), _range(10, 18));
    });
  });

  group('when nobody is in line any more', () {
    test(
      'no more than eight may be at work, however quick they were',
      () async {
        worker.come(200);
        await worker.drain();
        worker.come(20);
        expect(worker.begun, _range(0, 208));
      },
    );

    test('fewer may be, if those were slow', () async {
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
      expect(worker.begun, _range(0, 48));
    });

    test('a turn has begun with the first of the next that come', () async {
      worker.come(20);
      await worker.drain();
      worker
        ..now += 1000 * _ms
        ..come(100);
      expect(await worker.turn(), hasLength(16));
    });
  });

  group('while the server is full', () {
    setUp(
      () => worker
        ..waiting = 8
        ..limit = 8
        ..refuses = ((_) => worker.isFull),
    );

    test('nobody is begun; if it still is in the next turn, all are given up '
        'to be refused', () async {
      worker.come(100);
      expect(worker.begun, isEmpty);
      expect(await worker.turn(), hasLength(100));
      worker
        ..waiting = 0
        ..come(1);
      expect(worker.begun, hasLength(101));
    });

    test('those that came before it was wait for one more turn', () async {
      worker
        ..waiting = 5
        ..come(10);
      expect(worker.begun, _range(0, 3));
      worker.waiting = 6;
      expect(await worker.turn(), [3, 4]);
      expect(await worker.turn(), [5, 6]);
    });

    test('refusals take no more than 5 ms of a turn either', () async {
      worker
        ..refusal = 600
        ..come(100);
      expect(await worker.turn(), hasLength(9));
      expect(await worker.turn(), hasLength(9));
      // Those that are still in line have their turn if there is room by then.
      worker.waiting = 7;
      expect(await worker.turn(), [18]);
    });
  });

  test('one that fails keeps nobody from their turn', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      worker
        ..waiting = 8
        ..fails = 1
        ..come(4);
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
        return true;
      },
      isFull: () => false,
      zone: () => zone,
    );
    expect(line.holds(8, 0), isTrue);
    line.add(1);
    await pumpEventQueue(times: 2);
    expect(seen, [true]);
  });
}

List<int> _range(int from, int to) => [for (var n = from; n < to; n++) n];

/// Begins whoever comes, or has their turn. All times are in microseconds.
final class _Worker {
  late final LoopLine<int> line = LoopLine(
    begin: _begin,
    isFull: () => isFull,
    zone: () => Zone.current,
    clock: () => now,
  );

  int now = 0;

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

  /// Who is refused, and what that takes.
  bool Function(int item) refuses = (_) => false;
  int refusal = 0;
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

  bool _begin(int item, int nowUs) {
    expect(nowUs, now);
    begun.add(item);
    if (item == fails) {
      throw StateError('$item');
    }
    if (refuses(item)) {
      now += refusal;
      return false;
    }
    now += first;
    if (isDone) {
      return false;
    }
    _working++;
    scheduleMicrotask(() {
      now += later;
      _working--;
    });
    return true;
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
