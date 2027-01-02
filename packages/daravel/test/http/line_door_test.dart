import 'dart:async';

import 'package:daravel/src/http/handler_gate.dart';
import 'package:daravel/src/http/line_door.dart';
import 'package:test/test.dart';

/// A gate with a door and a clock of its own. What a request takes is said as
/// it comes; its turn comes back that long after it got it.
final class _Worker {
  _Worker({int turns = 1, int limitMs = 500, int? most}) {
    gate = HandlerGate(
      turns,
      most: most,
      door: LineDoor(limitMs * 1000),
      stillToCome: () => stillToCome,
      clock: () => us,
    );
  }

  late final HandlerGate gate;

  /// Those that were read and wait for their turn before they [come].
  int stillToCome = 0;
  int us = 0;
  int refused = 0;
  int sentAway = 0;
  int served = 0;

  /// The longest wait of one that got a turn, in milliseconds.
  int longestMs = 0;
  final List<({int us, int number})> _ends = [];
  int _number = 0;
  int _tickUs = 0;

  void _start(int since, int takesUs) {
    served++;
    final waited = (us - since) ~/ 1000;
    longestMs = waited > longestMs ? waited : longestMs;
    _ends
      ..add((us: us + takesUs, number: _number++))
      ..sort((a, b) => a.us == b.us ? a.number - b.number : a.us - b.us);
  }

  bool get refuses => gate.nextWaitUs() > gate.door!.limitUs;

  /// A request comes that takes [ms]: whether it was let in.
  bool come(double ms) {
    if (refuses) {
      refused++;
      gate.refused();
      return false;
    }
    final since = us;
    final takesUs = (ms * 1000).round();
    final turn = gate.enter();
    if (turn == null) {
      _start(since, takesUs);
    } else {
      unawaited(
        turn.then((mine) {
          if (mine) {
            _start(since, takesUs);
          } else {
            sentAway++;
            gate.refused();
          }
        }),
      );
    }
    return true;
  }

  /// Lets the time pass until [ms], with a look at the line every 5 ms.
  Future<void> until(double ms) async {
    final endUs = (ms * 1000).round();
    while (true) {
      final next = _ends.isEmpty ? endUs : _ends.first.us;
      if (_tickUs <= next && _tickUs <= endUs) {
        us = _tickUs > us ? _tickUs : us;
        _tickUs += 5000;
        gate.sendAway();
      } else if (_ends.isNotEmpty && next <= endUs) {
        us = next;
        _ends.removeAt(0);
        gate.leave();
      } else {
        us = endUs;
        return;
      }
      await pumpEventQueue(times: 3);
    }
  }

  /// [perMs] requests in each millisecond until [ms], each of [takesMs].
  Future<void> storm(
    int ms, {
    required double perMs,
    required double takesMs,
  }) async {
    var due = 0.0;
    for (var at = us ~/ 1000 + 1; at <= ms; at++) {
      await until(at.toDouble());
      for (due += perMs; due >= 1; due--) {
        come(takesMs);
      }
    }
  }
}

