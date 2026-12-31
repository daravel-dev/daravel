/// The line of those who are refused, by itself: who is told when. The clock
/// moves only when somebody is told, or when the test says so.
library;

import 'dart:async';

import 'package:daravel/src/http/refusal_line.dart';
import 'package:test/test.dart';

const int _ms = 1000;

void main() {
  late _Worker worker;
  setUp(() => worker = _Worker());

  group('who is refused', () {
    test('is told at once', () {
      worker.refuse(1);
      expect(worker.told, [0]);
      expect(worker.line.length, 0);
      expect(worker.turns, isEmpty);
    });

    test('waits once telling the others has taken what there was for it, in '
        'the order they came', () {
      // Each counts three times the 100 µs it takes, and 100 have gone by.
      worker.refuse(35);
      expect(worker.told, _range(0, 25));
      expect(worker.line.length, 10);
      worker.now += 100 * _ms;
      worker.refuse(1);
      expect(worker.line.length, 11);
      worker.turn();
      expect(worker.told, _range(0, 36));
      expect(worker.line.length, 0);
      expect(worker.turns, isEmpty);
    });

    test('is told in turns of the event loop of their own, as there is time '
        'for it again', () {
      worker.refuse(43);
      expect(worker.told, hasLength(25));
      final told = <int>[];
      while (worker.turns.isNotEmpty) {
        expect(worker.turns, hasLength(1));
        worker.turn();
        told.add(worker.told.length);
      }
      // A millisecond is enough for five.
      expect(told, [30, 35, 40, 43]);
    });

    test('finds no more than 5 ms saved up', () {
      worker
        ..refuse(1)
        ..now += 10000 * _ms
        ..refuse(60);
      expect(worker.told, hasLength(1 + 25));
    });

    test('finds 10 ms where a turn is a large one', () {
      worker
        ..line.size = .large
        ..refuse(1)
        ..now += 10000 * _ms
        ..refuse(60);
      expect(worker.told, hasLength(1 + 50));
      worker
        ..now += 10000 * _ms
        ..turn();
      expect(worker.told, hasLength(61));
    });

    test('counts for 25 µs at least, whatever is seen here of what it '
        'costs', () {
      worker
        ..cost = 2
        ..refuse(300);
      // Of which 2 have gone by.
      expect(worker.told, hasLength((5 * _ms / 23).ceil()));
    });

    test('does not pay for what held up the worker while another was '
        'told', () {
      worker
        ..cost = 300 * _ms
        ..refuse(1)
        ..cost = 100
        ..refuse(1);
      expect(worker.told, [0, 1]);
    });

    test('is told as fast as turns of 5 ms allow once it has waited for a '
        'second and a half', () {
      // As many are here as before: they were in line until now.
      worker
        ..look(refused: 1, grown: 3000)
        ..fall()
        ..told.clear()
        .._present = 0
        ..refuse(3000);
      final since = worker.now;
      var inTime = 0;
      while (worker.line.length > 0) {
        final before = worker.now + _ms;
        worker.turn();
        expect(worker.now - before, lessThanOrEqualTo(5 * _ms));
        if (worker.now - since < 1500 * _ms) {
          inTime = worker.told.length;
        }
      }
      // A sixth of the time, a third of it for telling them.
      expect(inTime, inInclusiveRange(830, 900));
      expect(
        worker.now - since,
        inInclusiveRange(1500 * _ms, 1500 * _ms + 2200 * 6 * _ms ~/ 50),
      );
    });
  });

  group('the time there is for it', () {
    // The first look, which has nothing to compare with.
    setUp(() => worker.look(refused: 1));

    test('is all of it at first', () => expect(worker.line.share, 1));

    test('is a fifth less every 100 ms while as many are here as before, '
        'down to a sixth', () {
      worker.look(refused: 100);
      expect(worker.line.share, closeTo(.8, 1e-9));
      worker.look(refused: 100);
      expect(worker.line.share, closeTo(.64, 1e-9));
      worker.fall();
      expect(worker.line.share, 1 / 6);
    });

    test('stays as it is for so long', () {
      worker
        ..cost = 0
        ..now += 100 * _ms - 1
        ..refuse(1);
      expect(worker.line.share, 1);
      worker
        ..now += 1
        ..refuse(1);
      expect(worker.line.share, closeTo(.8, 1e-9));
    });

    test('is all of it when more are here than can have come back: than there '
        'were, and those who had left in the 200 ms before that', () {
      worker
        ..fall()
        ..look(refused: 100, served: 30)
        ..look(refused: 100, served: 5)
        // 100 were told each time, too.
        ..look(refused: 100, grown: 235);
      expect(worker.line.share, 1 / 6);
      worker.look(refused: 100, grown: 1);
      expect(worker.line.share, 1);
    });

    test('is so again only with as many more', () {
      worker
        ..fall()
        ..look(refused: 100, grown: 201);
      expect(worker.line.share, 1);
      worker
        ..fall()
        ..look(refused: 100, grown: 200);
      expect(worker.line.share, 1 / 6);
      worker.look(refused: 100, grown: 1);
      expect(worker.line.share, 1);
    });

    test('is not while they come and go together, as clients do that wait for '
        'a moment before they come again', () {
      worker
        ..look(refused: 150, grown: 1000)
        ..fall();
      for (var n = 0; n < 10; n++) {
        worker
          ..look(refused: 150, served: 20, grown: -170)
          ..look(refused: 70, grown: 170);
        expect(worker.line.share, 1 / 6);
      }
    });

    test('stays as it is while the number falls by more than a twentieth of '
        'them, and some still wait', () {
      worker
        ..fall()
        ..hold(10)
        ..look(refused: 100, grown: 1000);
      expect(worker.line.share, 1);
      worker.look(refused: 100, grown: -6);
      expect(worker.line.share, 1);
      worker.look(refused: 100, grown: -5);
      expect(worker.line.share, closeTo(.8, 1e-9));
    });

    test('is less while the number falls and nobody waits', () {
      worker
        ..fall()
        ..look(refused: 100, grown: 1000)
        ..look(refused: 100, grown: -50);
      expect(worker.line.share, closeTo(.8, 1e-9));
    });

    test('is all of it again when nobody was refused for a while', () {
      worker
        ..fall()
        ..cost = 0
        ..now += 400 * _ms
        ..refuse(1);
      expect(worker.line.share, 1 / 6);
      worker
        ..now += 400 * _ms + 1
        ..refuse(1);
      expect(worker.line.share, 1);
    });

    test('is so then as soon as one more is here: who had left before that '
        'does not come back', () {
      worker
        ..look(refused: 100, served: 500)
        ..look(refused: 100, served: 500)
        ..look(refused: 1, after: 401)
        ..look(refused: 1, grown: 1);
      expect(worker.line.share, 1);
    });

    test('counts those who wait to be told among the ones that are here, and '
        'is looked at in their turns too', () {
      worker
        ..fall()
        ..hold(201)
        ..now += 100 * _ms
        ..turn();
      expect(worker.line.share, 1);
    });
  });

  group('when the server stops', () {
    test('who comes is told at once, and those that wait in the next turns, '
        'of 5 ms each', () {
      worker
        ..fall()
        ..hold(120);
      final waiting = _range(worker.refused - 120, worker.refused);
      worker
        ..told.clear()
        ..line.stop()
        ..refuse(100);
      expect(worker.told, _range(waiting.last + 1, waiting.last + 101));
      worker
        ..told.clear()
        ..turn();
      expect(worker.told, waiting.take(50));
      worker
        ..turn()
        ..turn();
      expect(worker.told, waiting);
      expect(worker.turns, isEmpty);
    });

    test('all that are left can be told at once', () {
      worker.refuse(70);
      expect(worker.told, hasLength(25));
      worker.line
        ..stop()
        ..tellAll();
      expect(worker.told, _range(0, 70));
      worker.turn();
      expect(worker.told, _range(0, 70));
      expect(worker.turns, isEmpty);
    });
  });

  test('one that cannot be told keeps nobody else waiting', () {
    worker.refuse(25);
    worker.line.add(() => throw StateError('gone'));
    worker
      ..refuse(5)
      ..now += 100 * _ms;
    worker.turn();
    expect(worker.errors, [isStateError]);
    worker.turn();
    expect(worker.told, _range(0, 30));
  });

  test('nor does it when all that are left are told', () {
    worker.refuse(25);
    worker.line.add(() => throw StateError('gone'));
    worker.refuse(5);
    worker.line
      ..stop()
      ..tellAll();
    expect(worker.errors, [isStateError]);
    expect(worker.told, _range(0, 30));
  });
}

