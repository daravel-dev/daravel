import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A worker whose event loop stood still for longer than the timeout of a
/// call, with the answer in its queue when it goes on: behind the event of a
/// timer, which runs every timer that is over by then.
///
/// The test is the coordinator here, and puts the answers in the queue itself
/// while the loop stands still. The order of the events is so the same on
/// every machine, however long it holds a turn up.
void main() {
  const timeout = Duration(milliseconds: 30);
  const minute = Duration(minutes: 1);
  late RawReceivePort coordinator;
  late RemoteCoordinatorChannel channel;
  late SendPort worker;
  late int lastId;

  setUp(() async {
    // The first call tells where the answers go, and from which id it counts.
    final asked = Completer<CoordinatorRequest>();
    coordinator = RawReceivePort((Object? message) {
      if (message is CoordinatorRequest && !asked.isCompleted) {
        asked.complete(message);
      }
    });
    channel = RemoteCoordinatorChannel(coordinator.sendPort);
    final first = channel.call('test', 'first', const {}, timeout: minute);
    final request = await asked.future;
    worker = request.replyTo;
    lastId = request.id;
    worker.send(CoordinatorReply(lastId));
    await first;
  });
  tearDown(() {
    channel.close();
    coordinator.close();
  });

  /// Puts [result] in the queue, as the answer to the next call without one.
  void answerNext(Object? result) =>
      worker.send(CoordinatorReply(++lastId, result: result));

  /// Lets the loop stand still until a call made just now is over, and a
  /// sweep is due.
  void standStill() {
    final watch = Stopwatch()..start();
    final time = timeout + RemoteCoordinatorChannel.sweepInterval * 2;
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
      final counts = MemoryRateLimitStore();
      final attempt = limiter.attempt('k', limit, minute);
      expect(channel.pending, 1, reason: 'asked before the loop stands still');
      standStill();
      Timer.run(() {}); // Its event runs every timer that is over.
      // And the answer comes after it.
      answerNext(
        name == 'leased'
            ? counts.acquireSync('k', limit, minute, 1)
            : counts.attemptSync('k', limit, minute),
      );
      final result = await attempt;
      expect(errors, isEmpty);
      expect(result.allowed, isTrue);
      expect(result.remaining, limit - 1);
    });
  }

  test('a call whose time ends while the sweep looks again at another has a '
      'look of its own', () async {
    Future<Object?> call(String op) =>
        channel.call('test', op, const {}, timeout: timeout);
    final ended = expectLater(
      call('a'),
      throwsA(isA<CoordinatorTimeoutException>()),
    );
    lastId++; // It gets no answer.
    standStill();
    // The sweep that is due finds a over, and will look again. Between the
    // two b is made, and its time ends; so the first cannot have seen it.
    final b = Completer<Object?>();
    Timer.run(() {
      expect(channel.pending, 1, reason: 'a waits for the second look');
      b.complete(call('b'));
      standStill();
      answerNext('here');
    });
    expect(await b.future, 'here');
    await ended;
  });

  test(
    'calls that end one after another do not make the sweeps more',
    () async {
      // Each look that ended some of them and found another over made a further
      // one in the next turn, beside those of the sweeps after it: an isolate
      // with many calls that nobody answered did nothing else.
      var turn = 0;
      var ended = 0;
      final inTurns = <int>{};
      channel.onCallTimeout = (_) => inTurns.add(turn);
      final watch = Stopwatch()..start();
      for (var i = 0; i < 400; i++) {
        unawaited(
          channel
              .call(
                'test',
                'none',
                const {},
                timeout: timeout + Duration(microseconds: 100 * i),
              )
              .then<void>(
                (_) => fail('nobody answers'),
                onError: (Object error) {
                  expect(error, isA<CoordinatorTimeoutException>());
                  ended++;
                },
              ),
        );
      }
      while (ended < 400) {
        turn++;
        await Future<void>.delayed(Duration.zero);
      }
      final sweeps =
          watch.elapsedMilliseconds ~/
          RemoteCoordinatorChannel.sweepInterval.inMilliseconds;
      expect(inTurns, isNotEmpty);
      expect(inTurns.length, lessThanOrEqualTo(sweeps + 1));
    },
  );

  test('a call without an answer still times out', () async {
    await expectLater(
      channel.call('test', 'none', const {}, timeout: timeout),
      throwsA(isA<CoordinatorTimeoutException>()),
    );
    expect(channel.pending, 0);
  });
}
