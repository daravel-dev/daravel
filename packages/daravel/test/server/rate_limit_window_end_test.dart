import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/worker_isolates.dart';

/// A limit holds across the end of its window and across a clear, whatever
/// the worker isolates still hold of it. Found with the model in
/// `test_models/coordinator/`.
void main() {
  const max = 40;
  const short = Duration(seconds: 1);
  const long = Duration(minutes: 5);

  late Coordinator coordinator;
  late MemoryRateLimitStore counters;
  late CallGate gate;

  void host(MemoryRateLimitStore store) {
    counters = store;
    coordinator = Coordinator(probeEvery: const Duration(hours: 1))
      ..register(RateLimitService(store));
    gate = CallGate(coordinator.listen());
    addTearDown(coordinator.close);
    addTearDown(gate.close);
  }

  Future<TestWorker> worker({
    Duration leaseTtl = const Duration(minutes: 1),
  }) async {
    final worker = await TestWorker.start(gate.port, leaseTtl: leaseTtl);
    addTearDown(worker.stop);
    return worker;
  }

  Future<void> until(bool Function() condition, String what) async {
    final watch = Stopwatch()..start();
    while (!condition()) {
      if (watch.elapsed > const Duration(seconds: 20)) {
        fail('Never came: $what.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  /// Leaves [worker] with 15 hits it leased and has not spent: batches of
  /// 1, 2, 4 and 8, then one of 16 of which one is spent.
  Future<void> lease(TestWorker worker, Duration decay) async {
    expect(await worker.attempts(16, 'k', max, decay), 16);
  }

  group('a limit holds across the end of its window', () {
    test('with hits leased before it', () async {
      host(MemoryRateLimitStore());
      final a = await worker();
      final b = await worker();
      await lease(a, short);
      await until(() => counters.attemptsSync('k', short) == 0, 'the end');
      final byB = await b.attempts(max + 1, 'k', max, long);
      final byA = await a.attempts(15, 'k', max, long);
      expect(byB, max);
      expect(byA, 0, reason: '${byA + byB} of $max were let through');
    });

    test('with an answer that comes after it', () async {
      host(MemoryRateLimitStore());
      final a = await worker();
      final b = await worker();
      gate.holdAnswer = (op) => op == 'acquire';
      final late = a.attempts(1, 'k', max, short);
      await until(() => gate.answers.isNotEmpty, 'the grant');
      gate.holdAnswer = null;
      await until(() => counters.attemptsSync('k', short) == 0, 'the end');
      expect(await b.attempts(max + 1, 'k', max, long), max);
      gate.open();
      expect(await late, 0);
    });

    test('and an attempt ends when every window is over before the answer '
        'comes', () async {
      host(MemoryRateLimitStore());
      final a = await worker();
      gate.holdAnswer = (op) => op == 'acquire';
      final opening = Timer.periodic(const Duration(milliseconds: 20), (_) {
        gate.open();
        gate.holdAnswer = (op) => op == 'acquire';
      });
      addTearDown(opening.cancel);
      final answer = await a
          .ask(['attempts', 1, 'k', max, const Duration(milliseconds: 1)])
          .timeout(const Duration(seconds: 5));
      expect(answer, (1, 1), reason: 'counted by the worker itself');
    });

    test('and one of no length refuses nothing', () async {
      host(MemoryRateLimitStore());
      final a = await worker();
      expect(await a.attempts(max + 1, 'k', max, Duration.zero), max + 1);
    });
  });

  group('a clear starts the count again', () {
    test(
      'also for a lease that was on its way to the worker that cleared',
      () async {
        host(MemoryRateLimitStore());
        final a = await worker();
        final b = await worker();
        // The next lease of A is one of 16.
        expect(await a.attempts(15, 'k', max, long), 15);
        gate.holdAnswer = (op) => op == 'acquire';
        final first = a.attempts(1, 'k', max, long);
        await until(() => gate.answers.isNotEmpty, 'the grant');
        expect(await a.ask(['clear', 'k']), isNull);
        gate.open();
        // A ends with nothing leased: 1, 2, 4, 8 and 16 of the new count.
        final let = await first + await a.attempts(30, 'k', max, long);
        expect(let + await b.attempts(max + 1, 'k', max, long), max);
      },
    );

    test('also for a flush', () async {
      host(MemoryRateLimitStore());
      final a = await worker();
      final b = await worker();
      expect(await a.attempts(15, 'k', max, long), 15);
      gate.holdAnswer = (op) => op == 'acquire';
      final first = a.attempts(1, 'k', max, long);
      await until(() => gate.answers.isNotEmpty, 'the grant');
      expect(await a.ask(['flush']), isNull);
      gate.open();
      // A ends with nothing leased: 1, 2, 4, 8 and 16 of the new count.
      final let = await first + await a.attempts(30, 'k', max, long);
      expect(let + await b.attempts(max + 1, 'k', max, long), max);
    });

    test('and hits given back from before it are not taken off the new count '
        '(a window of the same millisecond)', () async {
      final now = DateTime.utc(2026, 12, 24);
      host(MemoryRateLimitStore(clock: () => now));
      final a = await worker(leaseTtl: const Duration(milliseconds: 100));
      final b = await worker();
      gate.holdCall = (op) => op == 'release';
      await lease(a, long);
      await until(() => gate.calls.isNotEmpty, 'the hits given back');
      expect(await b.ask(['clear', 'k']), isNull);
      expect(await b.attempts(max + 1, 'k', max, long), max);
      gate.open();
      // Not what B remembers of its last refusal, but what is counted.
      await Future<void>.delayed(blockedCacheTtl * 3);
      expect(await b.attempts(1, 'k', max, long), 0);
      expect(counters.attemptsSync('k', long), max);
    });
  });
}
