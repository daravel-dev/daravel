import 'dart:async';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/worker_isolates.dart';

/// What the coordinator does for a worker that has stopped waiting, and what
/// a worker makes of an answer that comes late. Found with the model in
/// `test_models/coordinator/`.
void main() {
  const long = Duration(minutes: 5);
  const short = Duration(milliseconds: 200);

  late Coordinator coordinator;
  late MemoryStore values;
  late MemoryRateLimitStore counters;
  late CallGate gate;

  setUp(() {
    values = MemoryStore();
    counters = MemoryRateLimitStore();
    coordinator = Coordinator(probeEvery: const Duration(hours: 1))
      ..register(ProcessCacheService(values))
      ..register(RateLimitService(counters));
    gate = CallGate(coordinator.listen());
  });
  tearDown(() {
    coordinator.close();
    gate.close();
  });

  Future<TestWorker> worker({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final worker = await TestWorker.start(gate.port, timeout: timeout);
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

  group('an answer that comes when the lock has run out', () {
    // The coordinator counts a lock in whole milliseconds, so it ends up to
    // one before the time that was asked for: two more, and it is over by the
    // clock of the worker too.
    Future<void> itsEnd() async {
      await until(() => values.lockOwnerSync('report') == null, 'its end');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }

    test('does not say that it was taken', () async {
      final a = await worker();
      final b = await worker();
      gate.holdAnswer = (op) => op == 'acquireLock';
      final late = a.ask(['acquire', 'report', 'a', short]);
      await until(() => gate.answers.isNotEmpty, 'the answer');
      gate.holdAnswer = null;
      await itsEnd();
      expect(await b.ask(['acquire', 'report', 'b', long]), isTrue);
      gate.open();
      expect(await late, isFalse);
      expect(values.lockOwnerSync('report'), 'b');
    });

    test('does not leave it taken for a worker that was told no', () async {
      final a = await worker();
      gate.holdAnswer = (op) => op == 'acquireLock';
      final late = a.ask(['acquire', 'report', 'a', short]);
      await until(() => gate.answers.isNotEmpty, 'the answer');
      await itsEnd();
      gate.open();
      expect(await late, isFalse);
      await until(() => values.lockCount == 0, 'the release');
    });

    test('does not say that it was refreshed', () async {
      final a = await worker();
      final b = await worker();
      expect(await a.ask(['acquire', 'report', 'a', long]), isTrue);
      gate.holdAnswer = (op) => op == 'refreshLock';
      final late = a.ask(['refresh', 'report', 'a', short]);
      await until(() => gate.answers.isNotEmpty, 'the answer');
      gate.holdAnswer = null;
      await itsEnd();
      expect(await b.ask(['acquire', 'report', 'b', long]), isTrue);
      gate.open();
      expect(await late, isFalse);
    });

    test(
      'a lock asked for no time at all is still taken when it is free',
      () async {
        final a = await worker();
        expect(await a.ask(['acquire', 'report', 'a', Duration.zero]), isTrue);
      },
    );
  });

  test('a release of every lock does not take one that was acquired after it '
      '(coordinator saturated)', () async {
    final a = await worker();
    coordinator.observeLag(const Duration(seconds: 1));
    gate.holdCall = (_) => true;
    final flushed = a.ask(['flushLocks']);
    final taken = a.ask(['acquire', 'report', 'a', long]);
    await until(() => gate.calls.length == 2, 'both calls');
    gate.open();
    expect(await taken, isTrue);
    expect(await flushed, isNull);
    expect(values.lockOwnerSync('report'), 'a');
  });

  test('a lease is not granted to a worker that has given up on it', () async {
    final a = await worker(timeout: const Duration(milliseconds: 50));
    gate.holdCall = (op) => op == 'acquire';
    expect(await a.ask(['attempts', 1, 'k', 40, long]), (1, 1));
    final seen = <String>[];
    gate.holdAnswer = (op) {
      seen.add(op);
      return false;
    };
    gate.calls.toList().forEach(gate.pass);
    await until(() => coordinator.stats()['messages'] != 0, 'the call');
    expect(coordinator.stats()['expired'], 1);
    expect(counters.attemptsSync('k', long), 0);
    await pumpEventQueue();
    expect(seen, ['acquire'], reason: 'nothing to give back');
  });

  test('a write that a worker gave up on does not land once the lock around '
      'it is free again', () async {
    final a = await worker(timeout: const Duration(milliseconds: 50));
    final b = await worker();
    expect(await a.ask(['acquire', 'report', 'a', long]), isTrue);
    // Put off by a saturated coordinator, whose lock calls overtake it.
    gate.holdCall = (op) => op == 'put';
    expect(
      await a.ask(['put', 'total', 1]),
      contains('did not answer within 50ms'),
    );
    expect(await a.ask(['release', 'report', 'a']), isTrue);
    expect(await b.ask(['acquire', 'report', 'b', long]), isTrue);
    final late = gate.calls.toList();
    gate.holdCall = null;
    expect(await b.ask(['put', 'total', 2]), isNull);
    late.forEach(gate.pass);
    // Behind it on the coordinator's port, so it has been dealt with.
    expect(await b.ask(['refresh', 'report', 'b', long]), isTrue);
    expect(await values.get('total'), 2);
  });

  group('a call that a worker gave up on is done all the same', () {
    Future<void> late(List<Object?> what, String error) async {
      final a = await worker(timeout: const Duration(milliseconds: 50));
      gate.holdCall = (op) => op == 'put';
      expect(await a.ask(what), contains(error));
      gate.open();
    }

    test('when it flushes a tag', () async {
      final b = await worker();
      expect(await b.ask(['putTagged', 'people', 'k', 1]), isNull);
      expect(await b.ask(['tagged', 'people', 'k']), 1);
      await late(['flushTag', 'people'], 'did not answer within 50ms');
      expect(await b.ask(['tagged', 'people', 'k']), isNull);
    });

    test('when it revokes a token id in this cache', () async {
      await late(['revoke', 'id'], 'ServiceUnavailable');
      final b = await worker();
      expect(await b.ask(['refresh', 'none', 'b', long]), isFalse);
      expect(await values.get('jwt_denylist:id'), isTrue);
    });
  });

  test(
    'what a coordinator has put off is not done once it is closed',
    () async {
      final a = await worker();
      coordinator.observeLag(const Duration(seconds: 1));
      gate.holdCall = (_) => true;
      a.ask(['put', 'total', 1]).ignore();
      await until(() => gate.calls.length == 1, 'the write');
      // Closed by the message after the write, before anything put off is done.
      coordinator.register(_Closes(coordinator));
      gate.open();
      final answers = RawReceivePort();
      addTearDown(answers.close);
      coordinator.listen().send(
        CoordinatorRequest(
          id: 0,
          service: 'closes',
          op: 'x',
          args: const <String, Object?>{},
          replyTo: answers.sendPort,
        ),
      );
      await until(() => !coordinator.isListening, 'the close');
      await pumpEventQueue();
      expect(await values.get('total'), isNull);
    },
  );
}

/// Closes the coordinator, as a critical call.
final class _Closes with PrioritizedService implements CoordinatorService {
  _Closes(this.coordinator);

  final Coordinator coordinator;

  @override
  CoordinatorPriority get priority => CoordinatorPriority.critical;

  @override
  String get name => 'closes';

  @override
  Object? handle(String op, Map<String, Object?> args) {
    coordinator.close();
    return null;
  }

  @override
  Map<String, Object?> stats() => const {};
}
