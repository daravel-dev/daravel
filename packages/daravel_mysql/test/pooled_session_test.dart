@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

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
  });
}
