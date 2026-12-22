@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// A script (`DB.unprepared`) with a transaction of its own that stops before
/// its `COMMIT`: the next user of the pool gets neither what it wrote nor its
/// locks, nor what it set for the session.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('a script that stops inside its own transaction', skip: skip, () {
    MySqlDriver driver({
      int pool = 1,
      Duration? queryTimeout = const Duration(seconds: 30),
      StatementTimeoutMode mode = StatementTimeoutMode.server,
    }) {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      return MySqlDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: pool,
        queryTimeout: queryTimeout,
        statementTimeoutMode: mode,
      );
    }

    /// Looks at the server from outside, and holds a lock.
    late MySqlDriver other;

    setUp(() async {
      other = driver(pool: 2, queryTimeout: const Duration(seconds: 3));
      await other.connect();
      await other.execute('DROP TABLE IF EXISTS script_rows');
      await other.execute(
        'CREATE TABLE script_rows (id INT PRIMARY KEY, body VARCHAR(20)) '
        'ENGINE=InnoDB',
      );
      await other.execute(
        "INSERT INTO script_rows VALUES (1, 'one'), (2, 'two')",
      );
    });
    tearDown(() async {
      await other.execute('DROP TABLE IF EXISTS script_rows');
      await other.close();
    });

    Future<Object?> session(QueryExecutor db) async =>
        (await db.select('SELECT CONNECTION_ID() AS id')).single['id'];

    Future<List<Object?>> bodies() async => [
      for (final row in await other.select(
        'SELECT body FROM script_rows ORDER BY id',
      ))
        row['body'],
    ];

    /// What [db] lends after its script has failed.
    Future<void> expectClean(MySqlDriver db) async {
      await db.transaction((tx) async {
        await tx.execute("INSERT INTO script_rows VALUES (3, 'three')");
      });
      expect(await bodies(), ['one', 'two', 'three']);
      // The first row is free.
      await other.execute("UPDATE script_rows SET body = '1' WHERE id = 1");
      expect(await bodies(), ['1', 'two', 'three']);
      expect(
        (await db.select('SELECT @@SESSION.sql_mode AS m')).single['m'],
        isNot(contains('NO_BACKSLASH_ESCAPES')),
      );
    }

    const start =
        "SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES'); "
        'START TRANSACTION; '
        "UPDATE script_rows SET body = 'left behind' WHERE id = 1; ";
    const wait = "UPDATE script_rows SET body = 'never' WHERE id = 2; COMMIT";

    test('at an error', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      await expectLater(
        db.unprepared('${start}SELECT nothing; COMMIT'),
        throwsA(isA<MySQLServerException>()),
      );
      await expectClean(db);
    });

    for (final mode in StatementTimeoutMode.values) {
      test('at DB_QUERY_TIMEOUT, ${mode.name} mode', () async {
        final db = driver(queryTimeout: const Duration(seconds: 1), mode: mode);
        await db.connect();
        addTearDown(db.close);
        await other.transaction((tx) async {
          await tx.select('SELECT * FROM script_rows WHERE id = 2 FOR UPDATE');
          await expectLater(db.unprepared('$start$wait'), throwsException);
        });
        await expectClean(db);
      });
    }

    test("at the end of the caller's time", () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      final token = CancellationToken()
        ..expireIn(const Duration(milliseconds: 400), 'the request ended');
      await other.transaction((tx) async {
        await tx.select('SELECT * FROM script_rows WHERE id = 2 FOR UPDATE');
        await expectLater(
          token.run(() => db.unprepared('$start$wait')),
          throwsException,
        );
      });
      await expectClean(db);
    });

    test(
      'several that wait for the one connection each get a clean one',
      () async {
        final db = driver();
        await db.connect();
        addTearDown(db.close);
        final failed = expectLater(
          db.unprepared('${start}SELECT nothing; COMMIT'),
          throwsA(isA<MySQLServerException>()),
        );
        final waiting = [
          for (var i = 10; i < 13; i++)
            db.transaction(
              (tx) => tx.execute("INSERT INTO script_rows VALUES ($i, 'w')"),
            ),
        ];
        await failed;
        await Future.wait(waiting);
        expect(await bodies(), ['one', 'two', 'w', 'w', 'w']);
      },
    );

    test('one that succeeds keeps its connection', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      final before = await session(db);
      await db.unprepared("${start}COMMIT; SET SESSION sql_mode = DEFAULT");
      expect(await session(db), before);
      expect(await bodies(), ['left behind', 'two']);
    });

    test('inside DB.transaction the transaction goes on', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      final before = await session(db);
      await db.transaction((tx) async {
        await tx.execute("UPDATE script_rows SET body = 'a' WHERE id = 1");
        await expectLater(
          (tx as UnpreparedExecutor).unprepared('SELECT 1; SELECT nothing'),
          throwsA(isA<MySQLServerException>()),
        );
        await tx.execute("UPDATE script_rows SET body = 'b' WHERE id = 2");
      });
      expect(await bodies(), ['a', 'b']);
      expect(await session(db), before);
    });
  });
}
