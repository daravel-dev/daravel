import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// `mcp:serve` db_query on SQLite, and on PostgreSQL / MySQL when
/// `DARAVEL_TEST_PG` / `DARAVEL_TEST_MYSQL` are set; when the MySQL server
/// is MariaDB (its `VERSION()` says so), it is also used through a
/// `mariadb` connection.
Future<void> main() async {
  DatabaseManager fromUrl(String driver, String url) {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    return DatabaseManager(
      DatabaseConfig(
        defaultConnection: driver,
        connections: {
          driver: ConnectionConfig(
            driver: driver,
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : null,
            username: user.first,
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          ),
        },
      ),
      drivers: const {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
  }

  final mysqlUrl = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  var mariadb = false;
  if (mysqlUrl.isNotEmpty) {
    final probe = fromUrl('mysql', mysqlUrl);
    try {
      final version = (await probe.select('SELECT VERSION() AS v')).single['v'];
      mariadb = MySqlDriver.isMariaDb('$version', SqlDialect.mysql);
    } finally {
      await probe.closeAll();
    }
  }

  final databases = <String, DatabaseManager Function()>{
    'sqlite': () => DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    ),
    if (Platform.environment['DARAVEL_TEST_PG'] case final String url
        when url.isNotEmpty)
      'pgsql': () => fromUrl('pgsql', url),
    if (Platform.environment['DARAVEL_TEST_MYSQL'] case final String url
        when url.isNotEmpty)
      'mysql': () => fromUrl('mysql', url),
    if (mariadb) 'mariadb': () => fromUrl('mariadb', mysqlUrl),
  };

  for (final MapEntry(key: name, value: open) in databases.entries) {
    group(name, () {
      late DatabaseManager db;

      setUp(() async {
        db = open();
        await db.statement('DROP TABLE IF EXISTS mcp_q');
        await db.statement('CREATE TABLE mcp_q (id INTEGER, name VARCHAR(50))');
        for (final (id, n) in [(1, 'a'), (2, 'b'), (3, 'c')]) {
          await db.table('mcp_q').insert({'id': id, 'name': n});
        }
      });
      tearDown(() async {
        await db.statement('DROP TABLE IF EXISTS mcp_q');
        await db.closeAll();
      });

      Future<int> count() async => (await db.table('mcp_q').count()).toInt();

      test('selects with bindings, CTEs and EXPLAIN; limits rows', () async {
        final all = await readOnlySelect(
          db,
          'SELECT id, name FROM mcp_q WHERE id > ? ORDER BY id;',
          bindings: [1],
        );
        expect([for (final r in all.rows) '${r['name']}'], ['b', 'c']);
        expect(all.truncated, isFalse);
        final limited = await readOnlySelect(
          db,
          'SELECT id FROM mcp_q ORDER BY id',
          limit: 2,
        );
        expect(limited.rows, hasLength(2));
        expect(limited.truncated, isTrue);
        final cte = await readOnlySelect(
          db,
          'WITH x AS (SELECT id FROM mcp_q) SELECT COUNT(*) AS n FROM x',
        );
        expect('${cte.rows.single['n']}', '3');
        expect(
          (await readOnlySelect(db, 'EXPLAIN SELECT * FROM mcp_q')).rows,
          isNotEmpty,
        );
      });

      test('writes work after a query cancelled at any statement', () async {
        for (var after = 1; ; after++) {
          final token = CancellationToken();
          var ran = 0;
          final stop = db.listen((_) {
            if (++ran == after) {
              token.cancel('gone');
            }
          });
          try {
            await token.run(
              () async => readOnlySelect(db, 'SELECT id FROM mcp_q'),
            );
          } on OperationCancelledException {
            // As it should.
          }
          stop();
          await db.table('mcp_q').where('id', 1).update({'name': 'x$after'});
          if (!token.isCancelled) {
            expect(after, greaterThan(1));
            break;
          }
        }
      });

      test('refuses writes and several statements; writes work after', () async {
        for (final sql in [
          'DELETE FROM mcp_q',
          'UPDATE mcp_q SET name = 1',
          'SELECT 1; DELETE FROM mcp_q',
          'DROP TABLE mcp_q',
        ]) {
          await expectLater(
            readOnlySelect(db, sql),
            throwsArgumentError,
            reason: sql,
          );
        }
        // A data-modifying CTE is caught by the database or the wrapper.
        await expectLater(
          readOnlySelect(
            db,
            'WITH gone AS (DELETE FROM mcp_q RETURNING id) SELECT * FROM gone',
          ),
          throwsA(anything),
        );
        expect(await count(), 3);
        // The connection is writable again after a read-only query.
        await db.table('mcp_q').insert({'id': 4, 'name': 'd'});
        expect(await count(), 4);
      });

      if (name == 'mysql' || name == 'mariadb') {
        test('the tool answers a number above 2^63 - 1, as text', () async {
          final app = Application.configure(basePath: Directory.systemTemp.path)
              .withEnv({
                'APP_ENV': 'local',
                'APP_KEY':
                    'base64:${base64Encode(List.generate(32, (i) => i + 7))}',
                'DB_DATABASE': ':memory:',
              })
              .withRouting(api: (_) {})
              .create();
          await app.boot();
          addTearDown(app.shutdown);
          app.container.instance<DatabaseManager>(open());
          final answer = await McpServer(app).handle({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'tools/call',
            'params': {
              'name': 'db_query',
              'arguments': {'sql': 'SELECT CAST(-1 AS UNSIGNED) AS most'},
            },
          });
          final result = answer!['result']! as Map<String, Object?>;
          final content = (result['content']! as List<Object?>).single;
          expect(
            jsonDecode((content! as Map<String, Object?>)['text']! as String),
            {
              'rows': [
                {'most': '18446744073709551615'},
              ],
              'truncated': false,
            },
          );
        });
      }

      if (name == 'sqlite') {
        test('a long statement is stopped at the timeout, and the connection '
            'serves the next one', () async {
          // About ten seconds when nothing stops it.
          const counted =
              'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c '
              'WHERE n < 40000000) SELECT COUNT(*) AS n FROM c';
          for (final sql in [counted, 'EXPLAIN QUERY PLAN SELECT 1']) {
            final watch = Stopwatch()..start();
            final result = readOnlySelect(
              db,
              sql,
              timeout: const Duration(milliseconds: 300),
            );
            if (sql == counted) {
              await expectLater(
                result,
                throwsA(predicate((Object e) => '$e'.contains('interrupted'))),
              );
            } else {
              expect((await result).rows, isNotEmpty);
            }
            expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
          }
          await db.table('mcp_q').insert({'id': 6, 'name': 'f'});
          expect(await count(), 4);
          // The limit of a statement that ended does not reach a later one.
          await readOnlySelect(
            db,
            'SELECT 1',
            timeout: const Duration(milliseconds: 100),
          );
          expect(await db.select(counted.replaceFirst('40000000', '2000000')), [
            {'n': 2000000},
          ]);
        });
      }

      if (name == 'mysql' || name == 'mariadb') {
        test('the transaction is read-only on the server', () async {
          await db.statement(
            'CREATE TABLE IF NOT EXISTS mcp_locked (id INT) ENGINE=InnoDB',
          );
          addTearDown(() => db.statement('DROP TABLE IF EXISTS mcp_locked'));
          // Refused by the server, not by the statement check. A shared
          // lock (LOCK IN SHARE MODE) is allowed, and released by the
          // rollback right after the read.
          await expectLater(
            readOnlySelect(db, 'SELECT id FROM mcp_q FOR UPDATE'),
            throwsA(
              predicate((Object e) => '$e'.contains('READ ONLY transaction')),
            ),
          );
          await expectLater(
            readOnlySelect(db, "SELECT GET_LOCK('mcp', 0) AS l"),
            throwsArgumentError,
          );
          await expectLater(
            readOnlySelect(db, "SELECT GET_LOCK/* it */('mcp', 0) AS l"),
            throwsArgumentError,
          );
          // Writes work after, on every pooled connection.
          await db.table('mcp_q').insert({'id': 5, 'name': 'e'});
          expect(await count(), 4);
        });

        test(
          'a long statement is stopped at the timeout',
          () async {
            await expectLater(
              readOnlySelect(
                db,
                'SELECT SLEEP(5) AS s',
                timeout: const Duration(milliseconds: 200),
              ),
              throwsA(anything),
            );
          },
          skip: name == 'mysql' && mariadb
              ? 'MariaDB ignores the MAX_EXECUTION_TIME hint of a mysql connection'
              : false,
        );
      }

      if (name == 'mariadb') {
        test('NEXTVAL fails in the read-only transaction', () async {
          await db.statement('CREATE SEQUENCE IF NOT EXISTS mcp_seq');
          addTearDown(() => db.statement('DROP SEQUENCE IF EXISTS mcp_seq'));
          await expectLater(
            readOnlySelect(db, 'SELECT NEXTVAL(mcp_seq) AS v'),
            throwsA(
              predicate((Object e) => '$e'.contains('READ ONLY transaction')),
            ),
          );
          final next = await db.select('SELECT NEXTVAL(mcp_seq) AS v');
          expect('${next.single['v']}', '1', reason: 'the sequence is unused');
        });
      }

      if (name == 'pgsql') {
        test(
          'functions that write fail in the read-only transaction',
          () async {
            await db.statement('DROP SEQUENCE IF EXISTS mcp_seq');
            await db.statement('CREATE SEQUENCE mcp_seq');
            addTearDown(() => db.statement('DROP SEQUENCE IF EXISTS mcp_seq'));
            await expectLater(
              readOnlySelect(db, "SELECT nextval('mcp_seq') AS v"),
              throwsA(
                predicate((Object e) => '$e'.contains('read-only transaction')),
              ),
            );
            final next = await db.select("SELECT nextval('mcp_seq') AS v");
            expect(
              '${next.single['v']}',
              '1',
              reason: 'the sequence is unused',
            );
          },
        );
      }
    });
  }
}
