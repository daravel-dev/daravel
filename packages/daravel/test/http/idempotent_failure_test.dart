import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/lock_time.dart';

/// `RouteEntry.idempotent()` when the first request fails: one key runs the
/// handler at most once, since a handler that fails may have written before
/// it did. Only what failed before the handler gives the key back.
void main() {
  late Application app;
  late MemoryHandler log;
  late int runs;

  Future<void> boot(
    void Function(Router router) routes, {
    Map<String, String> env = const {},
  }) async {
    runs = 0;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'process',
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withExceptions(
          (e) => e
            ..report<_Unreportable>((_, _, _) => throw StateError('no table'))
            ..render<_Rendered>(
              (_, _) async => Response.json(const {'ok': false}),
            ),
        )
        .withRouting(apiPrefix: '', api: routes)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    log = await app.run(() async => Log.spy());
    await app.run(
      () => DB.statement('create table orders (id integer primary key)'),
    );
    await const CreateCacheTable().up(
      SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
    );
  }

  Future<Response> send(
    String path, {
    String key = 'key-1',
    Object? body = const {'item': 'tea'},
  }) => app.handle(
    Request.fake(
      method: 'POST',
      path: path,
      json: body,
      headers: {'accept': 'application/json', 'idempotency-key': key},
    ),
  );

  /// The answer to a repeat once the first try has ended, whenever that is.
  Future<Response> sendOnceEnded(String path) async {
    final watch = Stopwatch()..start();
    while (true) {
      final response = await send(path);
      if (response.status != 409 ||
          watch.elapsed > const Duration(seconds: 15)) {
        return response;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// An order that is committed, whatever becomes of the request.
  Future<void> commit() async {
    runs++;
    await DB.transaction(() => DB.table('orders').insertGetId({'id': null}));
  }

  Future<int> orders() => app.run(() => DB.table('orders').count());

  Future<Object?> json(Response response) async =>
      jsonDecode(await response.bodyText());

  group('a handler that committed and then failed does not run again:', () {
    for (final (name, status, fail) in <(String, int, Object? Function())>[
      ('an error', 500, () => throw StateError('after the commit')),
      ('a 500 it answers', 500, () => Response.json(const {}, status: 500)),
      (
        'a 503 it answers',
        503,
        () => Response.json(const {'message': 'later'}, status: 503),
      ),
      ('an abort', 502, () => throw const HttpException(502, 'Bad Gateway')),
      ('a cache that is gone', 503, () => throw const _CacheGone()),
      (
        'a full pool',
        503,
        () =>
            throw PoolExhaustedException('sqlite', const Duration(seconds: 1)),
      ),
      (
        'an open breaker',
        503,
        () => throw const HttpException(
          503,
          'The payment provider is down.',
          headers: {'retry-after': '30'},
        ),
      ),
    ]) {
      test(name, () async {
        await boot(
          (r) => r.post('/orders', (_) async {
            await commit();
            return fail();
          }).idempotent(),
        );
        final first = await send('/orders');
        expect(first.status, status);
        expect(first.headers.has('idempotency-replayed'), isFalse);
        final body = await first.bodyText();
        for (var i = 0; i < 3; i++) {
          final again = await send('/orders');
          expect(again.status, status);
          expect(again.headers['idempotency-replayed'], 'true');
          expect(
            again.headers.has('retry-after'),
            isFalse,
            reason: 'coming back under this key changes nothing',
          );
          expect(await again.bodyText(), body);
        }
        expect(await orders(), 1);
        await send('/orders', key: 'key-2');
        expect(await orders(), 2, reason: 'a new key is a new request');
      });
    }

    test('an answer that cannot be rendered', () async {
      await boot(
        (r) => r.post('/orders', (_) async {
          await commit();
          return Object();
        }).idempotent(),
      );
      expect((await send('/orders')).status, 500);
      final again = await send('/orders');
      expect(again.status, 500);
      expect(again.headers['idempotency-replayed'], 'true');
      expect(await orders(), 1);
    });

    test('an error whose reporter fails too', () async {
      await boot(
        (r) => r.post('/orders', (_) async {
          await commit();
          throw const _Unreportable();
        }).idempotent(),
      );
      try {
        expect((await send('/orders')).status, 500);
      } on StateError {
        // Nobody renders it here; the server answers 500.
      }
      final again = await send('/orders');
      expect(again.status, 500);
      expect(again.headers['idempotency-replayed'], 'true');
      expect(await orders(), 1);
    });

    test('an error the application renders below 400', () async {
      await boot(
        (r) => r.post('/orders', (_) async {
          await commit();
          throw const _Rendered();
        }).idempotent(),
      );
      expect((await send('/orders')).status, 200);
      final again = await send('/orders');
      expect(again.headers['idempotency-replayed'], 'true');
      expect(await json(again), {'ok': false});
      expect(await orders(), 1);
    });

    for (final store in ['process', 'database']) {
      test('its request was cancelled at the timeout, with the $store '
          'store', () async {
        final goesOn = Completer<void>();
        // The limit holds for the repeats too: a machine under load needs
        // more than an instant to find the key taken.
        await boot(
          (r) => r
              .post('/orders', (_) async {
                await commit();
                await goesOn.future;
                return Response.created(await DB.table('orders').first());
              })
              .timeout(const Duration(seconds: 2))
              .idempotent(store: store),
          env: const {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'},
        );
        final first = await send('/orders');
        expect(first.status, 503);
        final running = await send('/orders');
        expect(running.status, 409);
        expect(running.headers['retry-after'], '1');
        goesOn.complete();
        final again = await sendOnceEnded('/orders');
        expect(again.status, 503);
        expect(again.headers['idempotency-replayed'], 'true');
        expect(await json(again), await json(first));
        expect(await orders(), 1);
      });
    }
  });

  group('what failed before the handler gives the key back:', () {
    test('the declared validation, whose query found no connection', () async {
      var full = true;
      await boot(
        (r) => r
            .post('/orders', (_) async {
              await commit();
              return Response.created(const {});
            })
            .validates(
              _Form(() {
                if (full) {
                  throw PoolExhaustedException(
                    'sqlite',
                    const Duration(seconds: 1),
                  );
                }
              }),
            )
            .idempotent(),
      );
      expect((await send('/orders')).status, 503);
      expect(runs, 0);
      full = false;
      expect((await send('/orders')).status, 201);
      expect(await orders(), 1);
    });

    test('the same, cancelled at the timeout', () async {
      var slow = true;
      final goesOn = Completer<void>();
      await boot(
        (r) => r
            .post('/orders', (_) async {
              await commit();
              return Response.created(const {});
            })
            .validates(
              _Form(() async {
                if (slow) {
                  await goesOn.future;
                  await DB.select('select 1');
                }
              }),
            )
            .timeout(const Duration(seconds: 2))
            .idempotent(store: 'database'),
        env: const {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'},
      );
      expect((await send('/orders')).status, 503);
      expect(runs, 0);
      slow = false;
      goesOn.complete();
      final second = await sendOnceEnded('/orders');
      expect(second.status, 201);
      expect(second.headers.has('idempotency-replayed'), isFalse);
      expect(runs, 1);
      expect(await orders(), 1);
    });
  });

  group('a store that is away', () {
    Future<List<Response>> refuseFifty(Object failure) async {
      await boot(
        (r) => r.post('/orders', (_) => 'ok').idempotent(store: 'away'),
      );
      app.container.make<CacheManager>().extend('away', () => _Away(failure));
      return [for (var i = 0; i < 50; i++) await send('/orders', key: 'k$i')];
    }

    test('refuses every request, and is a line a second in the log', () async {
      final watch = Stopwatch()..start();
      for (final response in await refuseFifty(const _CacheGone())) {
        expect(response.status, 503);
        expect(response.headers['retry-after'], isIn(['1', '2', '3']));
      }
      expect(
        log.records.length,
        lessThanOrEqualTo(watch.elapsed.inSeconds + 1),
      );
      final first = log.records.first;
      expect(first.message, contains('POST /orders'));
      expect('${first.error}', contains('the cache is gone'));
      expect(first.stackTrace, isNotNull);
    });

    test('in the middle of a write of its own, which may have happened: the '
        'request has not run all the same', () async {
      final answers = await refuseFifty(
        UnknownWriteException(
          'sqlite',
          'insert into cache_locks',
          const [],
          const SocketException('connection reset'),
        ),
      );
      expect(answers.first.status, 503);
      expect(answers.first.headers['retry-after'], '1');
    });
  });

  test('an answer the store did not take is written once the store is back, '
      'and until then the key stays taken', () async {
    await boot(
      (r) => r
          .post('/orders', (_) async {
            await commit();
            // The store goes away while the handler runs.
            await DB.statement('alter table cache rename to cache_gone');
            return Response.created({'order': runs});
          })
          .idempotent(store: 'database', lockFor: const Duration(seconds: 2)),
    );
    addTearDown(Clock.restore);
    Clock.freeze();
    expect((await send('/orders')).status, 201);
    Future<void> back() =>
        app.run(() => DB.statement('alter table cache_gone rename to cache'));
    // Longer than the lock lasts by itself: its table works.
    await lockTime(const Duration(seconds: 3));
    expect((await send('/orders')).status, 503, reason: 'cannot be read');
    await back();
    final soon = await send('/orders');
    expect(soon.status, anyOf(409, 201));
    final again = await sendOnceEnded('/orders');
    expect(again.status, 201);
    expect(again.headers['idempotency-replayed'], 'true');
    expect(await json(again), {'order': 1});
    expect(await orders(), 1);
    expect(
      log.records.map((record) => record.message),
      contains(contains('could not be stored yet')),
    );
  });
}

final class _CacheGone implements CacheUnreachableException {
  const _CacheGone();

  @override
  String toString() => 'the cache is gone';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Fails whatever it is asked for.
final class _Away implements LockRefreshingCacheStore {
  _Away(this._failure);

  final Object _failure;

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Object? noSuchMethod(Invocation invocation) => Future<Never>.error(_failure);
}

/// An error whose reporter throws.
final class _Unreportable implements Exception {
  const _Unreportable();
}

/// An error the application answers with a 200.
final class _Rendered implements Exception {
  const _Rendered();
}

/// Declared validation that asks something first.
final class _Form extends FormRequest {
  _Form(this._before);

  final FutureOr<void> Function() _before;

  @override
  Future<bool> authorize(Request request) async {
    await _before();
    return true;
  }

  @override
  Map<String, Object> rules(Request request) => const {'item': 'required'};
}
