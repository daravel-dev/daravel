import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

Application redisApp(int port) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'REDIS_HOST': '127.0.0.1',
          'REDIS_PORT': '$port',
          'CACHE_STORE': 'redis',
          'CACHE_LIMITER': 'redis',
          'QUEUE_CONNECTION': 'redis',
          'QUEUE_UNIQUE_LOCK_STORE': 'redis',
        })
        .withLogLevel(LogLevel.critical)
        .withRedis()
        .create();

/// A listener that never answers, and who connected to it.
Future<(int, List<Socket>)> listen() async {
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accepted = <Socket>[];
  listener.listen(accepted.add);
  addTearDown(() async {
    for (final socket in accepted) {
      socket.destroy();
    }
    await listener.close();
  });
  return (listener.port, accepted);
}

/// `withRedis()` connects on first use, not at boot: an application whose
/// Redis is down or not yet reachable (a command, a deploy step, tests)
/// boots, and its first Redis command is the first to fail.
void main() {
  test('boot with every store on Redis opens no connection; the first '
      'use does', () async {
    // A listener that never answers: it counts who connects.
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = <Socket>[];
    listener.listen(accepted.add);
    addTearDown(() async {
      for (final socket in accepted) {
        socket.destroy();
      }
      await listener.close();
    });

    final app = redisApp(listener.port);
    await app.boot();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(accepted, isEmpty, reason: 'boot connected to Redis');

    // The counter works: the first cache read connects.
    unawaited(
      app
          .run(() => Cache.get<Object?>('k'))
          .timeout(const Duration(seconds: 2))
          .then<void>((_) {}, onError: (Object _) {}),
    );
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (accepted.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(accepted, isNotEmpty, reason: 'the first use connects');
    for (final socket in accepted) {
      socket.destroy();
    }
    await app.shutdown();
  });

  test('boot succeeds with nothing listening at the Redis address', () async {
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    final app = redisApp(port);
    await app.boot().timeout(const Duration(seconds: 10));
    expect(app.container.make<CacheManager>(), isNotNull);
    await app.shutdown();
  });

  test('RedisManager.close() leaves the manager usable', () async {
    final (port, _) = await listen();
    final app = redisApp(port);
    await app.boot();
    final manager = app.container.make<RedisManager>();
    final before = manager.connection();
    await manager.close();
    expect(before.isClosed, isTrue);
    expect(manager.connection().isClosed, isFalse);
    await app.shutdown();
  });

  test('a Redis connection asked for while RedisManager.close() closes the '
      'others is closed at the shutdown', () async {
    final (port, _) = await listen();
    final app = redisApp(port);
    await app.boot();
    final manager = app.container.make<RedisManager>()..connection();
    final closing = manager.close();
    final meanwhile = manager.connection('cache');
    await closing;
    expect(manager.clients['cache'], same(meanwhile));
    expect(meanwhile.isClosed, isFalse);
    await app.shutdown();
    expect(meanwhile.isClosed, isTrue);
  });

  group('after the shutdown a Redis connection is refused, since nothing '
      'would close it any more', () {
    final refused = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('the application has shut down'),
      ),
    );

    test('for work that outlives the application', () async {
      final (port, accepted) = await listen();
      final app = redisApp(port);
      await app.boot();
      final manager = app.container.make<RedisManager>();
      final before = manager.connection();
      final shutDown = Completer<void>();
      final work = app.run(() async {
        await shutDown.future;
        return Redis.get('k');
      });
      final outcome = expectLater(work, refused);
      await app.shutdown();
      expect(before.isClosed, isTrue);
      shutDown.complete();
      await outcome;
      expect(() => manager.connection('cache'), refused);
      expect(manager.clients, isEmpty);
      expect(accepted, isEmpty);
    });

    test('also when Redis was not used before', () async {
      final (port, accepted) = await listen();
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'REDIS_HOST': '127.0.0.1',
            'REDIS_PORT': '$port',
          })
          .withLogLevel(LogLevel.critical)
          .withRedis()
          .create();
      await app.boot();
      expect(app.container.resolved<RedisManager>(), isNull);
      await app.shutdown();
      await expectLater(app.run(() async => Redis.get('k')), refused);
      expect(accepted, isEmpty);
    });
  });
}
