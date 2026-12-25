@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/body_ends.dart';
import 'support/test_databases.dart';

/// Bodies that end their transaction with odd SQL: `DB.transaction` says
/// success only when the last end is known to have saved what was open.
/// `daravel_mysql/test/transaction_body_ends_test.dart` has those of MySQL.
void main() {
  const lost = 'ended [] undone';
  const saved = 'done [1] committed';

  group('SQLite', () {
    late DatabaseManager db;
    setUp(() async {
      db = sqliteInMemory();
      await db.statement('CREATE TABLE ends (n INT PRIMARY KEY)');
    });
    tearDown(() => db.closeAll());

    test('a script that fails after its ROLLBACK and a BEGIN', () async {
      for (final script in [
        'ROLLBACK; BEGIN; garbage; COMMIT',
        'ROLLBACK; BEGIN; COMMIT; BEGIN; ROLLBACK; BEGIN; garbage',
      ]) {
        expect(
          await bodyEnd(db, 'ends', ['caught: $script']),
          lost,
          reason: script,
        );
      }
    });

    test('a ROLLBACK behind a byte order mark', () async {
      for (final body in [
        ['\uFEFFROLLBACK'],
        ['one: \uFEFFROLLBACK'],
        ['\uFEFFROLLBACK', 'SAVEPOINT a'],
        ['one: \uFEFFROLLBACK', 'one: BEGIN'],
      ]) {
        expect(await bodyEnd(db, 'ends', body), lost, reason: '$body');
      }
      expect(await bodyEnd(db, 'ends', ['\uFEFFCOMMIT']), saved);
    });

    test('a savepoint behind an end begins a transaction, and its RELEASE ends '
        'it', () async {
      const both = 'SAVEPOINT a; INSERT INTO {t} VALUES (2); RELEASE a';
      for (final body in [
        ['COMMIT; $both'],
        ['COMMIT', 'SAVEPOINT a', 'INSERT INTO {t} VALUES (2)', 'RELEASE a'],
      ]) {
        expect(
          await bodyEnd(db, 'ends', body),
          'done [1, 2] committed',
          reason: '$body',
        );
      }
      // The end before it stays the last.
      expect(
        await bodyEnd(db, 'ends', ['ROLLBACK; $both']),
        'ended [2] undone',
      );
    });

    test('a ROLLBACK that SQLite refuses is an error as elsewhere', () async {
      for (final body in [
        ['caught: COMMIT; ROLLBACK'],
        ['COMMIT', 'caught: one: ROLLBACK'],
      ]) {
        expect(
          await bodyEnd(db, 'ends', body),
          'ended [1] undone',
          reason: '$body',
        );
      }
    });
  });

  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('PostgreSQL (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  for (final client in ['daravel', 'package']) {
    group('PostgreSQL, client $client', () {
      final table = 'body_ends_$pid';
      late DatabaseManager db;
      setUpAll(() async {
        db = postgresFromUrl(url, client: client);
        await db.statement('CREATE TABLE $table (n INT PRIMARY KEY)');
      });
      tearDownAll(() async {
        await db.statement('DROP TABLE $table');
        await db.closeAll();
      });

      test('a COMMIT with nothing open saves nothing', () async {
        for (final body in [
          ['ROLLBACK; COMMIT'],
          ['ROLLBACK; END'],
          ['ABORT; COMMIT; COMMIT'],
          if (client == 'package') ...[
            ['ROLLBACK', 'COMMIT'],
            ['one: ROLLBACK', 'one: END'],
          ],
        ]) {
          expect(await bodyEnd(db, table, body), lost, reason: '$body');
        }
        for (final body in [
          ['COMMIT; COMMIT'],
          ['ROLLBACK; COMMIT; BEGIN; INSERT INTO {t} VALUES (1); COMMIT'],
          ['ROLLBACK AND CHAIN; INSERT INTO {t} VALUES (1); COMMIT'],
        ]) {
          expect(await bodyEnd(db, table, body), saved, reason: '$body');
        }
      });
    });
  }
}
