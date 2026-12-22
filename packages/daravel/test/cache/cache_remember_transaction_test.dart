import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Cache.remember` inside `DB.transaction`: such a caller neither waits for
/// the computation of another, which may need the connection its transaction
/// holds, nor computes for others, who would get its error when its
/// transaction ends early.
void main() {
  late Application app;

  Future<void> boot(Map<String, String> env, [String? path]) async {
    app = Application.configure(basePath: path ?? Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'memory',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withRouting(apiPrefix: '', api: _routes)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() => DB.statement('create table notes (body text)'));
  }

  Future<Response> get(String path) => app.handle(Request.fake(path: path));

  for (final store in ['memory', 'file', 'process']) {
    test('a request cancelled in its transaction does not fail another that '
        'asks for the same key ($store)', () async {
      final dir = await Directory.systemTemp.createTemp('remember_tx_');
      addTearDown(() => dir.delete(recursive: true));
      await boot({
        'CACHE_STORE': store,
        'HTTP_CANCEL_ON_TIMEOUT': 'enforce',
      }, dir.path);
      final cancelled = get('/in-transaction');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final healthy = await get('/plain');
      expect((await cancelled).status, 503);
      expect(healthy.status, 200, reason: '${healthy.exception}');
    });
  }

  test('a rollback callback can ask for what the transaction around it is '
      'computing', () async {
    await boot(const {});
    final seen = await app
        .run(
          () => DB.transaction(() async {
            Object? inCallback;
            await Future.wait([
              DB
                  .transaction<void>(() async {
                    DB.afterRollback(() async => inCallback = await _count());
                    await Future<void>.delayed(
                      const Duration(milliseconds: 20),
                    );
                    throw const FormatException();
                  })
                  .onError<FormatException>((_, _) {}),
              // Computes first; its query waits for the savepoint.
              _count(),
            ]);
            return inCallback;
          }),
        )
        .timeout(const Duration(seconds: 6));
    expect(seen, 0);
  });

  test('a caller in a transaction does not wait for one whose query waits '
      'for that transaction', () async {
    await boot(const {});
    final outside = app.run(_count);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final inside = app.run(
      () => DB.transaction(() async {
        await DB.table('notes').insert({'body': 'x'});
        return _count();
      }),
    );
    // SQLite gives up after 5 seconds.
    expect(
      await Future.wait([outside, inside]).timeout(const Duration(seconds: 3)),
      [1, 1],
    );
  });

  test('nor for the lock of one in another isolate or process', () async {
    await boot(const {});
    await app.run(() async {
      final other = Cache.lock(
        'remember:count',
        ttl: const Duration(minutes: 1),
      );
      expect(await other.acquire(), isTrue);
      expect(
        await DB.transaction(_count).timeout(const Duration(seconds: 3)),
        0,
      );
      expect(await Cache.get<int>('count'), 0, reason: 'it is stored too');
      expect(await DB.transaction(_count), 0);
      expect(_computed, 1, reason: 'found by the next caller');
    });
  });

  setUp(() => _computed = 0);
}

int _computed = 0;

Future<int> _count() =>
    Cache.remember<int>('count', const Duration(minutes: 1), () async {
      _computed++;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      return DB.table('notes').count();
    });

void _routes(Router router) {
  router
      .get('/in-transaction', (_) async => {'n': await DB.transaction(_count)})
      .timeout(const Duration(milliseconds: 200));
  router.get('/plain', (_) async => {'n': await _count()});
}
