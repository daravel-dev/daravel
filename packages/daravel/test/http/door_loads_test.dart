/// Loads drawn at random, thousands of them, by a clock of their own: whom the
/// door refuses, against a server that refuses nobody.
@Timeout(Duration(minutes: 2))
library;

import 'dart:collection';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:daravel/src/http/concurrency_controller.dart';
import 'package:daravel/src/http/handler_gate.dart';
import 'package:daravel/src/http/line_door.dart';
import 'package:test/test.dart';

/// One request of a load: when it comes, and how long its handler takes, in
/// microseconds.
typedef _Arrival = ({int us, int work});

/// What became of it.
final class _Fate {
  int? waited;
  bool wasRefused = false;

  /// How long the first in line had waited when it was refused, and how many
  /// were in line.
  int firstWaitedUs = 0;
  int found = 0;
  bool wasSentAway = false;
}

/// A server without a door: [handlers] handlers and one line. How long each
/// request waits in it.
List<int> _withoutDoor(List<_Arrival> load, int handlers) {
  final free = HeapPriorityQueue<int>()..addAll(List.filled(handlers, 0));
  return [
    for (final (:us, :work) in load)
      () {
        final start = max(us, free.removeFirst());
        free.add(start + work);
        return start - us;
      }(),
  ];
}

/// The same load at the gate of the engine and its door, read every 5 ms but
/// for the [pauses] (when, how long), by a clock of its own.
Future<List<_Fate>> _withDoor(
  List<_Arrival> load, {
  required int handlers,
  required int limitUs,
  List<(int, int)> pauses = const [],
}) async {
  var now = 0;
  final gate = HandlerGate(handlers, door: LineDoor(limitUs), clock: () => now);
  final fates = [for (final _ in load) _Fate()];
  final ends = HeapPriorityQueue<int>();
  void started(int i) {
    fates[i].waited = now - load[i].us;
    ends.add(now + load[i].work);
  }

  var next = 0;
  var tick = 0;
  var pause = 0;
  while (next < load.length || ends.isNotEmpty || gate.waiting > 0) {
    final arrival = next < load.length ? load[next].us : 1 << 60;
    final end = ends.isEmpty ? 1 << 60 : ends.first;
    if (end <= arrival && end <= tick) {
      ends.removeFirst();
      now = max(now, end);
      gate.leave();
    } else if (arrival <= tick) {
      now = max(now, arrival);
      final i = next++;
      if (gate.nextWaitUs() > limitUs) {
        fates[i]
          ..wasRefused = true
          ..found = gate.waiting
          ..firstWaitedUs = gate.waitedUs;
        gate.refused();
      } else if (gate.enter() case final turn?) {
        fates[i].found = gate.waiting;
        turn.then((mine) {
          if (mine) {
            started(i);
          } else {
            fates[i].wasSentAway = true;
            gate.refused();
          }
        }).ignore();
      } else {
        started(i);
      }
    } else {
      now = max(now, tick);
      gate.sendAway();
      tick += 5000;
      if (pause < pauses.length && pauses[pause].$1 <= tick) {
        tick += pauses[pause++].$2;
      }
    }
    // Who got a turn hears it.
    await null;
    await null;
  }
  return fates;
}

/// What became of a request at [_atPool]: whether it was refused, how many
/// waited then, and otherwise how long it waited for its connection.
typedef _AtPool = ({bool wasRefused, int found, int waited});

