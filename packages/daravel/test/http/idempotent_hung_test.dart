import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `RouteEntry.idempotent()` when the handler never ends: its key does not
/// stay locked for ever. The locks last 100 ms here, which `idempotent()`
/// itself refuses, so the middleware is named directly.
void main() {
  late Application app;
  late int runs;
  late MemoryHandler log;

  Future<void> boot(Duration timeout) async {
    runs = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=',
        })
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (_) async {
                if (++runs == 1) {
                  await Completer<void>().future;
                }
                return Response.created({'order': runs});
              })
              .middleware(const [
                IdempotentMiddleware(lockFor: Duration(milliseconds: 100)),
              ])
              .timeout(timeout),
        )
        .create();
    await app.boot();
    log = await app.run(() async => Log.spy());
    addTearDown(app.shutdown);
  }

  Future<int> send() async => (await app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: const {'item': 'tea'},
      headers: {'accept': 'application/json', 'idempotency-key': 'key-1'},
    ),
  )).status;

  /// Runs [scene], which begins with a [boot]. A machine that holds this
  /// isolate up for longer than the lock lasts lets it expire: the middleware
  /// logs that, and a repeat may then run beside the handler, as it says. Such
  /// a scene proves nothing and is played again, five times at most: a lock
  /// that is never extended still fails.
  Future<void> whileLocked(Future<void> Function() scene) async {
    for (var left = 4; ; left--) {
      try {
        return await scene();
      } on TestFailure {
        final expired = log.records.any(
          (record) => record.message.contains('request expired; a repeat'),
        );
        if (left == 0 || !expired) {
          rethrow;
        }
        await app.shutdown();
      }
    }
  }

  test(
    'gives its key back after 30 times lockFor, and says so',
    () => whileLocked(() async {
      await boot(const Duration(milliseconds: 200));
      expect(await send(), 503, reason: 'the request timed out');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(await send(), 409, reason: 'the handler still runs');
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      expect(await send(), 201);
      expect(runs, 2);
      expect(
        log.records.map((record) => record.message),
        contains(contains('its handler has run for longer than 3 s')),
      );
    }),
  );

  test(
    'keeps it for as long as the request may take',
    () => whileLocked(() async {
      await boot(const Duration(seconds: 5));
      final first = send();
      await Future<void>.delayed(const Duration(milliseconds: 4200));
      expect(await send(), 409);
      expect(await first, 503);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await send(), 201);
    }),
  );
}
