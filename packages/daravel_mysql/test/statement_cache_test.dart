@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// The prepared statement cache of each pooled connection
/// (`statement_cache_size`, #781) against a real server, MySQL or MariaDB:
/// what its size does to the server's `Com_stmt_prepare`, the warning when
/// a pool can hold more than a quarter of `max_prepared_stmt_count`, and
/// the retry after the server refuses a prepare at that limit (1461).
///
/// Runs against `DARAVEL_TEST_MYSQL`, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
/// The retry test lowers `max_prepared_stmt_count` with `SET GLOBAL`, so it
/// also needs `DARAVEL_TEST_MYSQL_ROOT`, a user allowed to (as in CI), and
/// sets the variable back when it ends.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'statement cache (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final rootUrl = Platform.environment['DARAVEL_TEST_MYSQL_ROOT'];

  late List<String> warnings;
  final drivers = <MySqlDriver>[];

  MySqlDriver driver({
    String? at,
    int pool = 1,
    int cacheSize = MySqlDriver.defaultStatementCacheSize,
    MetricsRegistry? metrics,
  }) {
    final uri = Uri.parse(at ?? url);
    final user = uri.userInfo.split(':');
    final driver = MySqlDriver(
      name: 'mysql',
      host: uri.host,
      port: uri.hasPort ? uri.port : 3306,
      database: uri.path.replaceFirst('/', ''),
      username: user.first,
      password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      maxConnections: pool,
      statementCacheSize: cacheSize,
      metrics: metrics,
      onWarning: warnings.add,
    );
    drivers.add(driver);
    return driver;
  }

  /// A status variable of the session (one connection: `pool` 1) or of the
  /// server.
  Future<int> status(MySqlDriver on, String name, {bool global = false}) async {
    final rows = await on.select(
      "SHOW ${global ? 'GLOBAL' : 'SESSION'} STATUS LIKE '$name'",
    );
    return int.parse('${rows.single['Value']}');
  }

  setUp(() => warnings = <String>[]);

  tearDown(() async {
    for (final driver in drivers) {
      await driver.close();
    }
    drivers.clear();
  });

  test('with a metrics registry the pool says what it lends, what it keeps '
      'free and who waits, and each wait goes to db_pool_wait_seconds '
      '(#689)', () async {
    final registry = MetricsRegistry();
    final on = driver(metrics: registry);
    expect(on.poolUsage(), isNull, reason: 'not connected');
    await on.connect();
    final isHeld = Completer<void>();
    final release = Completer<void>();
    final held = on.transaction((tx) async {
      await tx.select('SELECT 1 AS one');
      isHeld.complete();
      await release.future;
    });
    await isHeld.future;
    final queued = on.select('SELECT 1 AS one');
    // It waits for this long at least: more than the bucket below holds.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final during = on.poolUsage()!;
    release.complete();
    await Future.wait([held, queued]);
    final after = on.poolUsage()!;
    expect((during.inUse, during.idle, during.waiting), (1, 0, 1));
    expect((after.inUse, after.idle, after.waiting), (0, 1, 0));
    final text = registry.render();
    double sample(String series) => double.parse(
      RegExp(
        '^${RegExp.escape(series)} (\\S+)\$',
        multiLine: true,
      ).firstMatch(text)!.group(1)!,
    );
    // Only the query queued behind the transaction waited over 0.1 s.
    expect(
      sample('db_pool_wait_seconds_count{connection="mysql"}') -
          sample('db_pool_wait_seconds_bucket{connection="mysql",le="0.1"}'),
      1,
    );
    final plain = driver();
    await plain.connect();
    expect(plain.poolUsage(), isNull);
  });

  /// Runs [distinct] statements [rounds] times over, on a pool of one
  /// connection that keeps [cacheSize] of them, and returns the server's
  /// `Com_stmt_prepare` delta and the driver's counters.
  Future<({int server, double prepares, double misses, double evictions})>
  measure(int cacheSize, {int distinct = 10, int rounds = 5}) async {
    final registry = MetricsRegistry();
    final db = driver(cacheSize: cacheSize, metrics: registry);
    await db.connect();
    double counted(String metric) =>
        registry.counter(metric, '').value({'connection': 'mysql'});
    // The first SHOW is checked as one statement (one prepare, closed at
    // once); the later ones run as text.
    await status(db, 'Com_stmt_prepare');
    final before = await status(db, 'Com_stmt_prepare');
    final prepares = counted('db_statement_prepares_total');
    final misses = counted('db_statement_cache_misses_total');
    final evictions = counted('db_statement_cache_evictions_total');
    for (var round = 0; round < rounds; round++) {
      for (var i = 0; i < distinct; i++) {
        final rows = await db.select('SELECT ? + $i AS v', [round]);
        expect('${rows.single['v']}', '${round + i}');
      }
    }
    final after = await status(db, 'Com_stmt_prepare');
    return (
      server: after - before,
      prepares: counted('db_statement_prepares_total') - prepares,
      misses: counted('db_statement_cache_misses_total') - misses,
      evictions: counted('db_statement_cache_evictions_total') - evictions,
    );
  }

  test('a cache of 2 prepares every one of 10 statements again each '
      'round; a cache of 64 prepares each once', () async {
    final small = await measure(2);
    final large = await measure(64);
    printOnFailure('cache 2: $small; cache 64: $large');
    expect(small.server, 50, reason: '5 rounds x 10 statements');
    expect(large.server, 10, reason: 'the first round only');
    // The driver's counters say what the server saw.
    expect(small.prepares, small.server);
    expect(small.misses, 50);
    // All but the two it keeps, and the pool's own `SET time_zone = ?`,
    // kept since the connection opened.
    expect(small.evictions, 49);
    expect(large.prepares, large.server);
    expect(large.misses, 10);
    expect(large.evictions, 0);
  });

  test(
    'a prepare refused at max_prepared_stmt_count (1461) closes the '
    'oldest half of the cache and is tried once more',
    () async {
      final admin = driver(at: rootUrl);
      await admin.connect();
      final original = (await admin.select(
        'SELECT @@max_prepared_stmt_count AS m',
      )).single['m'];
      // Read twice: the first is checked as one statement (prepared and
      // closed), so the count the second reads is the one that stays.
      await status(admin, 'Prepared_stmt_count', global: true);
      final registry = MetricsRegistry();
      final db = driver(cacheSize: 64, metrics: registry);
      await db.connect();
      // Last in, first out: the driver closes its statements before the
      // limit goes back up.
      addTearDown(
        () => admin.execute('SET GLOBAL max_prepared_stmt_count = $original'),
      );
      addTearDown(db.close);
      await db.select('SELECT ? AS v', [1]);
      final held = await status(admin, 'Prepared_stmt_count', global: true);
      final limit = held + 4;
      await admin.execute('SET GLOBAL max_prepared_stmt_count = $limit');

      for (var i = 0; i < 12; i++) {
        final rows = await db.select('SELECT ? + $i AS v', [1]);
        expect('${rows.single['v']}', '${1 + i}');
      }
      expect(
        await status(admin, 'Prepared_stmt_count', global: true),
        lessThanOrEqualTo(limit),
      );
      final evictions = registry
          .counter('db_statement_cache_evictions_total', '')
          .value({'connection': 'mysql'});
      expect(evictions, greaterThan(0), reason: 'the cache never filled');
    },
    skip: rootUrl == null || rootUrl.isEmpty
        ? 'needs DARAVEL_TEST_MYSQL_ROOT (SET GLOBAL)'
        : false,
  );

  test('a pool that can hold more than a quarter of max_prepared_stmt_count '
      'is warned about once; a small one is not', () async {
    final big = driver(pool: 10, cacheSize: 500);
    await big.connect();
    final max = int.parse(
      '${(await big.select('SELECT @@max_prepared_stmt_count AS m')).single['m']}',
    );
    // More connections of the same pool open: still one warning.
    await Future.wait([
      for (var i = 0; i < 4; i++) big.select('SELECT SLEEP(0.2) AS s'),
    ]);
    final expected = MySqlDriver.statementLimitWarning(
      'mysql',
      poolSize: 10,
      cacheSize: 500,
      maxPreparedStatements: max,
    );
    expect(expected, isNotNull, reason: 'the server allows $max');
    expect(warnings.where((w) => w.contains('max_prepared_stmt_count')), [
      expected,
    ]);

    warnings.clear();
    final small = driver(pool: 2);
    await small.connect();
    await small.select('SELECT 1 AS one');
    expect(warnings, isEmpty);
  });

  group('A prepared statement belongs to the database it was prepared in:', () {
    // Every user may read information_schema, which has a table of this name.
    const own = 'ENGINES';
    const sql = 'SELECT COUNT(*) AS n FROM $own WHERE ENGINE <> ?';
    late MySqlDriver db;
    late String home;

    setUp(() async {
      db = driver();
      await db.connect();
      home = '${(await db.select('SELECT DATABASE() AS d')).single['d']}';
      await db.unprepared(
        'DROP TABLE IF EXISTS $own; '
        'CREATE TABLE $own (ENGINE varchar(64), n int)',
      );
    });

    // Runs before the drivers are closed.
    tearDown(() => db.unprepared('DROP TABLE `$home`.$own'));

    Future<bool> isHome(QueryExecutor on) async =>
        (await on.select(sql, ['none'])).single['n'] == 0;

    for (final (what, use) in [
      ('USE', 'USE information_schema'),
      ('in small letters, quoted', ' use`information_schema`;'),
      ('behind a comment', '/* a */ -- b\n USE information_schema'),
      ('behind a hash', '# a\nUSE information_schema'),
      ('in a script', 'SELECT 1; USE information_schema; SELECT 2'),
      ('in a comment that is run', '/*! USE information_schema */'),
    ]) {
      test('$what is followed by the tables of the other one', () async {
        expect(await isHome(db), isTrue);
        await db.unprepared(use);
        expect(await isHome(db), isFalse);
        await db.unprepared('USE `$home`');
        expect(await isHome(db), isTrue);
      });

      test('$what, in a transaction', () async {
        expect(await isHome(db), isTrue);
        for (var i = 0; i < 2; i++) {
          await db.transaction((tx) async {
            expect(await isHome(tx), isTrue);
            await UnpreparedExecutor.run(tx, use);
            expect(await isHome(tx), isFalse);
            await UnpreparedExecutor.run(tx, 'USE `$home`');
            expect(await isHome(tx), isTrue);
          });
        }
      });
    }

    test('the columns are those of the other one too', () async {
      const all = 'SELECT * FROM $own WHERE ENGINE <> ? ORDER BY ENGINE';
      await db.execute('INSERT INTO $own VALUES (?, ?)', ['x', 7]);
      for (var i = 0; i < 3; i++) {
        expect(await db.select(all, ['none']), [
          {'ENGINE': 'x', 'n': 7},
        ]);
        await db.unprepared('USE information_schema');
        final row = (await db.select(all, ['none'])).first;
        expect(row.keys, contains('SUPPORT'));
        expect(row['ENGINE'], isNot('x'));
        await db.unprepared('USE `$home`');
      }
    });

    test('one that names it goes on', () async {
      for (final text in [
        'SELECT n FROM $own USE INDEX () WHERE n = 1',
        'UPDATE $own SET n = 1 WHERE n = 2',
        "SELECT 'use it' AS a",
        'SELECT 1; SELECT 2',
        'INSERT INTO $own (n) VALUES (3)',
        'SET @used = 1',
      ]) {
        await isHome(db);
        final before = await status(db, 'Com_stmt_prepare');
        await db.unprepared(text);
        await isHome(db);
        // One: after a script the text of `SHOW` is checked again.
        final now = await status(db, 'Com_stmt_prepare');
        expect(now - before, 1, reason: text);
      }
    });
  });

  test('A statement is read again after sql_mode has changed', () async {
    final db = driver();
    await db.connect();
    const text = "SELECT 'a' || ? AS v";
    Future<Object?> value(QueryExecutor on) async =>
        (await on.select(text, ['1'])).single['v'];

    final mode = (await db.select('SELECT @@sql_mode AS m')).single['m'];
    for (final set in [
      "SET SESSION sql_mode = 'PIPES_AS_CONCAT'",
      "set @@session.sql_mode='PIPES_AS_CONCAT'",
      "SET time_zone = '+00:00', SQL_MODE = 'PIPES_AS_CONCAT'",
    ]) {
      expect(await value(db), 1, reason: 'before $set');
      await db.unprepared(set);
      expect(await value(db), 'a1', reason: set);
      await db.unprepared("SET SESSION sql_mode = '$mode'");
      expect(await value(db), 1, reason: 'after $set');
      await db.transaction((tx) async {
        expect(await value(tx), 1);
        await UnpreparedExecutor.run(tx, set);
        expect(await value(tx), 'a1', reason: 'in a transaction, $set');
      });
    }

    // With a binding it is a prepared statement itself, kept like the others.
    for (final set in [
      'SET SESSION sql_mode = ?',
      'set @@session.sql_mode=?',
      '\n  /* as text */ SET SESSION SQL_MODE = ?',
    ]) {
      for (var i = 0; i < 2; i++) {
        expect(await value(db), 1, reason: 'before $set');
        await db.execute(set, ['PIPES_AS_CONCAT']);
        expect(await value(db), 'a1', reason: set);
        await db.execute(set, [mode]);
      }
      await db.transaction((tx) async {
        expect(await value(tx), 1);
        await tx.execute(set, ['PIPES_AS_CONCAT']);
        expect(await value(tx), 'a1', reason: 'in a transaction, $set');
      });
    }
  });
}
