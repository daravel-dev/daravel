@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// A statement outside `DB.transaction` that leaves a transaction open: the
/// next user of the pool gets neither what it wrote nor its locks.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('a transaction left open on a pooled connection', skip: skip, () {
    final warnings = <String>[];

    Future<MySqlDriver> connect({
      int pool = 1,
      List<String> initCommands = const [],
    }) async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      final db = MySqlDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: pool,
        queryTimeout: const Duration(seconds: 3),
        initCommands: initCommands,
        onWarning: warnings.add,
      );
      await db.connect();
      addTearDown(db.close);
      return db;
    }

    /// Looks at the server from outside.
    late MySqlDriver other;

    /// The pool of one connection under test.
    late MySqlDriver db;

    Future<void> dropProcedures() async {
      for (final name in ['open_fails', 'open_returns']) {
        await other.unprepared('DROP PROCEDURE IF EXISTS $name');
      }
    }

    setUp(() async {
      other = await connect(pool: 2);
      // Before the close of its pool.
      addTearDown(() async {
        await dropProcedures();
        await other.execute('DROP TABLE IF EXISTS open_rows');
      });
      await other.execute('DROP TABLE IF EXISTS open_rows');
      await other.execute(
        'CREATE TABLE open_rows (id INT PRIMARY KEY, body VARCHAR(20)) '
        'ENGINE=InnoDB',
      );
      await other.execute(
        "INSERT INTO open_rows VALUES (1, 'one'), (2, 'two')",
      );
      await dropProcedures();
      const begin =
          'BEGIN START TRANSACTION; '
          "UPDATE open_rows SET body = 'left behind' WHERE id = 1;";
      await other.unprepared(
        'CREATE PROCEDURE open_fails() $begin SELECT nothing; COMMIT; END',
      );
      await other.unprepared(
        'CREATE PROCEDURE open_returns() $begin SELECT 1 AS n; END',
      );
      db = await connect();
      warnings.clear();
    });

    Future<Object?> session(QueryExecutor db) async =>
        (await db.select('SELECT CONNECTION_ID() AS id')).single['id'];

    Future<List<Object?>> bodies() async => [
      for (final row in await other.select(
        'SELECT body FROM open_rows ORDER BY id',
      ))
        row['body'],
    ];

    const write = "UPDATE open_rows SET body = 'left behind' WHERE id = 1";
    final leaves = <String, Future<void> Function()>{
      'a procedure that fails': () => expectLater(
        db.execute('CALL open_fails()'),
        throwsA(isA<MySQLServerException>()),
      ),
      'a procedure that returns': () => db.execute('CALL open_returns()'),
      'a procedure that returns, through select': () =>
          db.select('CALL open_returns()'),
      'a script': () => db.unprepared('START TRANSACTION; $write'),
      'a script that ends with a result set': () =>
          db.unprepared('START TRANSACTION; $write; SELECT 1'),
      'a script that turns autocommit off': () =>
          db.unprepared('SET autocommit = 0; $write'),
    };
    leaves.forEach((name, leave) {
      test(name, () async {
        await leave();
        await db.transaction(
          (tx) => tx.execute("INSERT INTO open_rows VALUES (3, 'three')"),
        );
        expect(await bodies(), ['one', 'two', 'three']);
        // The first row is free.
        await other.execute("UPDATE open_rows SET body = '1' WHERE id = 1");
        expect(await bodies(), ['1', 'two', 'three']);
        expect(warnings, [contains('transaction open')]);
      });
    });

    test('cannot come from an autocommit another query turned off', () async {
      await db.execute('SET autocommit = 0');
      await db.execute("UPDATE open_rows SET body = 'mine' WHERE id = 1");
      expect(await bodies(), ['mine', 'two']);
      expect(warnings, [contains('autocommit off')]);
    });

    test('is said once, and those that wait get a clean connection', () async {
      final left = [
        for (var i = 0; i < 3; i++) db.unprepared('START TRANSACTION; $write'),
      ];
      final waiting = [
        for (var i = 10; i < 13; i++)
          db.transaction(
            (tx) => tx.execute("INSERT INTO open_rows VALUES ($i, 'w')"),
          ),
      ];
      await Future.wait([...left, ...waiting]);
      expect(await bodies(), ['one', 'two', 'w', 'w', 'w']);
      expect(warnings, hasLength(1));
    });

    test('is none after ordinary work: the connection stays', () async {
      final before = await session(db);
      await db.select('SELECT * FROM open_rows');
      await db.select('SELECT * FROM open_rows WHERE id = ?', [1]);
      await db.execute('UPDATE open_rows SET body = ? WHERE id = ?', ['a', 1]);
      await db.unprepared("START TRANSACTION; $write; COMMIT; SELECT 1");
      await expectLater(db.select('SELECT nothing'), throwsException);
      await db.transaction((tx) => tx.select('SELECT * FROM open_rows'));
      await expectLater(
        db.transaction((tx) async {
          await tx.execute("UPDATE open_rows SET body = 'x' WHERE id = 2");
          throw const FormatException();
        }),
        throwsFormatException,
      );
      expect(await session(db), before);
      expect(await bodies(), ['left behind', 'two']);
      expect(warnings, isEmpty);
    });

    test('is the rule of a connection opened with autocommit off, which '
        'stays', () async {
      final db = await connect(initCommands: ['SET autocommit = 0']);
      final before = await session(db);
      await db.execute("UPDATE open_rows SET body = 'a' WHERE id = 1");
      await db.unprepared('COMMIT');
      expect(await session(db), before);
      expect(await bodies(), ['a', 'two']);
      expect(warnings, isEmpty);
    });
  });
}
