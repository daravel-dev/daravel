import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/worker_isolates.dart';

/// A worker whose event loop stood still for longer than the timeout of a
/// call, with the answer in its queue when it goes on: behind the event of a
/// timer, which runs every timer that is over by then.
///
/// Nothing here depends on how fast the machine is but that an answer comes
/// to the gate within [timeout]. The test itself puts the events in the queue,
/// one after the other, while the loop stands still.
void main() {
  const timeout = Duration(seconds: 1);
  const minute = Duration(minutes: 1);
  late Coordinator coordinator;
  late CallGate gate;
  late RemoteCoordinatorChannel channel;

  setUp(() {
    coordinator = Coordinator(probeEvery: const Duration(hours: 1))
      ..register(RateLimitService(MemoryRateLimitStore()));
    gate = CallGate(coordinator.listen())..holdAnswer = (_) => true;
    channel = RemoteCoordinatorChannel(gate.port);
  });
  tearDown(() {
    channel.close();
    coordinator.close();
    gate.close();
  });

  Future<void> answersHeld(int count) async {
    while (gate.answers.length < count) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Lets the loop stand still until [watch] shows more than [time].
  void standStill(Stopwatch watch, Duration time) {
    while (watch.elapsed <= time) {
      sleep(const Duration(milliseconds: 1));
    }
  }

  for (final (name, limit) in [('leased', 1000), ('direct', 5)]) {
    test('a limiter ($name) counts the attempt by the answer that is '
        'there', () async {
      final errors = <Object>[];
      final limiter = ProcessRateLimitStore(
        channel,
        timeout: timeout,
        failClosed: true,
        onError: errors.add,
      );
      final watch = Stopwatch()..start();
      final answer = limiter.attempt('k', limit, minute);
      await answersHeld(1);
      standStill(watch, timeout + const Duration(milliseconds: 20));
      Timer.run(() {}); // Its event runs every timer that is over.
      gate.open(); // And the answer comes after it.
      final result = await answer;
      expect(errors, isEmpty);
      expect(result.allowed, isTrue);
      expect(result.remaining, limit - 1);
    });
  }

  Future<Object?> attempt(String key, Duration timeout) => channel.call(
    RateLimitService.serviceName,
    'attempt',
    {'key': key, 'max': 5, 'decay_ms': minute.inMilliseconds},
    timeout: timeout,
  );

  test('a call whose time ends while the sweep looks again at another has a '
      'look of its own', () async {
    const short = Duration(milliseconds: 100);
    final watch = Stopwatch()..start();
    final a = attempt('a', short);
    final b = attempt('b', timeout);
    final ended = expectLater(a, throwsA(isA<CoordinatorTimeoutException>()));
    await answersHeld(2);
    standStill(watch, short + const Duration(milliseconds: 20));
    // The sweep finds a over and will look again; before it does, the time of
    // b ends too, and the answer to b comes.
    Timer.run(() {
      standStill(watch, timeout + const Duration(milliseconds: 20));
      gate.answers.removeAt(0);
      gate.open();
    });
    await ended;
    expect(await b, isA<RateLimitResult>());
  });

  test('a call without an answer still times out', () async {
    await expectLater(
      attempt('k', const Duration(milliseconds: 60)),
      throwsA(isA<CoordinatorTimeoutException>()),
    );
    expect(channel.pending, 0);
  });
}