/// The same load at a database pool of [size] connections, each request one
/// query as long as its work. In each of the [pauses] (when, how long) the
/// isolate does nothing: what comes meanwhile, and the look at the line, waits
/// for its end. With [refuses] false everybody may ask.
List<_AtPool> _atPool(
  List<_Arrival> load, {
  required int size,
  required int limitUs,
  List<(int, int)> pauses = const [],
  bool refuses = true,
}) {
  final use = PoolUse(size);
  final line = Queue<int>();
  final ends = HeapPriorityQueue<int>();
  final read = List.filled(load.length, 0);
  final fates = List<_AtPool>.filled(load.length, (
    wasRefused: false,
    found: 0,
    waited: 0,
  ));
  var now = 0;
  var tick = 0;
  var pause = 0;
  var next = 0;
  void give(int i, {required int found}) {
    use
      ..gave(i)
      ..moved();
    ends.add(now + load[i].work);
    fates[i] = (wasRefused: false, found: found, waited: now - read[i]);
  }

  while (next < load.length || line.isNotEmpty) {
    final arrival = next < load.length ? load[next].us : 1 << 60;
    final end = ends.isEmpty ? 1 << 60 : ends.first;
    final due = min(min(arrival, end), tick);
    now = max(now, due);
    if (pause < pauses.length && pauses[pause].$1 <= now) {
      now += pauses[pause++].$2;
    }
    // A look comes first: it sees nothing yet of what came in a pause.
    if (tick == due) {
      use.look(now, limitUs);
      tick = now + 5000;
    } else if (end == due) {
      ends.removeFirst();
      if (line.isNotEmpty) {
        use.leave();
        final i = line.removeFirst();
        give(i, found: fates[i].found);
      }
    } else {
      final i = next++;
      final found = use.waiting;
      read[i] = now;
      if (refuses && use.noneFreeForUs != null) {
        use.refused();
        fates[i] = (wasRefused: true, found: found, waited: 0);
      } else if (ends.length < size) {
        give(i, found: found);
      } else {
        use.join();
        line.add(i);
        fates[i] = (wasRefused: false, found: found, waited: 0);
      }
    }
  }
  return fates;
}

/// A load drawn by [seed]: phases of 0.1 to 1.5 seconds, each between
/// nothing and ten times what the handlers can do, with bursts and pauses
/// between them.
({List<_Arrival> load, int handlers, int limitUs, List<(int, int)> pauses})
_drawn(int seed, {required double spread, required bool slowOnes}) {
  final random = Random(seed);
  final handlers = const [1, 2, 4, 8, 20, 50][random.nextInt(6)];
  final limitUs = const [30, 100, 250, 500][random.nextInt(4)] * 1000;
  final work = const [1000, 3000, 10000, 40000, 150000][random.nextInt(5)];
  final load = <_Arrival>[];
  int draw() =>
      max(1, (work * (1 + spread * (2 * random.nextDouble() - 1))).round());
  var us = 0;
  const most = 3000;
  while (load.length < most && us < 12000000) {
    final end = us + 100000 + random.nextInt(1400000);
    final times = const [0.0, 0.2, 0.7, 0.95, 1.1, 2.0, 5.0, 10.0];
    final rate = times[random.nextInt(times.length)] * handlers / work;
    if (random.nextInt(3) == 0) {
      final burst = random.nextInt(400);
      for (var n = 0; n < burst; n++) {
        load.add((us: us, work: draw()));
      }
    }
    if (slowOnes && random.nextInt(4) == 0) {
      // One slow request for each handler: an export, say.
      for (var n = 0; n < handlers; n++) {
        load.add((us: us, work: draw() + random.nextInt(1000000)));
      }
    }
    if (rate == 0) {
      us = end;
      continue;
    }
    while (us < end && load.length < most) {
      us += max(1, (-log(1 - random.nextDouble()) / rate).round());
      load.add((us: us, work: draw()));
    }
  }
  return (
    load: load,
    handlers: handlers,
    limitUs: limitUs,
    pauses: [
      for (var at = random.nextInt(3000000); at < us; at += 1500000)
        (at, random.nextInt(200000)),
    ],
  );
}

