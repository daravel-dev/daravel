import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The `process` cache of a server with several isolates, whose coordinator
/// has more calls waiting than it takes, or answers none in time: a cache that
/// cannot serve now, as Redis when it is gone.
void main() {
  /// The store of a coordinator that takes no call.
  ProcessStore full() {
    final coordinator = Coordinator(maxQueue: 0)
      ..register(ProcessCacheService(MemoryStore()));
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    return ProcessStore(channel);
  }

  /// The store of a coordinator that never answers.
  ProcessStore silent() {
    final port = ReceivePort();
    addTearDown(port.close);
    final channel = RemoteCoordinatorChannel(port.sendPort);
    addTearDown(channel.close);
    return ProcessStore(channel, timeout: const Duration(milliseconds: 50));
  }

  for (final (name, store) in [('a full queue', full), ('no answer', silent)]) {
    group('$name:', () {
      test('a read is an error, not a miss, also through tags', () async {
        final cache = CacheRepository(store());
        final unreachable = throwsA(
          allOf(isA<CacheUnreachableException>(), isA<CoordinatorException>()),
        );
        await expectLater(cache.get<String>('k'), unreachable);
        await expectLater(cache.many(['k']), unreachable);
        await expectLater(cache.tags(['t']).get<String>('k'), unreachable);
        await expectLater(cache.tags(['t']).many(['k']), unreachable);
        await expectLater(cache.put('k', 1), unreachable);
      });

      test('remember and flexible compute without the store', () async {
        final cache = CacheRepository(store());
        expect(await cache.remember('k', null, () => 'made'), 'made');
        expect(
          await cache.flexible('k', (
            const Duration(seconds: 1),
            const Duration(seconds: 9),
          ), () => 'made'),
          'made',
        );
      });

      test('a request that reads it gets a 503 with Retry-After', () async {
        final busy = store();
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withCacheStore('busy', (_) => busy)
            .withRouting(
              apiPrefix: '',
              api: (router) => router.get(
                '/read',
                (_) => Cache.store('busy').get<String>('k'),
              ),
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        final response = await TestClient(app).get('/read');
        response
          ..assertStatus(503)
          ..assertHeader('retry-after');
      });
    });
  }

  test('an error of the service itself stays a 500', () async {
    final coordinator = Coordinator();
    addTearDown(coordinator.close);
    final channel = RemoteCoordinatorChannel(coordinator.listen());
    addTearDown(channel.close);
    await expectLater(
      ProcessStore(channel).get('k'), // No such service.
      throwsA(
        allOf(
          isA<CoordinatorException>(),
          isNot(isA<CacheUnreachableException>()),
        ),
      ),
    );
  });
}
