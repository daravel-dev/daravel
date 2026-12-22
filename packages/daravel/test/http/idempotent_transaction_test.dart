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
  late int runs;

  /// What the middleware around the route does with the next request.
  late Future<Response> Function(Future<Response> Function() route) around;

  Future<void> boot({
    String store = 'process',
    Object? Function()? answer,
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
                return answer?.call() ?? Response.created({'run': runs});
              })
              .middleware([_Around((route) => around(route))])
              .timeout(const Duration(milliseconds: 400))
              .idempotent(),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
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
