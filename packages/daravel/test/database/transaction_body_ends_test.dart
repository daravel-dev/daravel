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
  // The callbacks are those of the row that a ROLLBACK took.
  const savedLater = 'done [1] undone';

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

    test(
      'a ROLLBACK stands when a script behind it fails before its BEGIN',
      () async {
        for (final script in _failing) {
          expect(
            await bodyEnd(db, 'ends', ['ROLLBACK', 'caught: $script']),
            lost,
            reason: script,
          );
        }
      },
    );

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
    });

    test('a savepoint behind a ROLLBACK saves with its RELEASE, as a BEGIN does '
        'with its COMMIT', () async {
      const insert = 'INSERT INTO {t} VALUES (2)';
      for (final (body, end) in [
        (['ROLLBACK; BEGIN; $insert; COMMIT'], 'done [2] undone'),
        (['ROLLBACK; SAVEPOINT a; $insert; RELEASE a'], 'done [2] undone'),
        (['ROLLBACK', 'SAVEPOINT a', insert, 'RELEASE a'], 'done [2] undone'),
        (
          [
            for (final sql in ['ROLLBACK', 'SAVEPOINT a', insert, 'RELEASE a'])
              'one: $sql',
          ],
          'done [2] undone',
        ),
        // One in another: only the outer one saves, by its own RELEASE.
        (
          ['ROLLBACK; SAVEPOINT a; SAVEPOINT b; $insert; RELEASE b; RELEASE a'],
          'done [2] undone',
        ),
        (
          ['ROLLBACK; SAVEPOINT a; SAVEPOINT b', insert, 'RELEASE a'],
          'done [2] undone',
        ),
        (
          ['ROLLBACK; SAVEPOINT a; SAVEPOINT b; $insert; RELEASE b'],
          'ended [] undone',
        ),
        // Going back ends nothing.
        (
          ['ROLLBACK; BEGIN; SAVEPOINT a; $insert; ROLLBACK TO a; COMMIT'],
          'done [] undone',
        ),
        (
          ['ROLLBACK; SAVEPOINT a; $insert; ROLLBACK TO a; RELEASE a'],
          'done [] undone',
        ),
        (['ROLLBACK; SAVEPOINT a; $insert; ROLLBACK TO a'], 'ended [] undone'),
        // The last end counts here too.
        (['ROLLBACK; SAVEPOINT a; $insert; ROLLBACK'], 'ended [] undone'),
        (
          ['ROLLBACK; SAVEPOINT a; $insert; RELEASE a; BEGIN; ROLLBACK'],
          'ended [2] undone',
        ),
        // Of the transaction itself it is only a savepoint.
        (['SAVEPOINT a; $insert; RELEASE a; ROLLBACK'], 'ended [] undone'),
      ]) {
        expect(await bodyEnd(db, 'ends', body), end, reason: '$body');
      }
    });

    test(
      'the savepoint of a DB.transaction within is none of the body',
      () async {
        Future<String> end(Future<void> Function() body) async {
          await db.table('ends').delete();
          final heard = <String>[];
          String end;
          try {
            await db.transaction(() async {
              await db.afterCommit(() => heard.add('committed'));
              db.afterRollback(() => heard.add('undone'));
              await db.table('ends').insert({'n': 1});
              await body();
            });
            end = 'done';
          } on StateError {
            end = 'ended';
          }
          final rows = [
            for (final row in await db.table('ends').get()) row['n'],
          ];
          return '$end $rows ${heard.join(', ')}';
        }

        Future<void> within() =>
            db.transaction(() => db.table('ends').insert({'n': 2}));

        // Nobody has asked for the loss of the first row to be a success.
        expect(
          await end(() async {
            await db.unprepared('ROLLBACK');
            await within();
          }),
          'ended [2] undone',
        );
        expect(
          await end(() async {
            await db.unprepared('COMMIT');
            await within();
          }),
          'done [1, 2] committed',
        );
        expect(
          await end(() async {
            await db.unprepared('ROLLBACK; SAVEPOINT a');
            await within();
            await db.unprepared('RELEASE a');
          }),
          'done [2] undone',
        );
      },
    );

    test('a callback follows the end of the work before it', () async {
      for (final MapEntry(key: scripts, value: heard)
          in endsOfCallbacks.entries) {
        if (scripts.startsWith('COMMIT; ROLLBACK')) {
          continue; // SQLite refuses a ROLLBACK with nothing open.
        }
        expect(
          await callbacksOfEnds(db, 'ends', scripts.split('|')),
          heard,
          reason: scripts,
        );
      }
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

      if (client == 'package') {
        test(
          'a ROLLBACK stands when a script behind it fails before its BEGIN',
          () async {
            for (final script in _failing) {
              expect(
                await bodyEnd(db, table, ['ROLLBACK', 'caught: $script']),
                lost,
                reason: script,
              );
            }
          },
        );
      }

      test('a callback follows the end of the work before it', () async {
        for (final MapEntry(key: scripts, value: heard)
            in endsOfCallbacks.entries) {
          expect(
            await callbacksOfEnds(db, table, scripts.split('|')),
            heard,
            reason: scripts,
          );
        }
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
        expect(await bodyEnd(db, table, ['COMMIT; COMMIT']), saved);
        for (final body in [
          ['ROLLBACK; COMMIT; BEGIN; INSERT INTO {t} VALUES (1); COMMIT'],
          ['ROLLBACK AND CHAIN; INSERT INTO {t} VALUES (1); COMMIT'],
        ]) {
          expect(await bodyEnd(db, table, body), savedLater, reason: '$body');
        }
      });
    });
  }
}

const _failing = [
  'SELECT * FROM nowhere; BEGIN; COMMIT; SELECT 1',
  'SELECT * FROM nowhere; BEGIN; COMMIT',
  'BEGIN; COMMIT; garbage',
];
