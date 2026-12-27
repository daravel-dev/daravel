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

  for (final refusal in [
    "NOPERM User app has no permissions to access the 'c' channel",
    "ERR unknown command 'SUBSCRIBE', with args beginning with: 'c'",
  ]) {
    test('refused: $refusal', () async {
      redis.answer = (args, _) =>
          args.first == 'SUBSCRIBE' ? '-$refusal' : null;
      final subscription = client.subscribe(['c']);
      await expectLater(
        subscription.ready.timeout(_bound),
        throwsA(
          isA<RedisCommandException>().having(
            (error) => error.message,
            'message',
            refusal,
          ),
        ),
      );
      // It asks again, and hears the messages once it may.
      final heard = subscription.messages.first;
      var tries = 0;
      redis.answer = (args, connection) {
        if (args.first != 'SUBSCRIBE' || tries++ > 0) return null;
        return '*3\r\n\$9\r\nsubscribe\r\n\$1\r\nc\r\n:1\r\n'
            '*3\r\n\$7\r\nmessage\r\n\$1\r\nc\r\n\$2\r\nhi';
      };
      expect((await heard.timeout(_bound)).payload, 'hi');
      await subscription.cancel();
    });
  }

  test('refused for now only: it waits', () async {
    var tries = 0;
    redis.answer = (args, _) => args.first != 'SUBSCRIBE'
        ? null
        : tries++ == 0
        ? '-LOADING Redis is loading the dataset in memory'
        : '*3\r\n\$9\r\nsubscribe\r\n\$1\r\nc\r\n:1';
    final subscription = client.subscribe(['c']);
    await subscription.ready.timeout(_bound);
    expect(tries, 2);
    await subscription.cancel();
  });

  test('refused, and nobody waits for it: no uncaught error', () async {
    redis.answer = (args, _) => args.first == 'SUBSCRIBE' ? '-NOPERM no' : null;
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final subscription = client.subscribe(['c']);
      await asked();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await subscription.cancel();
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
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

  test('says each time it is confirmed again', () async {
    redis.answer = (args, _) => args.first == 'SUBSCRIBE'
        ? '*3\r\n\$9\r\nsubscribe\r\n\$1\r\nc\r\n:1'
        : null;
    final subscription = client.subscribe(['c']);
    var resumed = 0;
    subscription.resumed.listen((_) => resumed++);
    await subscription.ready.timeout(_bound);
    for (var times = 1; times <= 2; times++) {
      expect(resumed, times - 1);
      expect(subscription.away, isFalse);
      final again = subscription.resumed.first;
      redis
        ..mode = FakeRedisMode.dropping
        ..mode = FakeRedisMode.up;
      final watch = Stopwatch()..start();
      while (!subscription.away && watch.elapsed < _bound) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(subscription.away, isTrue);
      await again.timeout(_bound);
      expect(subscription.away, isFalse);
    }
    await subscription.cancel();
    expect(resumed, 2);
    await expectLater(subscription.resumed, emitsDone);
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

  // A user made with `~* +@all` alone has no channel, since Redis 7.
  test(
    'against Redis: the relay of broadcasts says that its user has no right '
    'to the channel, and starts once it has',
    () async {
      final config = RedisConnectionConfig.fromUrl(url!);
      final admin = RedisClient(config);
      addTearDown(admin.close);
      final user = 'daravel_relay_${DateTime.now().microsecondsSinceEpoch}';
      Future<void> allow(List<String> rules) =>
          admin.command(['ACL', 'SETUSER', user, ...rules]);
      await allow(['on', '>secret', '~*', '+@all', 'resetchannels']);
      addTearDown(() => admin.command(['ACL', 'DELUSER', user]));
      final client = RedisClient(
        RedisConnectionConfig(
          host: config.host,
          port: config.port,
          database: config.database,
          username: user,
          password: 'secret',
        ),
      );
      final prefix = '$user:';
      addTearDown(() async {
        await allow(['allchannels']);
        await for (final key in client.scan(match: '$prefix*')) {
          await client.del([key]);
        }
        await client.close();
      });
      final relay = RedisBroadcastRelay(
        client,
        state: RedisChannelState(client, server: 'one', prefix: prefix),
        prefix: prefix,
      );
      for (var i = 0; i < 2; i++) {
        await expectLater(
          relay.start((_, _) {}).timeout(_bound),
          throwsA(
            isA<RedisCommandException>().having(
              (e) => e.code,
              'code',
              'NOPERM',
            ),
          ),
        );
      }
      await allow(['allchannels']);
      await relay.start((_, _) {}).timeout(_bound);
      await relay.close();
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}

const Duration _bound = Duration(seconds: 3);
