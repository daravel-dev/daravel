@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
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
}
