// #156: DB_QUERY_TIMEOUT enforced by the server.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

void main() {
  group('without a server', () {
    test('the session statement per server', () {
      const second = Duration(milliseconds: 1500);
      expect(
        MySqlDriver.sessionTimeoutStatement(second, version: '8.4.3'),
        'SET SESSION max_execution_time = 1500',
      );
      expect(
        MySqlDriver.sessionTimeoutStatement(
          second,
          version: '11.4.2-MariaDB-ubu2404',
        ),
        'SET SESSION max_statement_time = 1.5',
      );
      expect(
        MySqlDriver.sessionTimeoutStatement(
          second,
          version: null,
          dialect: SqlDialect.mariadb,
        ),
        'SET SESSION max_statement_time = 1.5',
      );
    });

    test('the lock wait statement rounds up to whole seconds, at least 1', () {
      expect(
        MySqlDriver.lockWaitStatement(const Duration(milliseconds: 1500)),
        'SET SESSION innodb_lock_wait_timeout = 2',
      );
      expect(
        MySqlDriver.lockWaitStatement(const Duration(milliseconds: 10)),
        'SET SESSION innodb_lock_wait_timeout = 1',
      );
    });

    test('with server-side timeouts the lock wait keeps half a second clear '
        'of the statement timeout (#761)', () {
      String server(int ms) => MySqlDriver.lockWaitStatement(
        Duration(milliseconds: ms),
        serverTimeouts: true,
      ).split(' = ').last;
      // 1.5 s or more: half a second less, rounded down.
      expect(server(30000), '29');
      expect(server(2600), '2');
      expect(server(2499), '1');
      expect(server(2000), '1');
      expect(server(1500), '1');
      // Below 1.5 s: rounded up, plus one.
      expect(server(1499), '3');
      expect(server(1000), '2');
      expect(server(10), '2');
      // Without them: rounded up, as before.
      expect(
        MySqlDriver.lockWaitStatement(const Duration(seconds: 30)),
        'SET SESSION innodb_lock_wait_timeout = 30',
      );
    });

    test('3024 and 1969 are timeouts, and never retried', () {
      expect(MySqlDriver.isTimeoutCode(3024), isTrue);
      expect(MySqlDriver.isTimeoutCode(1969), isTrue);
      expect(MySqlDriver.isTimeoutCode(1205), isFalse);
      final driver = MySqlDriver(host: 'h', database: 'd');
      expect(
        driver.isRetryableError(
          const StatementTimeoutException('x', code: 3024),
        ),
        isFalse,
      );
    });

    test('server mode by default; client from statement_timeout_mode', () {
      ConnectionConfig config(Map<String, Object?> options) =>
          ConnectionConfig(driver: 'mysql', database: 'd', options: options);
      final server = MySqlDriver.fromConfig('mysql', config(const {}));
      expect(server.statementTimeoutMode, StatementTimeoutMode.server);
      expect(server.serverSideTimeouts, isTrue);
      final client = MySqlDriver.fromConfig(
        'mysql',
        config(const {'statement_timeout_mode': 'client'}),
      );
      expect(client.statementTimeoutMode, StatementTimeoutMode.client);
      expect(client.serverSideTimeouts, isFalse);
      final none = MySqlDriver.fromConfig(
        'mysql',
        config(const {'query_timeout': '0'}),
      );
      expect(none.serverSideTimeouts, isFalse, reason: 'no timeout, none set');
    });
  });

  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'statement timeouts (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');

  MySqlDriver driver({
    StatementTimeoutMode mode = StatementTimeoutMode.server,
    void Function(String)? onWarning,
    List<String> initCommands = const [],
    String? username,
    String? password,
    Duration queryTimeout = const Duration(seconds: 1),
  }) => MySqlDriver(
    host: uri.host,
    port: uri.hasPort ? uri.port : 3306,
    database: uri.path.replaceFirst('/', ''),
    username: username ?? user.first,
    password:
        password ?? (user.length > 1 ? Uri.decodeComponent(user[1]) : null),
    maxConnections: 1,
    queryTimeout: queryTimeout,
    statementTimeoutMode: mode,
    onWarning: onWarning,
    initCommands: initCommands,
  );

  Future<bool> isMariaDbServer(MySqlDriver db) async =>
      '${(await db.select('SELECT VERSION() AS v')).first['v']}'
          .toLowerCase()
          .contains('mariadb');

  // A SELECT that computes for some seconds (150^4 rows to count; it ends by
  // itself if nothing stops it) and that the server stops and reports, with
  // 3024 or 1969. Not SLEEP: on MariaDB
  // 11.8 the thread that ends statements and the sleeping one can wait for
  // each other's lock for 2 s, so the timeout came at 3 s instead of 1 (#808).
  const slow =
      'WITH RECURSIVE d (n) AS '
      '(SELECT 1 UNION ALL SELECT n + 1 FROM d WHERE n < 150) '
      'SELECT COUNT(*) AS c FROM d a, d b, d c, d e';

  group('integration', () {
    test('a slow SELECT is stopped by the server within the timeout, and the '
        'connection is used again', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      final before = (await db.select('SELECT CONNECTION_ID() AS id')).first;
      final watch = Stopwatch()..start();
      await expectLater(
        db.select(slow),
        throwsA(
          isA<StatementTimeoutException>().having(
            (e) => e.code,
            'code',
            anyOf(3024, 1969),
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      final after = (await db.select('SELECT CONNECTION_ID() AS id')).first;
      expect(
        after['id'],
        before['id'],
        reason: 'no second connection, no KILL',
      );
    });

    test('inside a transaction: the timeout rolls back cleanly and the next '
        'transaction runs on the same connection', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      await db.execute('DROP TABLE IF EXISTS b2_items');
      await db.execute('CREATE TABLE b2_items (id INT PRIMARY KEY)');
      addTearDown(() => db.execute('DROP TABLE IF EXISTS b2_items'));
      final id = (await db.select('SELECT CONNECTION_ID() AS id')).first['id'];
      await expectLater(
        db.transaction<void>((tx) async {
          await tx.execute('INSERT INTO b2_items VALUES (1)');
          await tx.select(slow);
        }),
        throwsA(isA<StatementTimeoutException>()),
      );
      expect(await db.select('SELECT * FROM b2_items'), isEmpty);
      final again = await db.transaction(
        (tx) async => (await tx.select('SELECT CONNECTION_ID() AS id')).first,
      );
      expect(again['id'], id);
    });

    test('client mode: the same exception, without a code', () async {
      final db = driver(mode: StatementTimeoutMode.client);
      await db.connect();
      addTearDown(db.close);
      expect(db.serverSideTimeouts, isFalse);
      final before = (await db.select('SELECT CONNECTION_ID() AS id')).first;
      final watch = Stopwatch()..start();
      await expectLater(
        db.select(slow),
        throwsA(
          isA<StatementTimeoutException>()
              .having(
                (e) => e.message,
                'message',
                'Query timed out after 0:00:01.000000',
              )
              .having((e) => e.code, 'code', isNull)
              .having((e) => e.timeout, 'timeout', const Duration(seconds: 1)),
        ),
      );
      // The client ends the statement with KILL QUERY: the same connection
      // is free again soon, well before the statement would end by itself.
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      final after = (await db.select('SELECT CONNECTION_ID() AS id')).first;
      expect(after['id'], before['id']);
    });

    test('client mode: the shorter limit of the work is not the timeout of '
        'the statement', () async {
      final db = driver(
        mode: StatementTimeoutMode.client,
        queryTimeout: const Duration(seconds: 20),
      );
      await db.connect();
      addTearDown(db.close);
      final token = CancellationToken()
        // ignore: invalid_use_of_internal_member
        ..expireIn(const Duration(seconds: 1), 'the work ended');
      await expectLater(
        token.run(() => db.select(slow)),
        throwsA(isNot(isA<StatementTimeoutException>())),
      );
    });

    test('a server that refuses the variable falls back to the client, '
        'with one warning', () async {
      final warnings = <String>[];
      // A variable the server does not know stands in for one it refuses:
      // both take the same fallback (1193, 1227).
      final db = driver(onWarning: warnings.add);
      await db.connect();
      addTearDown(db.close);
      final version =
          '${(await db.select('SELECT VERSION() AS v')).first['v']}';
      if (version.toLowerCase().contains('mariadb')) {
        markTestSkipped('MariaDB: the version picks its own variable');
        return;
      }
      final refused = MySqlDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: 1,
        queryTimeout: const Duration(seconds: 1),
        onWarning: warnings.add,
        // MySQL does not know max_statement_time (1193).
        dialect: SqlDialect.mariadb,
      );
      await refused.connect();
      addTearDown(refused.close);
      expect(refused.serverSideTimeouts, isFalse);
      // The client rule for the lock wait, not the server's (2 for 1 s).
      final rows = await refused.select(
        'SELECT @@SESSION.innodb_lock_wait_timeout AS l',
      );
      expect('${rows.first['l']}', '1');
      expect(warnings, hasLength(1));
      expect(warnings.single, contains('enforced by the client'));
    });

    test('after the fallback an initCommand that sets the session lock wait '
        'keeps it; one that only reads it does not', () async {
      final db = driver();
      await db.connect();
      addTearDown(db.close);
      if (await isMariaDbServer(db)) {
        markTestSkipped('MariaDB: the version picks its own variable');
        return;
      }
      Future<String> lockWaitAfterFallback(String initCommand) async {
        final refused = MySqlDriver(
          host: uri.host,
          port: uri.hasPort ? uri.port : 3306,
          database: uri.path.replaceFirst('/', ''),
          username: user.first,
          password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          maxConnections: 1,
          queryTimeout: const Duration(seconds: 1),
          onWarning: (_) {},
          // MySQL does not know max_statement_time (1193).
          dialect: SqlDialect.mariadb,
          initCommands: [initCommand],
        );
        await refused.connect();
        addTearDown(refused.close);
        expect(refused.serverSideTimeouts, isFalse);
        final rows = await refused.select(
          'SELECT @@SESSION.innodb_lock_wait_timeout AS l',
        );
        return '${rows.first['l']}';
      }

      for (final sets in [
        'SET SESSION innodb_lock_wait_timeout = 7',
        'set innodb_lock_wait_timeout=7',
        'SET @@session.innodb_lock_wait_timeout := 7',
      ]) {
        expect(await lockWaitAfterFallback(sets), '7', reason: sets);
      }
      // Not a setter: the client rule (1 for 1 s), not the server's (2).
      expect(
        await lockWaitAfterFallback('SELECT @@innodb_lock_wait_timeout'),
        '1',
      );
    });

    /// [sql], run in a transaction of [waiter] while another connection
    /// holds the lock of row 1: the error it ended with, and how long it
    /// waited.
    Future<(Object?, Duration)> waitForRowLock(
      MySqlDriver waiter,
      String sql,
    ) async {
      // It is not what is under test: a slow disk may hold up its tables.
      final holder = driver(queryTimeout: const Duration(seconds: 30));
      await holder.connect();
      addTearDown(holder.close);
      await holder.execute('DROP TABLE IF EXISTS db1_lock_wait');
      await holder.execute(
        'CREATE TABLE db1_lock_wait (id INT PRIMARY KEY, v INT) '
        'ENGINE=InnoDB',
      );
      addTearDown(() => holder.execute('DROP TABLE IF EXISTS db1_lock_wait'));
      await holder.execute('INSERT INTO db1_lock_wait VALUES (1, 0)');
      final locked = Completer<void>();
      final release = Completer<void>();
      final holding = holder.transaction<void>((tx) async {
        await tx.execute('UPDATE db1_lock_wait SET v = 1 WHERE id = 1');
        locked.complete();
        await release.future;
      });
      await locked.future;
      final watch = Stopwatch()..start();
      Object? error;
      try {
        await waiter.transaction<void>((tx) => tx.execute(sql));
      } on Object catch (e) {
        error = e;
      } finally {
        watch.stop();
        release.complete();
        await holding;
      }
      return (error, watch.elapsed);
    }

    const write = 'UPDATE db1_lock_wait SET v = 2 WHERE id = 1';
    const lockingReads = [
      'SELECT v FROM db1_lock_wait WHERE id = 1 FOR UPDATE',
      'SELECT v FROM db1_lock_wait WHERE id = 1 LOCK IN SHARE MODE',
    ];

    Matcher lockWaitTimeout(MySqlDriver db) => isA<MySQLServerException>()
        .having((e) => e.errorCode, 'errorCode', 1205)
        .having(db.isRetryableError, 'isRetryableError', isTrue);

    Matcher statementTimeout(int code) =>
        isA<StatementTimeoutException>().having((e) => e.code, 'code', code);

    // DB-1 (Reviewer RSEQ 49 #7): max_execution_time bounds only SELECT
    // and the client backstop is off inside a transaction, so an UPDATE
    // waiting for a row lock there waited for the server's 50 s. #761: the
    // lock wait at the statement timeout's second raced it, on MariaDB
    // for every statement and on MySQL for locking reads.
    test(
      'with a 2 s timeout a write and a locking read waiting for a row '
      'lock end after 1 s with the retryable 1205, on both servers',
      () async {
        final waiter = driver(queryTimeout: const Duration(seconds: 2));
        await waiter.connect();
        addTearDown(waiter.close);
        for (final sql in [write, ...lockingReads]) {
          final (error, elapsed) = await waitForRowLock(waiter, sql);
          expect(error, lockWaitTimeout(waiter), reason: sql);
          expect(elapsed, lessThan(const Duration(milliseconds: 1800)));
        }
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    // Below 1.5 s the lock wait cannot be half a second shorter (its
    // minimum is 1 s), so it is one second longer than the timeout
    // rounded up: the statement timeout ends what it bounds.
    test(
      'with a 1 s timeout the statement timeout ends the wait where it '
      'applies (not retried); a MySQL write waits 2 s for its 1205',
      () async {
        final waiter = driver();
        await waiter.connect();
        addTearDown(waiter.close);
        final mariaDb = await isMariaDbServer(waiter);
        for (final sql in lockingReads) {
          final (error, elapsed) = await waitForRowLock(waiter, sql);
          expect(error, statementTimeout(mariaDb ? 1969 : 3024), reason: sql);
          expect(waiter.isRetryableError(error!), isFalse);
          expect(elapsed, lessThan(const Duration(milliseconds: 1800)));
        }
        final (error, elapsed) = await waitForRowLock(waiter, write);
        if (mariaDb) {
          expect(error, statementTimeout(1969));
          expect(waiter.isRetryableError(error!), isFalse);
          expect(elapsed, lessThan(const Duration(milliseconds: 1800)));
        } else {
          // max_execution_time does not bound an UPDATE.
          expect(error, lockWaitTimeout(waiter));
          expect(elapsed, greaterThan(const Duration(milliseconds: 1800)));
          expect(elapsed, lessThan(const Duration(seconds: 4)));
        }
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test('the session lock wait per mode and timeout', () async {
      Future<String> lockWait(MySqlDriver db) async {
        await db.connect();
        addTearDown(db.close);
        final rows = await db.select(
          'SELECT @@SESSION.innodb_lock_wait_timeout AS l',
        );
        return '${rows.first['l']}';
      }

      expect(await lockWait(driver(mode: StatementTimeoutMode.client)), '1');
      expect(await lockWait(driver()), '2');
      expect(
        await lockWait(driver(queryTimeout: const Duration(seconds: 2))),
        '1',
      );
      expect(
        await lockWait(driver(queryTimeout: const Duration(seconds: 30))),
        '29',
      );
    });

    test('an initCommand that sets its own lock wait wins', () async {
      final db = driver(
        initCommands: ['SET SESSION innodb_lock_wait_timeout = 7'],
      );
      await db.connect();
      addTearDown(db.close);
      final rows = await db.select(
        'SELECT @@SESSION.innodb_lock_wait_timeout AS t',
      );
      expect('${rows.first['t']}', '7');
    });

    test('transaction(attempts: 2) after a 1205 rolls the whole first attempt '
        'back: its earlier statements are not applied twice', () async {
      final holder = driver(queryTimeout: const Duration(seconds: 30));
      await holder.connect();
      addTearDown(holder.close);
      await holder.execute('DROP TABLE IF EXISTS db1_retry_lock');
      await holder.execute('DROP TABLE IF EXISTS db1_retry_log');
      await holder.execute(
        'CREATE TABLE db1_retry_lock (id INT PRIMARY KEY, v INT) '
        'ENGINE=InnoDB',
      );
      await holder.execute(
        'CREATE TABLE db1_retry_log (attempt INT) ENGINE=InnoDB',
      );
      addTearDown(() async {
        await holder.execute('DROP TABLE IF EXISTS db1_retry_lock');
        await holder.execute('DROP TABLE IF EXISTS db1_retry_log');
      });
      await holder.execute('INSERT INTO db1_retry_lock VALUES (1, 0)');

      final base = Directory.systemTemp.createTempSync('daravel_db1_retry');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.hasPort ? uri.port : 3306}',
            'DB_DATABASE': uri.path.replaceFirst('/', ''),
            'DB_USERNAME': user.first,
            'DB_PASSWORD': user.length > 1 ? Uri.decodeComponent(user[1]) : '',
            // 1 s of lock wait, before the statement timeout (#761).
            'DB_QUERY_TIMEOUT': '2',
          })
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      addTearDown(app.shutdown);

      final locked = Completer<void>();
      final release = Completer<void>();
      final holding = holder.transaction<void>((tx) async {
        await tx.execute('UPDATE db1_retry_lock SET v = 1 WHERE id = 1');
        locked.complete();
        await release.future;
      });
      await locked.future;
      var attempt = 0;
      try {
        await app.run(
          () => DB.transaction(() async {
            attempt++;
            await DB.table('db1_retry_log').insert({'attempt': attempt});
            if (attempt == 1) {
              // Waits for the held row lock: 1205 after about 1 s.
              await DB.statement(
                'UPDATE db1_retry_lock SET v = 2 WHERE id = 1',
              );
            }
          }, attempts: 2),
        );
      } finally {
        release.complete();
        await holding;
      }
      expect(attempt, 2);
      final rows = await holder.select(
        'SELECT attempt FROM db1_retry_log ORDER BY attempt',
      );
      expect(rows.map((r) => '${r['attempt']}'), ['2']);
    }, timeout: const Timeout(Duration(seconds: 90)));
  });
}