List<int> _range(int from, int to) => [for (var n = from; n < to; n++) n];

/// Refuses requests, and runs the turns of the event loop that the line asks
/// for.
final class _Worker {
  int now = 10000 * _ms;

  /// How long it takes to tell one.
  int cost = 100;

  /// How many are here that are not refused, and how many were answered.
  int _present = 0;
  int _served = 0;

  /// The numbers of those that were told, and the turns asked for.
  final List<int> told = [];
  final List<void Function()> turns = [];
  final List<Object> errors = [];
  int refused = 0;

  /// The last look at how many are here, and what it saw.
  int _lookedAt = 0;
  int _here = 0;

  late final RefusalLine line = RefusalLine(
    present: () => _present,
    served: () => _served,
    zone: () => _zone,
    clock: () => now,
  );

  late final Zone _zone = Zone.current.fork(
    specification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, run) {
        expect(duration, const Duration(milliseconds: 1));
        turns.add(run);
        return parent.createTimer(zone, Duration.zero, () {});
      },
      handleUncaughtError: (_, _, _, error, _) => errors.add(error),
    ),
  );

  void refuse(int count) {
    for (var n = 0; n < count; n++) {
      final number = refused++;
      line.add(() {
        told.add(number);
        now += cost;
      });
    }
  }

  void turn() {
    now += _ms;
    turns.removeAt(0)();
  }

  /// Looks at how many are here 100 ms after the last time, or [after] so many:
  /// [refused] more have been, which takes no time, and [grown] more are here.
  /// [served] were answered.
  void look({
    required int refused,
    int grown = 0,
    int served = 0,
    int after = 100,
  }) {
    _served += served;
    final before = cost;
    cost = 0;
    refuse(refused - 1);
    now = _lookedAt == 0 ? now : _lookedAt + after * _ms;
    _here += grown;
    _present = _here - line.length;
    refuse(1);
    _lookedAt = now;
    cost = before;
  }

  /// Until there is as little time for it as there ever is.
  void fall() {
    for (var n = 0; n < 20; n++) {
      look(refused: 100);
    }
  }

  /// Uses up the time there is for it, until [count] wait.
  void hold(int count) {
    while (line.length < count) {
      refuse(1);
    }
  }
}
