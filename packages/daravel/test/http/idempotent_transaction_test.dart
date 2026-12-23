import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

typedef _Route = Future<Response> Function();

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

  test('a COMMIT that fails after a 409 is a 503', () async {
    final end = Completer<void>();
    await boot(
      store: 'database',
      timeout: const Duration(seconds: 5),
      answer: () async {
        await end.future;
        return Response.created({'run': runs});
      },
    );
    around = (route) => route();
    final first = send();
    while (runs == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    late Response refused;
    around = (route) => DB.transaction(() async {
      await DB.statement('insert into lines (order_id) values (999)');
      return refused = await route();
    });
    final second = await send();
    expect((refused.status, second.status), (409, 503));
    expect(second.headers.has('retry-after'), isTrue);
    end.complete();
    expect((await first).status, 201);
    expect(runs, 1);
  });

  // The refusal is no reason for what the application itself does wrong.
  for (final (name, wraps, fails)
      in <
        (
          String,
          bool,
          Future<Response> Function(Future<Response> Function() route),
        )
      >[
        (
          'after the transaction',
          false,
          (route) async {
            await DB.transaction(route);
            await DB.statement('insert into nowhere (id) values (1)');
            throw StateError('not reached');
          },
        ),
        (
          'in the transaction',
          false,
          (route) => DB.transaction(() async {
            await route();
            throw const FormatException('mine');
          }),
        ),
        (
          'in a nested one',
          false,
          (route) => DB.transaction(
            () => DB.transaction(() async {
              await route();
              throw const FormatException('mine');
            }),
          ),
        ),
        (
          'without one, in the transaction a test runs in',
          true,
          (route) async {
            await route();
            throw const FormatException('mine');
          },
        ),
      ]) {
    test('an error of the application after a 409 is a 500: $name', () async {
      final end = Completer<void>();
      await boot(
        store: 'database',
        timeout: const Duration(seconds: 5),
        answer: () async {
          await end.future;
          return Response.created({'run': runs});
        },
      );
      Future<void> refused() async {
        late Response refusal;
        around = (route) => fails(() async => refusal = await route());
        final response = await send();
        expect((refusal.status, response.status), (409, 500));
        expect(response.headers.has('retry-after'), isFalse);
      }

      around = (route) => route();
      final first = send();
      while (runs == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await (wraps
          ? app.run(
              () =>
                  app.container.make<DatabaseManager>().rollbackAfter(refused),
            )
          : refused());
      end.complete();
      expect((await first).status, 201);
      expect(runs, 1);
    });
  }

  test(
    'without a transaction no error after a refusal is the refusal',
    () async {
      final end = Completer<void>();
      await boot(
        timeout: const Duration(seconds: 5),
        answer: () async {
          await end.future;
          return Response.created({'run': runs});
        },
      );
      around = (route) => route();
      final first = send();
      while (runs == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      late Response refused;
      around = (route) async {
        refused = await route();
        await DB.statement('insert into nowhere (id) values (1)');
        return refused;
      };
      final second = await send();
      expect((refused.status, second.status), (409, 500));
      expect(second.headers.has('retry-after'), isFalse);
      end.complete();
      expect((await first).status, 201);
    },
  );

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

  test('a savepoint counts with the transaction around it', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await DB.transaction(route);
      throw const HttpException(500, 'after the savepoint');
    });
    expect((await send()).status, 500);
    await runsAgain();
  });

  for (final (String name, Future<Response> Function(_Route) run) in [
    ('a transaction on another connection', (route) => route()),
    ('nor one with a transaction inside it that committed', DB.transaction),
  ]) {
    test('$name does not take the order back, and the key stays', () async {
      await boot();
      around = (route) => DB.transaction(() async {
        await run(route);
        throw const HttpException(500, 'after the route');
      }, connection: 'other');
      expect((await send()).status, 500);
      expect(await orders(), 1);
      around = (route) => route();
      expect((await send()).status, 409);
      expect((runs, await orders()), (1, 1));
    });
  }

  test('one on another connection does when all in it rolled back', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await DB.transaction(() async {
        await route();
        throw const HttpException(500, 'after the route');
      });
    }, connection: 'other');
    expect((await send()).status, 500);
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
