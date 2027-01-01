import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// The size of a queue takes several commands at once. With no Redis each of
/// them fails, and the caller is told so in the words of one.
void main() {
  for (final engine in ['list', 'stream']) {
    test('a route that asks for the size of a $engine queue while Redis is '
        'away answers 503', () async {
      final app = Application.configure(basePath: '.')
          .withRedis()
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'QUEUE_CONNECTION': 'redis',
            'QUEUE_REDIS_ENGINE': engine,
            'REDIS_URL': 'redis://127.0.0.1:1',
          })
          .withLogLevel(LogLevel.emergency)
          .withRouting(
            api: (router) =>
                router.get('/size', (_) async => {'size': await Queue.size()}),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);

      final response = await app.handle(Request.fake(path: '/api/size'));
      expect(response.status, 503);
      expect(response.headers['retry-after'], isNotNull);
      await expectLater(
        app.container.make<QueueManager>().connection().size('default'),
        throwsA(isA<CacheUnreachableException>()),
      );
    });
  }
}
