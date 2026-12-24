import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `RouteEntry.idempotent()` and a COMMIT whose answer was lost: the work may
/// be there, so a repeat with the same key does not run the handler.
void main() {
  late Application app;
  late _LosingSqlite db;
  late int runs;

  /// What the middleware around the route does with the next request, and what
  /// the handler answers.
  late Future<Response> Function(Future<Response> Function() route) around;
  late FutureOr<Object?> Function() answer;

  Future<void> order() async {
    runs++;
    await DB.table('orders').insertGetId({'id': null});
  }

  Future<void> boot({
    String store = 'process',
    Response Function()? render,
  }) async {
    runs = 0;
    around = (route) => DB.transaction(route);
    answer = () async {
      await order();
      return Response.created({'run': runs});
    };
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': store,
          'LOG_CHANNEL': 'null',
        })
        .withDatabaseDriver(
          'sqlite',
          (name, config) =>
              db = _LosingSqlite(SqliteDriver.fromConfig(name, config)),
        )
        .withExceptions((exceptions) {
          if (render != null) {
            exceptions
              ..render<UnknownCommitException>((_, _) => render())
              ..render<UnknownWriteException>((_, _) => render());
          }
        })
        .withRouting(
          apiPrefix: '',
          api: (r) => r
              .post('/orders', (_) => answer())
              .middleware([_Around((route) => around(route))])
              .timeout(const Duration(seconds: 10))
              .idempotent(lockFor: const Duration(seconds: 2)),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(
      () => DB.statement('create table orders (id integer primary key)'),
    );
    await const CreateCacheTable().up(
      SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
    );
  }

  Future<Response> send({String item = 'tea'}) => app.handle(
    Request.fake(
      method: 'POST',
      path: '/orders',
      json: {'item': item},
      headers: const {'accept': 'application/json', 'idempotency-key': 'k'},
    ),
  );

  Future<int> orders() => app.run(() => DB.table('orders').count());

  /// The first request ended with an unknown COMMIT, and no other of its key
  /// runs.
  Future<void> neverRunsAgain() async {
    around = (route) => DB.transaction(route);
    for (var i = 0; i < 2; i++) {
      final again = await send();
      expect(again.status, 409);
      expect(again.headers['idempotency-replayed'], 'true');
      // Coming back later changes nothing.
      expect(again.headers.has('retry-after'), isFalse);
      expect(
        await again.bodyText(),
        allOf(contains('not known'), contains('with a new key')),
      );
    }
    expect((await send(item: 'coffee')).status, 422);
    expect(runs, 1);
  }

  for (final store in ['process', 'database']) {
    for (final isThere in [true, false]) {
      group('with the $store store, the work ${isThere ? '' : 'not '}'
          'there:', () {
        setUp(() => boot(store: store));

        test('a repeat gets a 409', () async {
          around = (route) => DB.transaction(() async {
            final response = await route();
            db.loses = isThere;
            return response;
          });
          expect((await send()).status, 500);
          expect(await orders(), isThere ? 1 : 0);
          await neverRunsAgain();
        });

        test('also when the handler had a transaction of its own in that '
            'one', () async {
          answer = () async {
            await DB.transaction(order);
            return Response.created(const {});
          };
          around = (route) => DB.transaction(() async {
            final response = await route();
            db.loses = isThere;
            return response;
          });
          expect((await send()).status, 500);
          expect(await orders(), isThere ? 1 : 0);
          await neverRunsAgain();
        });

        test('a middleware that tries again by itself gets the 409', () async {
          around = (route) async {
            try {
              return await DB.transaction(() async {
                final response = await route();
                db.loses = isThere;
                return response;
              });
            } on UnknownCommitException {
              return DB.transaction(route);
            }
          };
          expect((await send()).status, 409);
          expect(runs, 1);
          expect(await orders(), isThere ? 1 : 0);
          await neverRunsAgain();
        });

        test("one of the handler alone: a repeat gets the handler's "
            'answer', () async {
          around = (route) => route();
          answer = () => DB.transaction(() async {
            await order();
            db.loses = isThere;
            return null;
          });
          expect((await send()).status, 500);
          expect(await orders(), isThere ? 1 : 0);
          final again = await send();
          expect(again.status, 500);
          expect(again.headers['idempotency-replayed'], 'true');
          expect(runs, 1);
        });
      });
    }
  }

  test('an application that shows it as a 4xx has not refused the '
      'request', () async {
    await boot(
      render: () => Response.json({'message': 'Look first'}, status: 409),
    );
    around = (route) => route();
    answer = () => DB.transaction(() async {
      await order();
      db.loses = true;
      return null;
    });
    expect((await send()).status, 409);
    final again = await send();
    expect(again.status, 409);
    expect(await again.bodyText(), contains('Look first'));
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
  });

  group(
    'a write without a transaction that may have happened keeps the key,',
    () {
      Future<Object?> writeInDoubt() async {
        runs++;
        throw UnknownWriteException(
          'orders',
          'insert into orders (item) values (?)',
          const ['tea'],
          const SocketException('Connection reset'),
        );
      }

      test('also when the application shows it as a 4xx', () async {
        await boot(
          render: () => Response.json({'message': 'Look first'}, status: 409),
        );
        around = (route) => route();
        answer = writeInDoubt;
        expect((await send()).status, 409);
        final again = await send();
        expect(await again.bodyText(), contains('Look first'));
        expect(again.headers['idempotency-replayed'], 'true');
        expect(runs, 1);
      });

      test('also when a transaction around it, on another connection, rolls '
          'back', () async {
        await boot();
        answer = writeInDoubt;
        around = (route) => DB.transaction(() async {
          await route();
          throw const HttpException(500, 'after the route');
        });
        expect((await send()).status, 500);
        await neverRunsAgain();
      });
    },
  );

  test('a rollback, and a COMMIT that the database refused, let a repeat '
      'run', () async {
    await boot();
    around = (route) => DB.transaction(() async {
      await route();
      throw const HttpException(500, 'after the route');
    });
    expect((await send()).status, 500);
    around = (route) => DB.transaction(() async {
      final response = await route();
      db.refuses = true;
      return response;
    });
    expect((await send()).status, 500);
    around = (route) => DB.transaction(route);
    expect((await send()).status, 201);
    expect(runs, 3);
    expect(await orders(), 1);
  });

  test('a refusal of the handler lets a repeat run, whatever became of the '
      'transaction', () async {
    await boot();
    answer = () => throw const HttpException(422, 'no');
    around = (route) => DB.transaction(() async {
      final response = await route();
      db.loses = true;
      return response;
    });
    expect((await send()).status, 500);
    answer = () async {
      await order();
      return Response.created(const {});
    };
    around = (route) => DB.transaction(route);
    expect((await send()).status, 201);
    expect(runs, 1);
  });

  test('the key stays taken while the store does not take the '
      'record', () async {
    await boot(store: 'database');
    around = (route) => DB.transaction(() async {
      final response = await route();
      await DB.statement('alter table cache rename to cache_gone');
      db.loses = true;
      return response;
    });
    expect((await send()).status, 500);
    // Longer than the lock lasts by itself.
    await Future<void>.delayed(const Duration(milliseconds: 3000));
    final lock = await app.run(() => DB.table('cache_locks').first());
    expect(
      lock?['expiration'],
      greaterThan(DateTime.now().millisecondsSinceEpoch ~/ 1000),
    );
    await app.run(() => DB.statement('alter table cache_gone rename to cache'));
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await neverRunsAgain();
    expect(await app.run(() => DB.table('cache_locks').count()), 0);
  });
}

final class _Around implements Middleware {
  const _Around(this._around);

  final Future<Response> Function(Future<Response> Function() route) _around;

  @override
  Future<Response> handle(Request request, Next next) =>
      _around(() => next(request));
}

final class _Lost implements UnknownCommitException {
  @override
  Object get cause => 'the network';

  @override
  String toString() => 'Lost during COMMIT';
}

/// SQLite whose next COMMIT has no answer once [loses] is set: with the work
/// there (true), or not.
final class _LosingSqlite implements DatabaseDriver {
  _LosingSqlite(this._inner);

  final SqliteDriver _inner;
  bool? loses;

  /// The next COMMIT is refused.
  bool refuses = false;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    final result = await _inner.transaction((tx) async {
      final result = await body(tx);
      if (refuses) {
        refuses = false;
        throw StateError('refused');
      }
      if (loses == false) {
        loses = null;
        throw _Lost();
      }
      return result;
    });
    if (loses ?? false) {
      loses = null;
      throw _Lost();
    }
    return result;
  }

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.insertGetId(sql, bindings);
}
