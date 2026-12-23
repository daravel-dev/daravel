import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

/// `RouteEntry.idempotent()` inside a transaction that a middleware opened
/// around the route: the answer is one only once that transaction committed.
void main() {
  late Application app;
  late MemoryHandler log;
  late int runs;

  /// What the middleware around the route does with the next request.
  late Future<Response> Function(Future<Response> Function() route) around;

  Future<void> boot({
    String store = 'process',
    FutureOr<Object?> Function()? answer,
    FutureOr<void> Function()? before,
    Duration timeout = const Duration(milliseconds: 400),
    Map<String, String> env = const {},
  }) async {
    runs = 0;
    around = (route) => DB.transaction(route);
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': store,
          'LOG_CHANNEL': 'null',
          ...env,
        })
        .withDatabaseConnection(
          'other',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (_) async {
                runs++;
                await DB.table('orders').insertGetId({'id': null});
                return await answer?.call() ?? Response.created({'run': runs});
              })
              .middleware([_Around((route) => around(route))])
              .validates(_Form(() => before?.call()))
              .timeout(timeout)
              .idempotent(lockFor: const Duration(seconds: 2)),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    log = await app.run(() async => Log.spy());
    await app.run(() async {
      await DB.statement('create table orders (id integer primary key)');
      await DB.statement(
        'create table lines (order_id integer references orders (id) '
        'deferrable initially deferred)',
      );
    });
    await const CreateCacheTable().up(
      SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
    );
  }

  Future<Response> send() => app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: const {'item': 'tea'},
      headers: const {'accept': 'application/json', 'idempotency-key': 'k'},
    ),
  );

  Future<int> orders() => app.run(() => DB.table('orders').count());

  /// The next request runs the handler, and the one after gets its answer.
  Future<void> runsAgain() async {
    final before = runs;
    around = (route) => DB.transaction(route);
    final second = await send();
    expect(second.status, 201);
    expect(second.headers.has('idempotency-replayed'), isFalse);
    expect(runs, before + 1);
    expect(await orders(), 1);
    final third = await send();
    expect(third.headers['idempotency-replayed'], 'true');
    expect(jsonDecode(await third.bodyText()), {'run': runs});
    expect(await orders(), 1);
  }

  for (final store in ['process', 'database']) {
    group('with the $store store', () {
      test('an answer is kept once it committed', () async {
        await boot(store: store);
        await runsAgain();
      });

      test('a rollback after the answer leaves nothing', () async {
        await boot(store: store);
        around = (route) => DB.transaction(() async {
          expect((await route()).status, 201);
          throw const HttpException(500, 'after the route');
        });
        expect((await send()).status, 500);
        expect(await orders(), 0);
        await runsAgain();
      });

      test('nor does a COMMIT that fails', () async {
        await boot(store: store);
        around = (route) => DB.transaction(() async {
          final response = await route();
          await DB.statement('insert into lines (order_id) values (999)');
          return response;
        });
        expect((await send()).status, 500);
        expect(await orders(), 0);
        await runsAgain();
      });

      test('nor does a request that is cancelled after the answer', () async {
        await boot(
          store: store,
          env: const {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'},
        );
        around = (route) => DB.transaction(() async {
          final response = await route();
          await Future<void>.delayed(const Duration(milliseconds: 700));
          return response;
        });
        expect((await send()).status, 503);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(await orders(), 0);
        await runsAgain();
      });
    });
  }

  test('the key is taken until the transaction has ended', () async {
    await boot();
    final answered = Completer<void>();
    final end = Completer<void>();
    around = (route) => DB.transaction(() async {
      final response = await route();
      answered.complete();
      await end.future;
      return response;
    });
    final first = send();
    await answered.future;
    around = (route) => route();
    final meanwhile = await send();
    expect(meanwhile.status, 409);
    expect(meanwhile.headers['retry-after'], '1');
    end.complete();
    expect((await first).status, 201);
    final again = await send();
    expect(again.status, 201);
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
  });

  test('a retry of the transaction runs the handler again', () async {
    await boot();
    var tries = 0;
    around = (route) => DB.transaction(() async {
      final response = await route();
      if (++tries == 1) {
        throw SqliteException(extendedResultCode: 5, message: 'busy');
      }
      return response;
    }, attempts: 2);
    final response = await send();
    expect(response.status, 201);
    expect(response.headers.has('idempotency-replayed'), isFalse);
    expect(runs, 2);
    expect(await orders(), 1);
  });

  test('a second try that fails before the handler is not kept for the first '
      'one', () async {
    var tries = 0;
    await boot(
      before: () => ++tries == 2
          ? throw PoolExhaustedException('sqlite', const Duration(seconds: 1))
          : null,
    );
    around = (route) => DB.transaction(() async {
      final response = await route();
      if (tries == 1) {
        throw SqliteException(extendedResultCode: 5, message: 'busy');
      }
      return response;
    }, attempts: 2);
    expect((await send()).status, 503);
    expect(runs, 1);
    expect(await orders(), 0);
    await runsAgain();
  });

  test('a handler that ends after the rollback leaves nothing', () async {
    final end = Completer<void>();
    await boot(
      answer: () async {
        await end.future;
        return null;
      },
    );
    late Future<Response> late;
    around = (route) => DB.transaction(() async {
      late = route();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      throw const HttpException(500, 'before the handler ended');
    });
    expect((await send()).status, 500);
    around = (route) => route();
    expect((await send()).status, 409, reason: 'it still runs');
    end.complete();
    expect((await late).status, 201);
    await runsAgain();
  });

  test('the answer of one that ends after the commit is kept', () async {
    final end = Completer<void>();
    await boot(
      answer: () async {
        await end.future;
        return null;
      },
    );
    around = (route) async {
      late Future<Response> late;
      await DB.transaction(() async {
        late = route();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      end.complete();
      return late;
    };
    expect((await send()).status, 201);
    around = (route) => route();
    final again = await send();
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
    expect(await orders(), 1);
  });

  test('a key that is lost before the commit is in the log', () async {
    await boot(timeout: const Duration(seconds: 10));
    around = (route) => DB.transaction(() async {
      final response = await route();
      final store = app.container.make<CacheManager>().store();
      await ((store.lockStore ?? store.store) as LockFlushingCacheStore)
          .flushLocks();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      return response;
    });
    expect((await send()).status, 201);
    expect(
      log.records.map((record) => record.message),
      contains(contains('the lock of a running request expired')),
    );
  });

  test('the key stays taken while the store does not take the answer after '
      'the commit', () async {
    await boot(store: 'database', timeout: const Duration(seconds: 10));
    around = (route) => DB.transaction(() async {
      final response = await route();
      await DB.statement('alter table cache rename to cache_gone');
      return response;
    });
    expect((await send()).status, 201);
    // Longer than the lock lasts by itself.
    await Future<void>.delayed(const Duration(milliseconds: 3000));
    final lock = await app.run(() => DB.table('cache_locks').first());
    expect(
      lock?['expiration'],
      greaterThan(DateTime.now().millisecondsSinceEpoch ~/ 1000),
    );
    await app.run(() => DB.statement('alter table cache_gone rename to cache'));
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    around = (route) => route();
    final again = await send();
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
    expect(await app.run(() => DB.table('cache_locks').count()), 0);
  });

  for (final (where, transaction) in [
    ('in a transaction', true),
    ('without one', false),
  ]) {
    for (final (name, value) in [
      ('a row that is cut off', '{"v'),
      ('the mark that stands for a record', '{"v":"ended"}'),
    ]) {
      test('$name is none, and the next answer takes its place, '
          '$where', () async {
        await boot(store: 'database');
        around = (route) => transaction ? DB.transaction(route) : route();
        expect((await send()).status, 201);
        await app.run(() => DB.table('cache').update({'value': value}));
        final second = await send();
        expect(second.headers.has('idempotency-replayed'), isFalse);
        expect((second.status, runs), (201, 2));
        final third = await send();
        expect(third.headers['idempotency-replayed'], 'true');
        expect(jsonDecode(await third.bodyText()), {'run': 2});
        expect(runs, 2);
      });
    }

    test('a record that is there by the end of the handler stays, '
        '$where', () async {
      Object? kept;
      await boot(
        store: 'database',
        // As of a request that ran beside this one.
        answer: () async {
          if (kept != null) {
            await DB.table('cache').update({'value': kept});
          }
          return null;
        },
      );
      around = (route) => transaction ? DB.transaction(route) : route();
      expect((await send()).status, 201);
      kept = (await app.run(() => DB.table('cache').first()))!['value'];
      await app.run(() => DB.table('cache').update({'value': '{"v'}));
      expect(((await send()).status, runs), (201, 2));
      final third = await send();
      expect(third.headers['idempotency-replayed'], 'true');
      expect(jsonDecode(await third.bodyText()), {'run': 1});
      expect(runs, 2);
    });
  }

  test('a savepoint counts with the transaction around it', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await DB.transaction(route);
      throw const HttpException(500, 'after the savepoint');
    });
    expect((await send()).status, 500);
    await runsAgain();
  });

  test('so does a transaction on another connection', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await route();
      throw const HttpException(500, 'after the route');
    }, connection: 'other');
    expect((await send()).status, 500);
    await app.run(() => DB.table('orders').delete());
    await runsAgain();
  });

  test('and one inside it that committed', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await DB.transaction(route);
      throw const HttpException(500, 'after the inner transaction');
    }, connection: 'other');
    expect((await send()).status, 500);
    await app.run(() => DB.table('orders').delete());
    await runsAgain();
  });

  test('a 5xx of a handler whose transaction commits is kept', () async {
    await boot(answer: () => throw StateError('after the insert'));
    expect((await send()).status, 500);
    final again = await send();
    expect(again.status, 500);
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
    expect(await orders(), 1);
  });

  test('the transaction that a test runs in does not count', () async {
    await boot();
    await app.run(
      () => app.container.make<DatabaseManager>().rollbackAfter(() async {
        around = (route) => route();
        expect((await send()).status, 201);
        expect((await send()).headers['idempotency-replayed'], 'true');
        expect(runs, 1);
      }),
    );
  });

  test('one of the application inside it does', () async {
    await boot();
    await app.run(
      () => app.container.make<DatabaseManager>().rollbackAfter(() async {
        around = (route) => DB.transaction(() async {
          await route();
          throw const HttpException(500, 'after the route');
        });
        expect((await send()).status, 500);
        await runsAgain();
      }),
    );
  });
}

final class _Around implements Middleware {
  const _Around(this._around);

  final Future<Response> Function(Future<Response> Function() route) _around;

  @override
  Future<Response> handle(Request request, Next next) =>
      _around(() => next(request));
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
  Map<String, Object> rules(Request request) => const {};
}
