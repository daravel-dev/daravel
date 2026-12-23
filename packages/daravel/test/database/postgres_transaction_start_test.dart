@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `DB.transaction()` on PostgreSQL, with both clients: Daravel's own sends
/// BEGIN and SAVEPOINT with the next statement, `package:postgres` each by
/// itself. The rows, the errors, the events and the query log are the same.
/// Runs when `DARAVEL_TEST_PG` is set; with `DARAVEL_TEST_PGBOUNCER` through a
/// PgBouncer in transaction mode as well.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'the start of a transaction (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final bouncer = Platform.environment['DARAVEL_TEST_PGBOUNCER'] ?? '';

  DatabaseManager open(String url, String client, {int pool = 3}) {
    final given = postgresFromUrl(url).config.connections['pgsql']!;
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            host: given.host,
            port: given.port,
            database: given.database,
            username: given.username,
            password: given.password,
            options: {...given.options, 'client': client, 'pool': pool},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    return db;
  }

  Future<Object?> one(DatabaseManager db, String sql) async =>
      (await db.select(sql)).single.values.single;

  /// The SQLSTATE of what [error] wraps.
  Object? codeOf(Object error) => switch (error) {
    QueryException(:final previous) => codeOf(previous),
    pg.ServerException(:final code) => code,
    _ => error,
  };
  Matcher fails(String code) => throwsA(predicate((e) => codeOf(e!) == code));

  final ways = <String, (String, String)>{
    for (final client in ['daravel', 'package']) client: (url, client),
    if (bouncer.isNotEmpty) 'daravel through PgBouncer': (bouncer, 'daravel'),
  };
  for (final MapEntry(key: name, value: (where, client)) in ways.entries) {
    group('$name:', () {
      late DatabaseManager db;
      late String table;

      setUp(() async {
        db = open(where, client);
        table = 'tx_start_${pid}_${client.length}_${name.length}';
        await db.statement('DROP TABLE IF EXISTS $table');
        await db.statement(
          'CREATE TABLE $table (id int PRIMARY KEY, at timestamptz '
          'DEFAULT now())',
        );
      });
      tearDown(() => db.statement('DROP TABLE $table'));

      Future<void> add(int id) =>
          db.statement('INSERT INTO $table (id) VALUES ($id)');
      Future<List<Object?>> ids() async => [
        for (final row in await db.select('SELECT id FROM $table ORDER BY id'))
          row['id'],
      ];

      test('the isolation level as the first statement', () async {
        await db.transaction(() async {
          await db.statement('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE');
          expect(
            await one(db, "SELECT current_setting('transaction_isolation')"),
            'serializable',
          );
          await add(1);
        });
        expect(
          await one(db, "SELECT current_setting('transaction_isolation')"),
          'read committed',
        );
        expect(await ids(), [1]);
      });

      test(
        'now() is the time of ${client == 'daravel' ? 'its first '
                  'statement' : 'the call'}',
        () async {
          final late = await db.transaction(() async {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            return one(
              db,
              'SELECT (extract(epoch FROM clock_timestamp() - now()) * 1000)::int',
            );
          });
          expect(late, client == 'daravel' ? lessThan(300) : greaterThan(350));
        },
      );

      test('SET LOCAL as the first statement ends with it', () async {
        await db.transaction(() async {
          await db.statement("SET LOCAL lock_timeout = '4321ms'");
          expect(
            await one(db, "SELECT current_setting('lock_timeout')"),
            '4321ms',
          );
        });
        for (var i = 0; i < 4; i++) {
          expect(
            await one(db, "SELECT current_setting('lock_timeout')"),
            isNot('4321ms'),
          );
        }
      });

      test('an advisory lock as the first statement is held until the '
          'end', () async {
        const key = 778899;
        final other = open(url, client);
        Future<Object?> free() =>
            one(other, 'SELECT pg_try_advisory_xact_lock($key)');
        await db.transaction(() async {
          await db.select('SELECT pg_advisory_xact_lock($key)');
          expect(await free(), isFalse);
          await add(1);
          expect(await free(), isFalse);
        });
        expect(await free(), isTrue);
      });

      test('a lock on rows as the first statement', () async {
        await add(1);
        final other = open(url, client);
        await db.transaction(() async {
          await db.select('SELECT id FROM $table WHERE id = 1 FOR UPDATE');
          await expectLater(
            other.select('SELECT id FROM $table FOR UPDATE NOWAIT'),
            fails('55P03'),
          );
        });
        await other.select('SELECT id FROM $table FOR UPDATE NOWAIT');
      });

      test('a script as the first statement', () async {
        await db.transaction(() async {
          await db.unprepared(
            'INSERT INTO $table (id) VALUES (1); '
            'INSERT INTO $table (id) VALUES (2)',
          );
        });
        await expectLater(
          db.transaction(() async {
            await db.unprepared('INSERT INTO $table (id) VALUES (3); SELEKT 1');
          }),
          fails('42601'),
        );
        await expectLater(
          db.transaction(() async {
            await db.unprepared('INSERT INTO $table (id) VALUES (4)');
            throw StateError('mine');
          }),
          throwsStateError,
        );
        expect(await ids(), [1, 2]);
      });

      test('a first statement that is refused rolls back', () async {
        await add(1);
        await expectLater(
          db.transaction(() async {
            await expectLater(add(1), fails('23505'));
            await expectLater(add(2), fails('25P02'));
          }),
          fails('25P02'),
        );
        await expectLater(
          db.transaction(() => db.statement('VACUUM $table')),
          fails('25001'),
        );
        expect(await ids(), [1]);
      });

      test('a savepoint heals a first statement that is refused', () async {
        await add(1);
        await db.transaction(() async {
          await expectLater(db.transaction(() => add(1)), fails('23505'));
          await add(2);
          await expectLater(
            db.transaction(() async {
              await add(3);
              await db.transaction(() => add(4));
              await add(1);
            }),
            fails('23505'),
          );
          await db.transaction(() async {
            await db.transaction(() => add(5));
            await expectLater(
              db.transaction<void>(() => throw StateError('mine')),
              throwsStateError,
            );
          });
        });
        expect(await ids(), [1, 2, 5]);
      });

      test('two at a time in one transaction', () async {
        await db.transaction(() async {
          await Future.wait([for (var i = 0; i < 9; i++) add(i)]);
          await db.transaction(
            () => Future.wait([for (var i = 10; i < 15; i++) add(i)]),
          );
        });
        expect(await ids(), hasLength(14));
      });

      test('a statement cancelled as the first of a transaction', () async {
        await expectLater(
          db.transaction(() async {
            await db.statement("SET LOCAL statement_timeout = '50ms'");
            await expectLater(db.select('SELECT pg_sleep(5)'), fails('57014'));
          }),
          fails('57014'),
        );
        await expectLater(
          db.transaction(() async {
            await add(1);
            await db.select('SELECT pg_sleep(5)');
          }, timeout: const Duration(milliseconds: 150)),
          throwsA(isA<TimeoutException>()),
        );
        await expectLater(
          db.transaction(() async {
            await db.select('SELECT pg_sleep(5)');
          }, timeout: const Duration(milliseconds: 150)),
          throwsA(isA<TimeoutException>()),
        );
        await add(2);
        expect(await ids(), [2]);
      });

      test('nothing at all: the callbacks run and the level counts', () async {
        final done = <String>[];
        await db.transaction(() async {
          expect(db.transactionLevel(), 1);
          unawaited(db.afterCommit(() => done.add('outer')));
          await db.transaction(() async {
            expect(db.transactionLevel(), 2);
            unawaited(db.afterCommit(() => done.add('inner')));
          });
          expect(done, isEmpty);
        });
        expect(done, ['outer', 'inner']);
        await expectLater(
          db.transaction(() async {
            unawaited(db.afterCommit(() => done.add('never')));
            throw StateError('mine');
          }),
          throwsStateError,
        );
        expect(done, hasLength(2));
      });

      test('the connection is as it was after each of many', () async {
        await Future.wait([
          for (var i = 0; i < 60; i++)
            () async {
              try {
                await db.transaction(() async {
                  if (i % 4 == 0) {
                    return;
                  }
                  await db.transaction(() async {
                    if (i % 4 == 1) {
                      return;
                    }
                    await add(i);
                  });
                  await add(1000 + i);
                  if (i % 4 == 2) {
                    throw StateError('mine');
                  }
                });
              } on StateError {
                // Rolled back.
              }
            }(),
        ]);
        expect(await ids(), [
          for (var i = 3; i < 60; i += 4) i,
          for (var i = 1; i < 60; i += 4) ...[1000 + i, 1002 + i],
        ]);
      });

      if (bouncer.isEmpty || where != bouncer) {
        test('a server that ends the connection between two transactions '
            'costs nothing', () async {
          final db = open(where, client, pool: 1);
          Future<Object?> backend() =>
              db.transaction(() => one(db, 'SELECT pg_backend_pid()'));
          final before = await backend();
          await open(
            url,
            client,
          ).select('SELECT pg_terminate_backend($before)');
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(await backend(), isNot(before));
        });

        test('and inside one it fails, and keeps nothing', () async {
          final db = open(where, client, pool: 1);
          await expectLater(
            db.transaction(() async {
              await db.statement('INSERT INTO $table (id) VALUES (1)');
              await expectLater(
                db.select('SELECT pg_terminate_backend(pg_backend_pid())'),
                throwsA(isA<Exception>()),
              );
              await expectLater(
                db.statement('INSERT INTO $table (id) VALUES (2)'),
                throwsA(isA<Exception>()),
              );
            }),
            throwsA(isA<Exception>()),
          );
          expect(await ids(), isEmpty);
        });
      }
    });
  }

  test('events and query log are the same with both clients', () async {
    Future<List<String>> trace(String client) async {
      final db = open(url, client, pool: 1);
      final trace = <String>[];
      db.listenTransactions(
        (event) => trace.add('${event.runtimeType} ${event.depth}'),
      );
      db.listen((query) => trace.add(query.sql));
      await db.transaction(() async {
        trace.add('body');
        await db.select('SELECT 1');
        await db.transaction(() async {
          trace.add('nested body');
          await db.select('SELECT 2');
        });
        await expectLater(
          db.transaction(() => db.select('SELECT 1/0')),
          throwsA(isA<QueryException>()),
        );
        await db.transaction(() async {});
        await db.select('SELECT 3');
      });
      await db.transaction(() async {});
      return trace;
    }

    final own = await trace('daravel');
    expect(own, contains('DbTransactionBeginning 1'));
    expect(own, await trace('package'));
  });
}
