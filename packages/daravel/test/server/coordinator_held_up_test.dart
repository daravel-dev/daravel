import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The coordinator in an isolate of its own, and a port that keeps it busy
/// for so many milliseconds.
void _coordinate(SendPort started) {
  final busy = RawReceivePort((int ms) => sleep(Duration(milliseconds: ms)));
  final coordinator = Coordinator(probeEvery: const Duration(hours: 1))
    ..register(ProcessCacheService(MemoryStore()))
    ..register(RateLimitService(MemoryRateLimitStore()));
  started.send((coordinator.listen(), busy.sendPort));
}

/// A worker whose event loop stood still for longer than the timeout of a
/// call, with the answer in its queue when it goes on: behind the event of a
/// timer, which runs every timer that is over by then.
void main() {
  const timeout = Duration(milliseconds: 60);
  late Isolate isolate;
  late RemoteCoordinatorChannel channel;
  late SendPort busy;

  setUp(() async {
    final started = ReceivePort();
    isolate = await Isolate.spawn(_coordinate, started.sendPort);
    final (calls, control) = await started.first as (SendPort, SendPort);
    channel = RemoteCoordinatorChannel(calls);
    busy = control;
  });
  tearDown(() {
    channel.close();
    isolate.kill(priority: Isolate.immediate);
  });

  /// Makes [call], answered after 20 ms, and stands still for 200 ms.
  Future<T> heldUp<T>(Future<T> Function() call) async {
    busy.send(20);
    final answer = call();
    // Comes before the answer does.
    Timer(const Duration(milliseconds: 5), () {});
    Timer.run(() => sleep(const Duration(milliseconds: 200)));
    return answer;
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
      const minute = Duration(minutes: 1);
      final result = await heldUp(() => limiter.attempt('k', limit, minute));
      expect(errors, isEmpty);
      expect(result.allowed, isTrue);
      expect(result.remaining, limit - 1);
    });
  }

  test('a call without an answer still times out', () async {
    busy.send(400);
    await expectLater(
      channel.call(RateLimitService.serviceName, 'attempt', const {
        'key': 'k',
        'max': 5,
        'decay_ms': 60000,
      }, timeout: timeout),
      throwsA(isA<CoordinatorTimeoutException>()),
    );
    expect(channel.pending, 0);
  });
}
