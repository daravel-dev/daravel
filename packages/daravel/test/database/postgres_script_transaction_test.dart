@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

/// A script (`DB.unprepared`) with a transaction of its own that stops before
/// its `COMMIT`: the next user of the pool gets neither what it wrote nor its
/// locks, nor what it set for the session. The MySQL and MariaDB run is
/// `daravel_mysql`'s `test/script_transaction_test.dart`.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;
  group('a script that stops inside its own transaction', skip: skip, () {
    PostgresDriver driver({int pool = 1}) {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      return PostgresDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 5432,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: pool,
      );
    }

    /// Looks at the server from outside, and holds a lock.
    late PostgresDriver other;

    setUp(() async {
      other = driver(pool: 2);
      await other.connect();
      await other.execute('DROP TABLE IF EXISTS script_rows');
      await other.execute(
        'CREATE TABLE script_rows (id INT PRIMARY KEY, body VARCHAR(20))',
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
        (await db.select('SELECT pg_backend_pid() AS id')).single['id'];

    Future<List<Object?>> bodies() async => [
      for (final row in await other.select(
        'SELECT body FROM script_rows ORDER BY id',
      ))
        row['body'],
    ];

    /// What [db] lends after its script has failed.
    Future<void> expectClean(PostgresDriver db) async {
      await db.transaction((tx) async {
        await tx.execute("INSERT INTO script_rows VALUES (3, 'three')");
      });
      expect(await bodies(), ['one', 'two', 'three']);
      // The first row is free.
      await other.execute("UPDATE script_rows SET body = '1' WHERE id = 1");
      expect(await bodies(), ['1', 'two', 'three']);
      expect(
        (await db.select("SELECT current_setting('work_mem') AS m"))
            .single['m'],
        isNot('77MB'),
      );
    }

    const start =
        "SET work_mem = '77MB'; BEGIN; "
        "UPDATE script_rows SET body = 'left behind' WHERE id = 1; ";
    const wait = "UPDATE script_rows SET body = 'never' WHERE id = 2; COMMIT";

    test('at an error', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      await expectLater(
        db.unprepared('${start}SELECT nothing; COMMIT'),
        throwsA(isA<Exception>()),
      );
      await expectClean(db);
    });

    // Not DB_QUERY_TIMEOUT: package:postgres does not hold a script to it.
    test("at the server's statement_timeout", () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      await other.transaction((tx) async {
        await tx.select('SELECT * FROM script_rows WHERE id = 2 FOR UPDATE');
        await expectLater(
          db.unprepared("SET statement_timeout = '500ms'; $start$wait"),
          throwsException,
        );
      });
      await expectClean(db);
    });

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
          throwsA(isA<Exception>()),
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

    test('at its end, without a COMMIT: the call fails', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      await expectLater(
        db.unprepared(start),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('left a transaction open'),
          ),
        ),
      );
      await expectClean(db);
    });

    test('one that succeeds keeps its connection', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      final before = await session(db);
      await db.unprepared("${start}COMMIT; RESET work_mem");
      expect(await session(db), before);
      expect(await bodies(), ['left behind', 'two']);
    });
  });
}
