import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The numbers with which every command would fail, by a message that does
/// not name them.
void main() {
  Future<void> boot(Map<String, String> env) async {
    final app = Application.configure(basePath: '.')
        .withRedis()
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    await app.shutdown();
  }

  for (final (name, bad) in [
    ('REDIS_MAX_IN_FLIGHT', '0'),
    ('REDIS_MAX_IN_FLIGHT', '-1'),
    ('REDIS_CONNECT_TIMEOUT', '0'),
  ]) {
    test('$name=$bad stops the start and is named', () async {
      await expectLater(
        boot({name: bad}),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains(bad)),
          ),
        ),
      );
    });
  }

  test('a command timeout of 0 is none', () {
    return boot({'REDIS_MAX_IN_FLIGHT': '1', 'REDIS_COMMAND_TIMEOUT': '0'});
  });

  test('REDIS_MAX_IN_FLIGHT=0 refused each command', () async {
    final redis = await TestRedis.start();
    final client = RedisClient(
      RedisConnectionConfig.fromUrl(redis.url).copyWith(maxInFlight: 0),
    );
    addTearDown(client.close);
    await expectLater(
      client.command(['PING']),
      throwsA(isA<RedisOverloadedException>()),
    );
  });
}
