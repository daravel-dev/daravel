import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

void main() {
  test('an empty REDIS_HOST is the default one', () {
    for (final blank in ['', '  ', 'null']) {
      final env = Env.fromMap({'REDIS_HOST': blank});
      expect(RedisConnectionConfig.fromEnv(env).host, '127.0.0.1');
    }
  });
}
