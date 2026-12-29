@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/database/support/body_ends.dart';

/// Bodies that end their transaction with odd SQL, on MySQL or MariaDB:
/// `DARAVEL_TEST_MYSQL=mysql://user:password@host/db`. The other databases are
/// in `daravel/test/database/transaction_body_ends_test.dart`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL not set', () {}, skip: true);
    return;
  }
  const lost = 'ended [] undone';
  const saved = 'done [1] committed';
  // The callbacks are those of the row that a ROLLBACK took.
  const savedLater = 'done [1] undone';
  final table = 'body_ends_$pid';
  late DatabaseManager db;
  late bool isMariaDb;

  setUpAll(() async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: uri.path.substring(1),
            host: uri.host,
            port: uri.hasPort ? uri.port : 3306,
            username: user.first,
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
            options: const {'pool': 1},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
    final version = await db.select('SELECT VERSION() AS v');
    isMariaDb = '${version.single['v']}'.contains('MariaDB');
    await db.statement('CREATE TABLE $table (n INT PRIMARY KEY) ENGINE=InnoDB');
    for (final (name, body) in [
      ('back', 'ROLLBACK;'),
      ('back_and_fails', "ROLLBACK; SIGNAL SQLSTATE '45000';"),
      ('fails', "SIGNAL SQLSTATE '45000';"),
      ('shows_and_back', 'SELECT 1; SELECT 2; ROLLBACK;'),
    ]) {
      await db.unprepared('CREATE PROCEDURE ${table}_$name() BEGIN $body END');
    }
  });
  tearDownAll(() async {
    for (final name in ['back', 'back_and_fails', 'fails', 'shows_and_back']) {
      await db.unprepared('DROP PROCEDURE ${table}_$name');
    }
    await db.statement('DROP TABLE $table');
    await db.closeAll();
  });

  Future<void> check(List<List<String>> bodies, String end) async {
    for (final body in bodies) {
      expect(await bodyEnd(db, table, body), end, reason: '$body');
    }
  }

  test('a COMMIT with nothing open saves nothing', () async {
    await check([
      ['ROLLBACK; COMMIT'],
      ['one: ROLLBACK', 'one: COMMIT'],
    ], lost);
    await check([
      ['COMMIT; COMMIT'],
    ], saved);
    await check([
      ['ROLLBACK; COMMIT; BEGIN; INSERT INTO {t} VALUES (1); COMMIT'],
    ], savedLater);
  });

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

  test('END is no COMMIT on MariaDB', () async {
    if (!isMariaDb) {
      markTestSkipped('MySQL has no compound statement outside of a program.');
      return;
    }
    await check([
      ['BEGIN NOT ATOMIC ROLLBACK; END'],
      ['IF 1 THEN ROLLBACK; END IF'],
    ], lost);
    await check([
      ['BEGIN NOT ATOMIC DO 0; END'],
      ['BEGIN NOT ATOMIC DO 0; END; COMMIT'],
      ['BEGIN NOT ATOMIC DO 0; COMMIT; END'],
      ['IF 0 THEN ROLLBACK; END IF'],
    ], saved);
  });

  // What ends the transaction, and that no text says for certain.
  const unread = [
    'CALL {t}_back()',
    'CALL {t}_shows_and_back()',
    '/*!50000 ROLLBACK */',
    '#x\nROLLBACK',
    "PREPARE s FROM 'ROLLBACK'; EXECUTE s",
    'SELECT 5--1; ROLLBACK',
  ];

  test('an end that the text does not tell, behind one that it does', () async {
    for (final first in [
      'COMMIT; BEGIN; DELETE FROM {t}; INSERT INTO {t} VALUES (2)',
      'SET autocommit = 1',
    ]) {
      for (final text in unread) {
        final end = await bodyEnd(db, table, [first, text]);
        expect(end, startsWith('ended'), reason: '$first, $text');
        expect(end, endsWith(' undone'), reason: '$first, $text');
      }
    }
  });

  test('a BEGIN behind an end that the text does not tell', () async {
    await check([
      for (final text in unread) ...[
        [text, 'one: BEGIN'],
        ['$text; BEGIN'],
      ],
    ], lost);
  });

  test(
    'a procedure or a script that fails, and whose error is caught',
    () async {
      await check([
        ['caught: CALL {t}_back_and_fails()'],
        ['caught: CALL {t}_back_and_fails()', 'one: BEGIN'],
        ['caught: DO 0; ROLLBACK; garbage'],
        ['caught: ROLLBACK; BEGIN; garbage; COMMIT'],
      ], lost);
      await check([
        ['caught: CALL {t}_fails()'],
        ['caught: CALL {t}_fails()', 'one: DO 0'],
        // The server says how far it came.
        ['caught: garbage; ROLLBACK'],
        ['caught: DO 0; garbage; ROLLBACK; BEGIN'],
        ['caught: COMMIT; garbage; ROLLBACK'],
        ['caught: CREATE TABLE {t} (n INT)'],
        ['caught: CREATE TABLE {t} (n INT)', 'one: DO 0'],
      ], saved);
    },
  );
}
