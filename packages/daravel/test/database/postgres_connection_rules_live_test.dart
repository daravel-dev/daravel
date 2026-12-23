@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/savepoint_executor.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

/// What Daravel's own PostgreSQL client keeps to that `package:postgres` does
/// not in every case: `DARAVEL_TEST_PG_RULES=package` shows which.
final PostgresClient _client =
    Platform.environment['DARAVEL_TEST_PG_RULES'] == 'package'
    ? PostgresClient.package
    : PostgresClient.daravel;

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;
  const table = 'connection_rules';

  Future<PostgresDriver> open({int kept = 0, int pool = 1}) async {
    final uri = Uri.parse(_url!);
    final user = uri.userInfo.split(':');
    final driver = PostgresDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: user.first,
      password: Uri.decodeComponent(user.last),
      maxConnections: pool,
      statementCacheSize: kept,
      client: _client,
    );
    await driver.connect();
    addTearDown(driver.close);
    return driver;
  }

  group('The next user of a connection does not find', skip: skip, () {
    const memory = "SELECT current_setting('work_mem') = '77MB' AS found";
    const locks =
        "SELECT count(*) > 0 AS found FROM pg_locks WHERE locktype = 'advisory' "
        'AND pid = pg_backend_pid()';
    String table(String name) =>
        "SELECT to_regclass('pg_temp.$name') IS NOT NULL AS found";
    String setting(String name) =>
        "SELECT current_setting('$name', true) = 'a' AS found";
    const listens = 'SELECT count(*) > 0 AS found FROM pg_listening_channels()';

    for (final (statement, probe) in [
      ("SET /* local */ work_mem = '77MB'", memory),
      ("SET /* /* x */ local */ work_mem = '77MB'", memory),
      ("SET /* /* local */ */ work_mem = '77MB'", memory),
      ("SET -- local\n work_mem = '77MB'", memory),
      ("SET/* transaction */work_mem = '77MB'", memory),
      ("SET LOCAL work_mem = '1MB'; SET /* local */ work_mem = '77MB'", memory),
      ("SELECT '/*'; SET work_mem = '77MB'; SELECT '*/'", memory),
      ("SET local.tenant = 'a'", setting('local.tenant')),
      ("SET transaction . tenant = 'a'", setting('transaction.tenant')),
      ("SELECT set_config/**/('work_mem', '77MB', false)", memory),
      ("SELECT set_config -- (\n ('work_mem', '77MB', false)", memory),
      ("SELECT pg_catalog.\"set_config\"('work_mem', '77MB', false)", memory),
      ("SELECT U&\"set\\005fconfig\"('work_mem', '77MB', false)", memory),
      ('SELECT pg_advisory_lock/**/(4711)', locks),
      ('SELECT "pg_advisory_lock" (4711)', locks),
      ('SELECT "pg_try_advisory_lock"(4711)', locks),
      (
        'BEGIN; DECLARE rules_c CURSOR WITH /* without */ HOLD FOR SELECT 1; '
            'COMMIT',
        "SELECT count(*) > 0 AS found FROM pg_cursors WHERE name = 'rules_c'",
      ),
      (
        'EXPLAIN ANALYZE CREATE TEMP TABLE rules_t AS SELECT 1',
        table('rules_t'),
      ),
      ('CREATE TABLE U&"pg\\005ftemp".rules_u (id int)', table('rules_u')),
      ('LISTEN rules', listens),
      (r'DO $$ BEGIN LISTEN rules; END $$', listens),
      (r"DO $$ BEGIN SET/**/work_mem = '77MB'; END $$", memory),
    ]) {
      test('what "${statement.replaceAll('\n', r'\n')}" leaves', () async {
        final db = await open();
        await db.unprepared(statement);
        expect((await db.select(probe)).single['found'], isNot(true));
      });
    }

    test('a table made while pg_temp comes first', () async {
      final db = await open();
      await db.transaction((tx) async {
        await tx.execute('SET LOCAL search_path = pg_temp');
        await tx.execute('CREATE TABLE rules_v (id int)');
      });
      expect((await db.select(table('rules_v'))).single['found'], isNot(true));
    });
  });

  group('With a table', skip: skip, () {
    late PostgresDriver eye;

    setUp(() async {
      eye = await open();
      await eye.execute('DROP TABLE IF EXISTS $table');
      await eye.execute('CREATE TABLE $table (id int, body text)');
    });

    Future<List<Object?>> ids() async => [
      for (final row in await eye.select('SELECT id FROM $table ORDER BY id'))
        row['id'],
    ];

    Future<void> insert(QueryExecutor tx, int id) =>
        tx.execute('INSERT INTO $table (id) VALUES (\$1)', [id]);

    test('ROLLBACK TO goes to the savepoint its caller means', () async {
      final db = await open();
      await db.transaction((tx) async {
        final savepoints = tx as SavepointExecutor;
        await insert(tx, 1);
        await savepoints.savepoint('s');
        await insert(tx, 2);
        await savepoints.savepoint('s');
        await insert(tx, 3);
        await savepoints.releaseSavepoint('s');
        await savepoints.rollbackToSavepoint('s');
      });
      expect(await ids(), [1]);
    });

    test('also when the inner one went with another', () async {
      final db = await open();
      await db.transaction((tx) async {
        final savepoints = tx as SavepointExecutor;
        await savepoints.savepoint('s');
        await insert(tx, 1);
        await savepoints.savepoint('t');
        await insert(tx, 2);
        await savepoints.savepoint('s');
        await insert(tx, 3);
        await savepoints.releaseSavepoint('t');
        await savepoints.rollbackToSavepoint('s');
      });
      expect(await ids(), isEmpty);
    });

    test('also when nothing was done in the inner ones', () async {
      final db = await open();
      await db.transaction((tx) async {
        final savepoints = tx as SavepointExecutor;
        await savepoints.savepoint('s');
        await insert(tx, 1);
        await savepoints.savepoint('s');
        await savepoints.savepoint('t');
        await savepoints.releaseSavepoint('s');
        await savepoints.rollbackToSavepoint('s');
      });
      expect(await ids(), isEmpty);
    });

    group('a body that ends its transaction itself sends nothing more:', () {
      for (final end in [
        'ROLLBACK',
        'COMMIT',
        'END',
        'ABORT',
        "PREPARE TRANSACTION 'rules'",
      ]) {
        for (final isScript in [true, false]) {
          test('$end as a ${isScript ? 'script' : 'statement'}', () async {
            final db = await open();
            addTearDown(
              () => eye
                  .execute("ROLLBACK PREPARED 'rules'")
                  .then((_) {}, onError: (_) {}),
            );
            Object? met;
            await expectLater(
              db.transaction((tx) async {
                await insert(tx, 1);
                await (isScript
                    ? (tx as UnpreparedExecutor).unprepared(end)
                    : tx.execute(end));
                try {
                  await insert(tx, 2);
                } catch (error) {
                  met = error;
                }
              }),
              throwsA(isA<pg.PgException>()),
              reason: 'as after a deadlock on MySQL, though it was caught',
            );
            expect('$met', contains('nothing more of it is sent'));
            expect(
              await ids(),
              ['COMMIT', 'END'].contains(end) ? [1] : isEmpty,
            );
          });
        }
      }

      test('one that waits behind the end, a script and a savepoint', () async {
        final db = await open();
        for (final then in <Future<void> Function(QueryExecutor tx)>[
          (tx) => insert(tx, 2),
          (tx) => (tx as UnpreparedExecutor).unprepared(
            'INSERT INTO $table VALUES (3)',
          ),
          (tx) async {
            await (tx as SavepointExecutor).savepoint('s');
            await insert(tx, 4);
          },
        ]) {
          await expectLater(
            db.transaction((tx) async {
              await insert(tx, 1);
              final ended = (tx as UnpreparedExecutor).unprepared('ROLLBACK');
              final late = then(tx);
              await Future.wait([ended, late]);
            }),
            throwsA(isA<pg.PgException>()),
          );
          expect(await ids(), isEmpty);
        }
      });

      test('but one that begins another goes on', () async {
        final db = await open();
        await db.transaction((tx) async {
          await insert(tx, 1);
          await (tx as UnpreparedExecutor).unprepared('COMMIT; BEGIN');
          await insert(tx, 2);
        });
        expect(await ids(), [1, 2]);
      });

      test('and one that ends with it has succeeded', () async {
        final db = await open();
        await db.transaction((tx) async {
          await insert(tx, 1);
          await tx.execute('COMMIT');
        });
        expect(await ids(), [1]);
      });
    });
  });
}
