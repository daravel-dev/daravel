@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// `RouteEntry.idempotent()` on Redis, where two servers share the locks and
/// the answers, against `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'idempotent routes (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  test('two servers run a repeated request once, also when the handler takes '
      'longer than the lock', () async {
    final prefix = 'test_${Random().nextInt(1 << 32)}_';
    var runs = 0;
    Future<Application> server() async {
      final client = RedisClient(RedisConnectionConfig.fromUrl(url));
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'CACHE_STORE': 'shared',
            'CACHE_PREFIX': prefix,
          })
          .withLogLevel(LogLevel.critical)
          .withCacheStore('shared', (_) => RedisStore(client))
          .withRouting(
            apiPrefix: '',
            api: (router) => router
                .post('/orders', (request) async {
                  final run = ++runs;
                  await Future<void>.delayed(
                    const Duration(milliseconds: 3500),
                  );
                  return Response.created({'order': run});
                })
                .idempotent(lockFor: const Duration(seconds: 2)),
          )
          .create();
      await app.boot();
      addTearDown(() async {
        final keys = await client.scan(match: '*$prefix*').toList();
        if (keys.isNotEmpty) {
          await client.del(keys);
        }
        await app.shutdown();
        await client.close();
      });
      return app;
    }

    final servers = [await server(), await server()];
    Future<Response> post(int i) => servers[i % 2].handle(
      Request.fake(
        method: 'POST',
        path: '/orders',
        json: const {'item': 'tea'},
        headers: const {'idempotency-key': 'order-1'},
      ),
    );

    final first = [for (var i = 0; i < 50; i++) post(i)];
    // Past the lock's first two seconds, on both servers.
    await Future<void>.delayed(const Duration(milliseconds: 2800));
    final during = await Future.wait([post(0), post(1)]);
    expect([for (final answer in during) answer.status], [409, 409]);

    final statuses = [
      for (final answer in await Future.wait(first)) answer.status,
    ];
    expect(statuses.where((status) => status == 201), hasLength(1));
    expect(statuses.where((status) => status == 409), hasLength(49));

    for (final answer in await Future.wait([post(0), post(1)])) {
      expect(answer.status, 201);
      expect(answer.headers.first('idempotency-replayed'), 'true');
    }
    expect(runs, 1);
  });
}
