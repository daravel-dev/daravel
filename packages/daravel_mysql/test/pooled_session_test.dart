@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart' show UnpreparedExecutor;
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// What one call leaves in the session of its connection does not reach the
/// next one that gets it.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('a pooled session', skip: skip, () {
    final warnings = <String>[];

    Future<MySqlDriver> connect({
      List<String> initCommands = const [],
      int sharedReads = 0,
      int pool = 1,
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
        sharedReads: sharedReads,
        initCommands: initCommands,
        onWarning: warnings.add,
      );
      await db.connect();
      addTearDown(db.close);
      return db;
    }

    /// Looks at the server from outside.
    late MySqlDriver other;

    setUp(() async {
      warnings.clear();
      other = await connect();
      for (final table in ['ps_events', 'ps_rows', 'ps_ids']) {
        await other.execute('DROP TABLE IF EXISTS $table');
        // Run before the close of its pool.
        addTearDown(() => other.execute('DROP TABLE IF EXISTS $table'));
      }
      await other.execute(
        'CREATE TABLE ps_events (id INT PRIMARY KEY, at TIMESTAMP NULL) '
        'ENGINE=InnoDB',
      );
      await other.execute(
        'CREATE TABLE ps_rows (id INT PRIMARY KEY, body VARCHAR(20)) '
        'ENGINE=InnoDB',
      );
      await other.execute("INSERT INTO ps_rows VALUES (1, 'one')");
      warnings.clear();
    });

    Future<List<Object?>> bodies(MySqlDriver db) async => [
      for (final row in await db.select('SELECT body FROM ps_rows ORDER BY id'))
        row['body'],
    ];
    Future<Object?> session(MySqlDriver db) async =>
        (await db.select('SELECT CONNECTION_ID() AS id')).single['id'];

    // --- the time zone

    final sets = <String, Future<void> Function(MySqlDriver db)>{
      'SET SESSION': (db) => db.execute("SET SESSION time_zone = '+07:00'"),
      'SET @@session.': (db) => db.execute("SET @@time_zone = '+07:00'"),
      'a script': (db) => db.unprepared("SELECT 1; SET time_zone = '+07:00'"),
      'a transaction': (db) =>
          db.transaction((tx) => tx.execute("SET time_zone = '+07:00'")),
      'a transaction that fails': (db) => db
          .transaction<void>((tx) async {
            await tx.execute("SET time_zone = '+07:00'");
            throw const FormatException();
          })
          .catchError((_) {}, test: (error) => error is FormatException),
    };
    sets.forEach((name, set) {
      test('has its own time zone again after $name', () async {
        final db = await connect();
        await set(db);
        await db.execute('INSERT INTO ps_events VALUES (1, ?)', [
          '2026-12-29 12:00:00',
        ]);
        expect(
          (await other.select('SELECT at FROM ps_events')).single['at'],
          '2026-12-29 12:00:00',
        );
      });
    });

    test('says once that a time zone set outside a transaction is gone, and '
        'nothing of one set inside', () async {
      final db = await connect();
      await db.transaction((tx) async {
        await tx.execute("SET time_zone = '+07:00'");
        final zone = await tx.select('SELECT @@session.time_zone AS z');
        expect(zone.single['z'], '+07:00');
      });
      await db.unprepared("SET time_zone = '+07:00'; DO 1");
      expect(warnings, isEmpty);
      await db.execute("SET time_zone = '+07:00'");
      await db.execute("SET time_zone = '+07:00'");
      expect(warnings, [allOf(contains('time_zone'), contains('DB_TIMEZONE'))]);
    });

    test('is kept after a query that only reads the time zone, or sets it for '
        'one statement', () async {
      final db = await connect();
      final before = await session(db);
      await db.select('SELECT @@session.time_zone AS z');
      if (await other
          .select('SELECT VERSION() AS v')
          .then((rows) => '${rows.single['v']}'.contains('MariaDB'))) {
        await db.execute("SET STATEMENT time_zone = '+07:00' FOR DO 0");
      }
      expect(await session(db), before);
      expect(warnings, isEmpty);
    });

    // --- the database

    for (final (what, use) in [
      ('a USE', 'USE information_schema'),
      ('a USE behind a comment', '/* tenant */ use`information_schema`'),
      ('a USE in a script', 'SELECT 1; USE information_schema; SELECT 2'),
      ('a USE in a comment that is run', '/*! USE information_schema */'),
      ('a USE right behind a version', '/*!40100USE information_schema */'),
    ]) {
      for (final fails in [false, true]) {
        test('is back in its own database after $what in a transaction that '
            '${fails ? 'fails' : 'commits'}', () async {
          final db = await connect();
          final work = db.transaction((tx) async {
            await UnpreparedExecutor.run(tx, use);
            expect(
              (await tx.select('SELECT DATABASE() AS d')).single['d'],
              'information_schema',
            );
            if (fails) throw const FormatException();
          });
          await (fails ? expectLater(work, throwsFormatException) : work);
          expect(await bodies(db), ['one']);
        });
      }
    }

    test('stays the same after a transaction that only names an index or has '
        'the word in a value', () async {
      final db = await connect();
      final before = await session(db);
      await db.transaction((tx) async {
        await tx.select('SELECT * FROM ps_rows USE INDEX (PRIMARY)');
        await UnpreparedExecutor.run(
          tx,
          'SELECT 1; SELECT * FROM ps_rows USE INDEX (PRIMARY)',
        );
        await tx.execute("INSERT INTO ps_rows VALUES (2, 'use it')");
      });
      expect(await session(db), before);
    });

    // --- autocommit off from the start

    const off = ['SET autocommit = 0'];

    test('opened with autocommit off saves what a call reported as done, '
        'whatever the next one does', () async {
      final db = await connect(initCommands: off);
      expect(await db.execute("INSERT INTO ps_rows VALUES (2, 'two')"), 1);
      expect(await bodies(other), ['one', 'two']);
      await db.unprepared('ROLLBACK');
      expect(await bodies(other), ['one', 'two']);
    });

    test('opened with autocommit off undoes what a call left that failed, and '
        'nobody saves it later', () async {
      await other.unprepared('DROP PROCEDURE IF EXISTS ps_fails');
      addTearDown(() => other.unprepared('DROP PROCEDURE IF EXISTS ps_fails'));
      await other.unprepared(
        "CREATE PROCEDURE ps_fails() BEGIN INSERT INTO ps_rows VALUES (2, 'two'); "
        'SELECT nothing; END',
      );
      final db = await connect(initCommands: off);
      await expectLater(
        db.execute('CALL ps_fails()'),
        throwsA(isA<MySQLServerException>()),
      );
      await db.unprepared('COMMIT');
      expect(await bodies(db), ['one']);
      expect(await bodies(other), ['one']);
    });

    test('opened with autocommit off reads what others have saved since, alone '
        'and with others', () async {
      final db = await connect(initCommands: off, sharedReads: 8);
      Future<Object?> read() async => (await db.select(
        'SELECT body FROM ps_rows WHERE id = ?',
        [1],
      )).single['body'];
      for (var i = 0; i < 4; i++) {
        expect(await read(), 'one');
      }
      final before = await session(db);
      await other.execute("UPDATE ps_rows SET body = 'new' WHERE id = 1");
      expect(await read(), 'new');
      expect(await Future.wait([for (var i = 0; i < 9; i++) read()]), [
        for (var i = 0; i < 9; i++) 'new',
      ]);
      await other.execute("UPDATE ps_rows SET body = 'last' WHERE id = 1");
      expect(await read(), 'last');
      expect(await session(db), before);
    });

    test('opened with autocommit off is closed when a call has turned it on, '
        'so that the next one that fails leaves nothing', () async {
      await other.unprepared('DROP PROCEDURE IF EXISTS ps_fails');
      addTearDown(() => other.unprepared('DROP PROCEDURE IF EXISTS ps_fails'));
      await other.unprepared(
        "CREATE PROCEDURE ps_fails() BEGIN INSERT INTO ps_rows VALUES (2, 'two'); "
        'SELECT nothing; END',
      );
      final db = await connect(initCommands: off);
      await db.unprepared('SET autocommit = 1');
      await expectLater(
        db.execute('CALL ps_fails()'),
        throwsA(isA<MySQLServerException>()),
      );
      expect(await bodies(other), ['one']);
      final before = await session(db);
      await db.unprepared('SET autocommit = 0');
      expect(await session(db), before);
    });

    test('opened with autocommit off has DB.transaction as always', () async {
      final db = await connect(initCommands: off);
      final before = await session(db);
      await expectLater(
        db.transaction((tx) async {
          await tx.execute("INSERT INTO ps_rows VALUES (2, 'two')");
          throw const FormatException();
        }),
        throwsFormatException,
      );
      await db.transaction(
        (tx) => tx.execute("INSERT INTO ps_rows VALUES (3, 'three')"),
      );
      expect(await bodies(other), ['one', 'three']);
      expect(await session(db), before);
    });

    // --- the lock of a migration

    test('gives back the lock its transaction joined, also when another '
        'transaction joined one meanwhile and has ended first', () async {
      final db = await connect(pool: 2);
      final locks = [
        for (final name in ['ps_one', 'ps_two'])
          (await db.advisoryLock(name, wait: Duration.zero))!,
      ];
      addTearDown(() => Future.wait([for (final it in locks) it.release()]));
      final hasJoined = Completer<void>();
      final twoIsOver = Completer<void>();
      final one = db.transaction((tx) async {
        expect(await locks[0].join(tx), isTrue);
        hasJoined.complete();
        await twoIsOver.future;
      });
      await hasJoined.future;
      await db.transaction(
        (tx) async => expect(await locks[1].join(tx), isTrue),
      );
      twoIsOver.complete();
      await one;
      // Taken again by another session: nobody has them.
      await other.transaction((tx) async {
        for (final lock in locks) {
          expect(await lock.join(tx), isTrue);
        }
      });
    });

    test('gives back a lock that its transaction has joined twice', () async {
      final db = await connect();
      final lock = (await db.advisoryLock('ps_one', wait: Duration.zero))!;
      addTearDown(lock.release);
      await db.transaction((tx) async {
        expect(await lock.join(tx), isTrue);
        expect(await lock.join(tx), isTrue);
      });
      await other.transaction(
        (tx) async => expect(await lock.join(tx), isTrue),
      );
    });

    // --- large ids

    test('gives the id of a row as it is, above 2^63 too', () async {
      await other.execute(
        'CREATE TABLE ps_ids (id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, '
        'n INT) AUTO_INCREMENT=9223372036854775806',
      );
      const sql = 'INSERT INTO ps_ids (n) VALUES (?)';
      final ids = [
        for (var i = 0; i < 4; i++) await other.insertGetId(sql, [i]),
      ];
      expect(ids, [
        9223372036854775806,
        9223372036854775807,
        BigInt.parse('9223372036854775808'),
        BigInt.parse('9223372036854775809'),
      ]);
      for (final (i, id) in ids.indexed) {
        final rows = await other.select(
          'SELECT id, n FROM ps_ids WHERE id = ?',
          [id],
        );
        expect(rows, [
          {'id': id, 'n': i},
        ]);
      }
    });
  });
}
