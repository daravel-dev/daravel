import 'dart:async';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// What a worker that stops leaves of its wait for work: nothing that would
/// keep the process running.
void main() {
  late FakeRedis redis;
  late RedisQueue queue;
  late List<Timer> timers;
  late List<String> asked;

  /// What the worker is told to stop at: the command that the server holds.
  late Completer<void> held;

  setUp(() async {
    redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    asked = [];
    timers = [];
    held = Completer<void>();
    final client = RedisClient(
      RedisConnectionConfig(port: redis.port, password: 'secret'),
    );
    addTearDown(client.close);
    queue = RedisQueue(client);
    addTearDown(queue.stopWaiting);
  });

  for (final (at, command) in [
    ('while it waits', 'BLPOP'),
    ('while the server is asked what is due', 'ZRANGE'),
    ('while its connection opens', 'AUTH'),
  ]) {
    test('told to stop $at it leaves no timer and no wait', () async {
      int? holder;
      var connections = 0;
      redis.answer = (args, connection) {
        final name = args.first;
        asked.add(name);
        // The first connection asks, the second one waits.
        if (name == command && (name != 'AUTH' || ++connections == 2)) {
          holder = connection;
          held.complete();
          return FakeRedis.later;
        }
        return switch (name) {
          'ZRANGE' => '*0',
          'BLPOP' => FakeRedis.later,
          'AUTH' => '+OK',
          _ => null,
        };
      };
      final waiting = runZoned(
        () => queue.waitForWork([
          'default',
          'mail',
          'reports',
        ], const Duration(minutes: 1)),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration > const Duration(seconds: 30)) {
              timers.add(timer);
            }
            return timer;
          },
        ),
      );
      await held.future;
      await queue.stopWaiting();
      await waiting.timeout(const Duration(seconds: 2));
      if (command == 'ZRANGE') {
        redis.say(holder!, ['*0']);
      } else if (command == 'AUTH') {
        redis.say(holder!, ['+OK']);
      }
      // What was under way has its time to come to its wait.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(timers.where((timer) => timer.isActive), isEmpty);
      expect(asked.contains('BLPOP'), command == 'BLPOP');
      expect(
        asked.where((name) => name == 'ZRANGE'),
        hasLength(command == 'ZRANGE' ? 1 : 3),
      );
    });
  }

  test('told to stop in the pause after an error it leaves no timer', () async {
    redis.answer = (args, _) => switch (args.first) {
      'ZRANGE' => '*0',
      'BLPOP' => '-MOVED 1 127.0.0.1:1',
      'AUTH' => '+OK',
      _ => null,
    };
    final pausing = Completer<Timer>();
    final waiting = runZoned(
      () => queue.waitForWork(['default'], const Duration(minutes: 1)),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == const Duration(seconds: 1)) pausing.complete(timer);
          return timer;
        },
      ),
    );
    final pause = await pausing.future;
    expect(pause.isActive, isTrue);
    await queue.stopWaiting();
    await waiting;
    await pumpEventQueue();
    expect(pause.isActive, isFalse);
  });
}
