import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A script may answer any error, after it has written: only the server's own
/// refusal means that it did not run and may be sent again.
void main() {
  const sha = 'f1b9d8a3c0e4a3b2f1b9d8a3c0e4a3b2f1b9d8a3';
  late FakeRedis redis;
  late int runs;

  setUp(() async {
    redis = await FakeRedis.listen();
    runs = 0;
  });
  tearDown(() => redis.stop());

  void answersScripts(String error) => redis.answer = (args, _) {
    switch (args.first.toUpperCase()) {
      case 'EVAL' || 'EVALSHA' || 'FCALL':
        runs++;
        return '-$error';
      case 'CLUSTER':
        return '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
            ':${redis.port}';
    }
    return null;
  };

  for (final (name, scheme) in [
    ('server', 'redis'),
    ('cluster', 'redis+cluster'),
  ]) {
    group('on a $name', () {
      late RedisClient client;
      setUp(() {
        client = RedisClient(
          RedisConnectionConfig.fromUrl('$scheme://127.0.0.1:${redis.port}'),
        );
      });
      tearDown(() => client.close());

      for (final error in [
        'READONLY order is finalized',
        'MASTERDOWN the captain is asleep',
        'ERR Error running script: order -READONLY for now',
        'MOVED to another warehouse',
        'ASK the manager first',
        'TRYAGAIN later',
        'TRYAGAIN Multiple keys request rejected by application',
        "READONLY You can't write to a finalized order",
        'READONLY Can not run script with write flag on Sundays',
        "MASTERDOWN Link with MASTER is down, says the captain",
        'MOVED 1 127.0.0.1:7 script: $sha, on @user_script:3.',
        'TRYAGAIN Multiple keys request during rehashing of slot '
            'script: $sha, on @user_script:3.',
      ]) {
        test('a script that answers "$error" runs once', () async {
          answersScripts(error);
          final script = RedisScript('return redis.error_reply("$error")');
          await expectLater(
            client.eval(script, keys: ['orders']),
            throwsA(
              isA<RedisCommandException>().having(
                (e) => e.message,
                'message',
                error,
              ),
            ),
          );
          expect(runs, 1);
          await expectLater(
            client.command(['FCALL', 'finalize', 1, 'orders']),
            throwsA(isA<RedisCommandException>()),
          );
          expect(runs, 2);
        });
      }
    });
  }

  // What a replica says to a script: it lets none write, so that nothing was
  // written before.
  for (final error in [
    "READONLY You can't write against a read only replica.",
    "READONLY You can't write against a read only replica. "
        'script: $sha, on @user_script:3.',
    "READONLY You can't write against a read only replica. "
        'script: finalize, on @user_function:12.',
    'READONLY Can not run script with write flag on readonly replica',
    "MASTERDOWN Link with MASTER is down and replica-serve-stale-data is set "
        "to 'no'.",
    "MASTERDOWN Link with MASTER is down, replica-serve-stale-data is set to "
        "'no' and 'allow-stale' flag is not set on the script.",
  ]) {
    test('a script refused with "$error" is sent once more', () async {
      answersScripts(error);
      final client = RedisClient(RedisConnectionConfig(port: redis.port));
      addTearDown(client.close);
      await expectLater(
        client.eval(RedisScript('return 1'), keys: ['orders']),
        throwsA(isA<RedisUnavailableException>()),
      );
      expect(runs, 2);
    });
  }
}
