import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that has fewer connections to give than the pool may open.
void main() {
  late FakeMySql server;
  late List<String> warnings;

  setUp(() async {
    server = await FakeMySql.start();
    warnings = [];
    addTearDown(server.close);
  });

  MySqlDriver driver({
    int pool = 6,
    int sharedReads = 0,
    Duration connectTimeout = const Duration(seconds: 3),
  }) {
    final driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: pool,
      sharedReads: sharedReads,
      connectTimeout: connectTimeout,
      statementTimeoutMode: StatementTimeoutMode.client,
      onWarning: warnings.add,
    );
    addTearDown(driver.close);
    return driver;
  }

  Future<List<Object?>> storm(MySqlDriver db, int count) => Future.wait([
    for (var i = 0; i < count; i++) db.select('SELECT ? AS n', [i % 100]),
  ]);

  for (final sharedReads in [0, 8]) {
    group('A server with no connection left, sharing $sharedReads:', () {
      test('who asks waits for a connection the pool has', () async {
        server
          ..room = 2
          ..before = (_) =>
              Future<void>.delayed(const Duration(milliseconds: 5));
        final db = driver(sharedReads: sharedReads);
        await db.connect();
        expect(await storm(db, 60), hasLength(60));
        expect(server.open, 2);
        // Not once for each that asks: the server has enough to do.
        expect(server.refused, lessThanOrEqualTo(5));
      });
    });
  }

  test('the pool grows again once the server has room', () async {
    server
      ..room = 2
      ..before = (_) => Future<void>.delayed(const Duration(milliseconds: 20));
    final db = driver();
    await db.connect();
    await storm(db, 30);
    expect(server.open, 2);
    server.room = 100;
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await storm(db, 30);
    expect(server.open, 6);
  });

  test('the wait ends with the connect timeout, as in a full pool', () async {
    server.room = 1;
    final db = driver(
      pool: 3,
      connectTimeout: const Duration(milliseconds: 400),
    );
    await db.connect();
    server.before = (_) =>
        Future<void>.delayed(const Duration(milliseconds: 1500));
    final first = db.select('SELECT ? AS n', [1]);
    final watch = Stopwatch()..start();
    await expectLater(
      db.select('SELECT ? AS n', [2]),
      throwsA(isA<PoolExhaustedException>()),
    );
    expect(watch.elapsedMilliseconds, inInclusiveRange(350, 1300));
    await first;
  });

  test('another error of a new connection is not waited out', () async {
    server
      ..room = 1
      ..before = (_) => Future<void>.delayed(const Duration(milliseconds: 300));
    server.refusal = (nth) =>
        nth == 1 ? (1040, 'Too many connections') : (1045, 'Access denied');
    final db = driver();
    await db.connect();
    // One has the connection, and two ask for another at the same time.
    final errors = await Future.wait([
      for (var i = 0; i < 3; i++)
        db
            .select('SELECT ? AS n', [i])
            .then<Object?>((_) => null, onError: (Object error) => error),
    ]);
    expect(errors[0], isNull);
    expect(errors.whereType<MySQLServerException>().map((e) => e.errorCode), [
      1045,
    ]);
    expect(errors.nonNulls, hasLength(1));
  });

  test('says which numbers to change, once', () async {
    server
      ..room = 2
      ..before = (_) => Future<void>.delayed(const Duration(milliseconds: 5));
    final db = driver();
    await db.connect();
    warnings.clear();
    await storm(db, 60);
    expect(warnings, hasLength(1));
    expect(
      warnings.single,
      allOf(
        contains('Too many connections'),
        contains('DB_POOL_SIZE'),
        contains('max_connections'),
      ),
    );
  });

  test('a pool without a connection answers 503 and says why', () async {
    server.room = 0;
    final error = await driver().connect().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    expect(error, isA<PoolExhaustedException>());
    expect(
      '$error',
      allOf(contains('Too many connections'), contains('DB_POOL_SIZE')),
    );
  });

  test('a pool that lost its connections answers 503 to all that ask at '
      'once', () async {
    server.room = 1;
    final db = driver();
    await db.connect();
    server
      ..room = 0
      ..drop();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    server.refused = 0;
    final watch = Stopwatch()..start();
    final errors = await Future.wait([
      for (var i = 0; i < 5; i++)
        db
            .select('SELECT ? AS n', [i])
            .then<Object?>((_) => null, onError: (Object error) => error),
    ]);
    expect(errors, everyElement(isA<PoolExhaustedException>()));
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    // Each asks once, and once more when it had waited for another.
    expect(server.refused, lessThanOrEqualTo(10));
  });

  test('who waits gets a connection once the server has room, though nobody '
      'else asks', () async {
    server.room = 1;
    final db = driver();
    await db.connect();
    server.before = (value) =>
        Future<void>.delayed(Duration(milliseconds: value == 1 ? 2500 : 0));
    final first = db.select('SELECT ? AS n', [1]);
    final watch = Stopwatch()..start();
    final second = db.select('SELECT ? AS n', [2]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.refused, 1);
    server.room = 2;
    await second;
    expect(watch.elapsedMilliseconds, inInclusiveRange(900, 2200));
    await first;
  });

  test('who has waited longest is next, whoever asked the server '
      'meanwhile', () async {
    server
      ..room = 1
      ..before = (_) => Future<void>.delayed(const Duration(milliseconds: 700));
    final db = driver(connectTimeout: const Duration(seconds: 10));
    await db.connect();
    final order = <int>[];
    final asked = <Future<void>>[];
    for (var i = 0; i < 5; i++) {
      asked.add(db.select('SELECT ? AS n', [i]).then((_) => order.add(i)));
      await Future<void>.delayed(const Duration(milliseconds: 450));
    }
    await Future.wait(asked);
    expect(order, [0, 1, 2, 3, 4]);
  });
}