void main() {
  /// What the door did with 1,500 loads, against a server without one.
  Future<({int refused, int wrong, double worst})> compare({
    required double spread,
    required bool slowOnes,
  }) async {
    var refused = 0;
    var wrong = 0;
    var worst = 0.0;
    for (var seed = 0; seed < 1500; seed++) {
      final (:load, :handlers, :limitUs, :pauses) = _drawn(
        seed,
        spread: spread,
        slowOnes: slowOnes,
      );
      final without = _withoutDoor(load, handlers);
      final fates = await _withDoor(
        load,
        handlers: handlers,
        limitUs: limitUs,
        pauses: pauses,
      );
      for (final (i, fate) in fates.indexed) {
        if (!fate.wasRefused) {
          expect(
            fate.wasSentAway || fate.waited! <= without[i],
            isTrue,
            reason: 'seed $seed: request $i waits for no longer than without',
          );
          continue;
        }
        refused++;
        expect(
          fate.found,
          greaterThan(0),
          reason: 'seed $seed: request $i was refused, and nobody in line',
        );
        // While nobody knows the pace, the first in line is what counts.
        if (without[i] <= limitUs && fate.firstWaitedUs <= limitUs) {
          wrong++;
          worst = max(worst, 1 - without[i] / limitUs);
        }
      }
    }
    return (refused: refused, wrong: wrong, worst: worst);
  }

  test('of requests that cost the same, hardly one in 4,000 of those refused '
      'would a server without a door have served within the limit', () async {
    final found = await compare(spread: 0, slowOnes: false);
    expect(found.refused, greaterThan(1000000));
    expect(found.wrong, lessThan(found.refused / 4000));
  });

  test('of those that cost half as much or half as much again, less than one '
      'in 100', () async {
    final found = await compare(spread: 0.5, slowOnes: false);
    expect(found.refused, greaterThan(1000000));
    expect(found.wrong, lessThan(found.refused / 100));
  });

  for (final (handlers, work, times) in const [
    (1, 100000, 2.0),
    (4, 300000, 2.0),
    (10, 50000, 2.0),
    (10, 50000, 5.0),
    (50, 300000, 2.0),
    (50, 5000, 5.0),
    (50, 5000, 1.2),
  ]) {
    test('a storm that lasts, $times times what $handlers handlers of '
        '${work ~/ 1000} ms can do: who is let in waits about as long as the '
        'limit, and hardly anybody in vain', () async {
      const limitUs = 500000;
      final random = Random(handlers);
      final load = <_Arrival>[];
      for (var us = 0; us < 30000000;) {
        us += (-log(1 - random.nextDouble()) * work / handlers / times).round();
        load.add((us: us, work: work));
      }
      final fates = await _withDoor(load, handlers: handlers, limitUs: limitUs);
      // From the sixth second on: before, the door had to get to know it.
      final later = [
        for (final (i, fate) in fates.indexed)
          if (load[i].us > 5000000) fate,
      ];
      final waits = [for (final fate in later) ?fate.waited]..sort();
      final sentAway = later.where((fate) => fate.wasSentAway).length;
      expect(waits.length, greaterThan(24 * 1000000 * handlers / work * 0.98));
      expect(waits[waits.length ~/ 2], inInclusiveRange(350000, 600000));
      expect(sentAway, lessThan(waits.length / 20));
    });
  }

  test('a storm that runs the line dry for a moment is still one: no flood '
      'gets in behind it', () async {
    var now = 0;
    final gate = HandlerGate(10, door: LineDoor(500000), clock: () => now);
    var refused = 0;
    var running = 0;
    void arrive() {
      if (gate.nextWaitUs() > 500000) {
        refused++;
        gate.refused();
      } else if (gate.enter() case final turn?) {
        turn.then((mine) => mine ? running++ : refused++).ignore();
      } else {
        running++;
      }
    }

    // Ten handlers of 10 ms, and ten times what they can do.
    Future<void> storm(int ms, {bool arrives = true}) async {
      for (final end = now + ms * 1000; now < end; now += 1000) {
        if (arrives) {
          for (var n = 0; n < 10; n++) {
            arrive();
          }
        }
        if (running > 0) {
          running--;
          gate.leave();
        }
        await null;
        await null;
        if (now % 5000 == 0) {
          gate.sendAway();
        }
      }
    }

    await storm(2000);
    expect(gate.waiting, inInclusiveRange(400, 600));
    // The worker gets through its line at a stroke.
    while (gate.waiting > 0) {
      running--;
      gate.leave();
      await null;
      await null;
    }
    now += 1000;
    await storm(100);
    expect(gate.waiting, lessThan(650), reason: 'of 1,000 that came');
    // Once nobody comes any more it is over.
    await storm(1000, arrives: false);
    expect(gate.waiting, 0);
  });

  test(
    'a worker that has recovered refuses nobody for the pace it had, however '
    'many come at once',
    () async {
      var stormed = 0;
      for (var seed = 0; seed < 200; seed++) {
        final random = Random(seed);
        final handlers = const [4, 10, 20, 50][random.nextInt(4)];
        final slow = 100000 + random.nextInt(200000);
        const limitUs = 500000;
        final load = <_Arrival>[
          // Three seconds of four times what the slow handlers can do.
          for (var us = 0; us < 3000000; us += slow ~/ handlers ~/ 4)
            (us: us, work: slow),
        ];
        final every = 40000 + random.nextInt(60000);
        final burst = handlers + 10 + random.nextInt(handlers * 10);
        for (var us = 3000000; us < 12000000; us += every) {
          for (var n = 0; n < burst; n++) {
            load.add((us: us, work: 1000));
          }
        }
        final fates = await _withDoor(
          load,
          handlers: handlers,
          limitUs: limitUs,
        );
        stormed += fates.where((fate) => fate.wasRefused).length;
        // The slow ones that were let in are done by then.
        for (final (i, fate) in fates.indexed) {
          if (load[i].us > 4200000) {
            expect(
              fate.wasRefused || fate.wasSentAway,
              isFalse,
              reason: 'seed $seed: at ${load[i].us}',
            );
          }
        }
      }
      expect(stormed, greaterThan(10000));
    },
  );

  test('a pool refuses nobody either whom one that lets everybody ask would '
      'have given a connection within the limit', () {
    var refused = 0;
    for (var seed = 0; seed < 1500; seed++) {
      final (:load, :handlers, :limitUs, pauses: _) = _drawn(
        seed,
        spread: 0,
        slowOnes: false,
      );
      final without = _withoutDoor(load, handlers);
      final fates = _atPool(load, size: handlers, limitUs: limitUs);
      for (final (i, (:wasRefused, :found, waited: _)) in fates.indexed) {
        if (wasRefused) {
          refused++;
          expect(found, greaterThanOrEqualTo(handlers), reason: 'seed $seed');
          expect(without[i], greaterThan(limitUs), reason: 'seed $seed: $i');
        }
      }
    }
    expect(refused, greaterThan(100000));
  });

  test('an isolate that stood still for longer than the pool has patience '
      'refuses nobody for that: hardly one in 10,000 of those refused would '
      'have been given a connection in time', () {
    var refused = 0;
    var wrong = 0;
    for (var seed = 0; seed < 1500; seed++) {
      final (:load, :handlers, :limitUs, pauses: _) = _drawn(
        seed,
        spread: 0,
        slowOnes: false,
      );
      final random = Random(seed);
      final longestUs = limitUs + PoolUse.patience.inMicroseconds;
      final pauses = [
        for (var at = random.nextInt(2000000); at < load.last.us; at += 2000000)
          (at, longestUs + random.nextInt(500000)),
      ];
      List<_AtPool> at({required bool refuses}) => _atPool(
        load,
        size: handlers,
        limitUs: limitUs,
        pauses: pauses,
        refuses: refuses,
      );
      final without = at(refuses: false);
      for (final (i, fate) in at(refuses: true).indexed) {
        if (fate.wasRefused) {
          refused++;
          if (without[i].waited <= longestUs) {
            wrong++;
          }
        }
      }
    }
    expect(refused, greaterThan(100000));
    expect(wrong, lessThan(refused / 10000));
  });

  test('with slow requests among them, which nobody can foresee: less than '
      'one in 80', () async {
    final found = await compare(spread: 0.5, slowOnes: true);
    expect(found.refused, greaterThan(1000000));
    expect(found.wrong, lessThan(found.refused / 80));
  });
}
