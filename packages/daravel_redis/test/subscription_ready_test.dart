import 'dart:async';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `ready` of a subscription ends: with the first confirmation, or with an
/// error when the subscription is cancelled before one.
void main() {
  late FakeRedis redis;
  late RedisClient client;

  setUp(() async {
    redis = await FakeRedis.listen();
    redis.answer = (args, _) =>
        args.first == 'SUBSCRIBE' ? FakeRedis.later : null;
    client = RedisClient(RedisConnectionConfig(port: redis.port));
  });
  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  Future<void> asked() async {
    final watch = Stopwatch()..start();
    while (!redis.commands.contains('SUBSCRIBE')) {
      if (watch.elapsed > _bound) {
        fail('no SUBSCRIBE came');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  final cancelled = throwsA(isA<RedisConnectionException>());

  test('cancelled before the server confirms', () async {
    final subscription = client.subscribe(['c']);
    final ready = expectLater(subscription.ready.timeout(_bound), cancelled);
    await asked();
    await subscription.cancel();
    await ready;
    // Who asks only now hears the same.
    await expectLater(subscription.ready.timeout(_bound), cancelled);
  });

  test('cancelled while it connects', () async {
    final subscription = client.subscribe(['c']);
    final ready = expectLater(subscription.ready.timeout(_bound), cancelled);
    await subscription.cancel();
    await ready;
  });

  test('cancelled between two tries to connect', () async {
    await redis.stop();
    final subscription = client.subscribe(['c']);
    final ready = expectLater(subscription.ready.timeout(_bound), cancelled);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await subscription.cancel();
    await ready;
  });

  test('the client closes', () async {
    final subscription = client.subscribe(['c']);
    final ready = expectLater(subscription.ready.timeout(_bound), cancelled);
    await asked();
    await client.close();
    await ready;
  });

  test('nobody waits for it: cancelling is no uncaught error', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final subscription = client.subscribe(['c']);
      await asked();
      await subscription.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
  });

  test('confirmed, and cancelled after that', () async {
    final subscription = client.subscribe(['c']);
    await asked();
    redis.say(1, ['*3\r\n\$9\r\nsubscribe\r\n\$1\r\nc\r\n:1']);
    await subscription.ready.timeout(_bound);
    await subscription.cancel();
    await subscription.ready.timeout(_bound);
  });

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  test(
    'against Redis: cancelled at once, or closed with its client',
    () async {
      final client = RedisClient(RedisConnectionConfig.fromUrl(url!));
      addTearDown(client.close);
      final first = client.subscribe(['a']);
      final second = client.subscribe(['b']);
      final waits = [
        expectLater(first.ready.timeout(_bound), cancelled),
        expectLater(second.ready.timeout(_bound), cancelled),
      ];
      await first.cancel();
      await client.close();
      await Future.wait(waits);
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}

const Duration _bound = Duration(seconds: 3);