void main() {
  for (final times in [2, 5, 20]) {
    test('a storm of $times times what the worker can do: who is let in waits '
        'about the limit, nobody in vain, and it never runs dry', () async {
      final worker = _Worker(turns: 4);
      await worker.storm(4000, perMs: times.toDouble(), takesMs: 4);
      expect(worker.served, greaterThan(3990));
      expect(worker.longestMs, inInclusiveRange(480, 600));
      expect(worker.sentAway, 0);
      expect(worker.refused, greaterThan((times - 1) * 4000 * 0.8));
    });
  }

  test('a storm behind a burst: the burst is what may stay in line, and its '
      'place is gone once as many were refused', () async {
    final worker = _Worker(turns: 4);
    for (var n = 0; n < 2000; n++) {
      worker.come(4);
    }
    expect(worker.refused, 0);
    await worker.storm(3000, perMs: 5, takesMs: 4);
    expect(worker.sentAway, greaterThan(1000));
    expect(worker.longestMs, lessThanOrEqualTo(750));
    // The line is as long as the limit again.
    expect(worker.gate.waiting, inInclusiveRange(400, 600));
  });

  group('refuses nobody', () {
    test('of a burst that finds the worker quiet, however long the last of it '
        'waits, and sends nobody away', () async {
      final worker = _Worker(turns: 4);
      for (var n = 0; n < 2000; n++) {
        worker.come(4);
      }
      await worker.until(3000);
      expect(worker.served, 2000);
      expect(worker.longestMs, inInclusiveRange(1900, 2000));
    });

    for (final (name, most, clients) in [
      ('with a number, up to one and a half times the limit', null, 700),
      ('in a line that auto makes, however long they wait', 1 << 30, 3000),
    ]) {
      test('of a fixed number of clients: $name', () async {
        final worker = _Worker(turns: 4, most: most);
        for (var n = 0; n < clients; n++) {
          worker.come(4);
        }
        for (var ms = 1; ms < 6000; ms++) {
          final before = worker.served;
          await worker.until(ms.toDouble());
          // Whoever was answered sends the next one.
          for (var n = worker.served - before; n > 0; n--) {
            expect(worker.come(4), isTrue, reason: 'at $ms ms');
          }
        }
        expect(worker.sentAway, 0);
        expect(worker.longestMs, inInclusiveRange(clients - 30, clients + 10));
      });
    }

    test('who waits behind a slow one, when nobody else is refused', () async {
      final worker = _Worker(limitMs: 30);
      worker
        ..come(200)
        ..come(1)
        ..come(1);
      await worker.until(300);
      expect(worker.served, 3);
    });
  });

  group('of a storm that is over nothing is left:', () {
    test('a worker with a turn to spare refuses nobody', () async {
      final worker = _Worker(turns: 4);
      await worker.storm(2000, perMs: 5, takesMs: 4);
      expect(worker.refused, greaterThan(1000));
      await worker.until(4000);
      for (var n = 0; n < 1500; n++) {
        expect(worker.come(1), isTrue);
      }
    });

    // The line drains, one more waits behind a slow handler: it was sent
    // away for the storm before.
    test('who comes behind a slow request then stays', () async {
      final worker = _Worker(limitMs: 30);
      await worker.storm(100, perMs: 10, takesMs: 1);
      expect(worker.refused, greaterThan(10));
      await worker.until(200);
      expect(worker.gate.running, 0);
      final gone = worker.sentAway;
      worker
        ..come(100)
        ..come(1);
      await worker.until(400);
      expect(worker.sentAway, gone);
    });

    test('waves with a pause between them: the quick ones at the end of each '
        'are served', () async {
      final worker = _Worker(limitMs: 55);
      for (var n = 0; n < 50; n++) {
        await worker.until(n * 3.0);
        worker.come(25);
      }
      await worker.until(1000);
      final before = worker.refused;
      expect(before, greaterThan(10));
      for (var wave = 10; wave < 110; wave++) {
        final at = wave * 100.0;
        await worker.until(at + 23);
        worker
          ..come(2)
          ..come(25)
          ..come(25);
        await worker.until(at + 26);
        worker.come(25);
        await worker.until(at + 51);
        worker.come(0.1);
        await worker.until(at + 76);
        worker.come(0.1);
        await worker.until(at + 99);
        for (var n = 0; n < 6; n++) {
          worker.come(0.001);
        }
        await worker.until(at + 100);
      }
      expect(worker.refused, before);
    });
  });

  test('refusals for something else are no storm: who waits behind a stuck '
      'handler stays', () async {
    final worker = _Worker(limitMs: 80);
    worker
      ..come(1000)
      ..come(1);
    for (final ms in [30, 75]) {
      await worker.until(ms.toDouble());
      // HTTP_MAX_IN_FLIGHT refuses it.
      worker.gate.refused();
    }
    await worker.until(1100);
    expect(worker.served, 2);
  });

  test('a handler that stops after many quick ones: the first in line tells, '
      'not the pace there was', () async {
    final worker = _Worker(limitMs: 30);
    await worker.storm(50, perMs: 2.2, takesMs: 0.5);
    worker.come(500);
    for (var n = 0; n < 5; n++) {
      worker.come(0.5);
    }
    await worker.until(200);
    expect(worker.refuses, isTrue);
  });

  test('handlers that started together end together: halfway through the wait '
      'looks no longer than it is', () async {
    final worker = _Worker(turns: 50, limitMs: 100);
    // Two and a half rounds of 40 ms.
    for (var n = 0; n < 175; n++) {
      worker.come(40);
    }
    await worker.until(40);
    for (var n = 0; n < 24; n++) {
      expect(worker.come(40), isTrue);
    }
    expect(worker.gate.nextWaitUs(), inInclusiveRange(79000, 100000));
  });

  test('a limit that changes keeps the pace; one with room to spare begins '
      'anew', () async {
    final worker = _Worker(turns: 10);
    await worker.storm(1000, perMs: 5, takesMs: 10);
    final wait = worker.gate.nextWaitUs();
    worker.gate.limit = 12;
    expect(worker.gate.nextWaitUs(), closeTo(wait, 10000));
    worker.gate.limit = 5000;
    await pumpEventQueue();
    expect(worker.gate.waiting, 0);
    expect(worker.gate.nextWaitUs(), 0);
    expect(worker.gate.door!.knowsPace, isFalse);
  });

  test('a turn that comes too late is none, also when the handler before it '
      'held up the timer', () async {
    var now = 0;
    final gate = HandlerGate(1, door: LineDoor(100), clock: () => now);
    expect(gate.enter(), isNull);
    final late = gate.enter()!;
    now = 1;
    final inTime = gate.enter()!;
    now = 151;
    // A storm: more were refused than are in line.
    for (var n = 0; n < 4; n++) {
      gate.refused();
    }
    gate.leave();
    expect(await late, isFalse);
    expect(await inTime, isTrue);
    expect(gate.running, 1);
  });

  test('handlers that start and end together: a wave that comes just before '
      'they end waits for one of them, not for as many as there are', () async {
    final worker = _Worker(turns: 8, limitMs: 10);
    for (var cycle = 0; cycle < 50; cycle++) {
      final from = cycle * 300.0;
      for (final at in [0, 79, 159]) {
        await worker.until(from + at);
        for (var n = 0; n < 8; n++) {
          worker.come(80);
        }
      }
      await worker.until(from + 299);
    }
    expect(worker.refused, 0);
    expect(worker.longestMs, 1);
  });

  test('a handler that stops has no room left from before', () async {
    final worker = _Worker(limitMs: 30);
    for (var n = 0; n < 100; n++) {
      worker.come(0.5);
    }
    worker.come(1000); // The last of them stands still, from 50 ms on.
    await worker.until(51);
    worker.come(0.5);
    await worker.until(86);
    for (var n = 0; n < 100; n++) {
      worker.come(0.5);
    }
    expect(worker.refused, 100);
  });

  test('a burst that comes a few at a time, for all of it was read and waits '
      'for its turn, is as large as all of it', () async {
    final worker = _Worker(limitMs: 300)..stillToCome = 60;
    for (var n = 0; n < 60; n++) {
      if (n % 10 == 0) {
        await worker.until(n * 1.5);
      }
      worker.stillToCome--;
      // Slow at first: with so much to read the event loop is late.
      expect(worker.come(n < 8 ? 9 : 1), isTrue, reason: 'request $n');
    }
    await worker.until(200);
    expect(worker.served, 60);
    expect(worker.sentAway, 0);
  });

  test('a line that has ended takes with it what others were refused for: who '
      'comes next stays', () async {
    final worker = _Worker(limitMs: 30)..come(31.5);
    worker.come(1000);
    await worker.until(31);
    expect([worker.come(1), worker.come(1)], [false, false]);
    await worker.until(32);
    expect(worker.gate.waiting, 0);
    expect(worker.come(1), isTrue);
    await worker.until(200);
    expect(worker.sentAway, 0);
    expect(worker.gate.waiting, 1);
  });

  test('what an observer of the line throws costs nobody a turn', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final gate = HandlerGate(1, onWaiting: (_) => throw StateError('no'));
      expect(gate.enter(), isNull);
      final waiting = gate.enter()!;
      gate.leave();
      expect(await waiting, isTrue);
      gate.leave();
      expect(gate.running, 0);
      await pumpEventQueue();
    }, (error, _) => errors.add(error));
    expect(errors, hasLength(2));
  });
}
