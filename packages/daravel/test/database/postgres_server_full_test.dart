import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/fake_postgres.dart';
import 'support/late_refusal.dart';

/// A server that has fewer connections to give than the pool may open: what
/// `max_connections` is when several isolates, or two versions during a
/// deploy, want more than that together.
final class _Full {
  /// How many sessions it lets in, and how many it refused.
  int room = 2;
  int refused = 0;
  int open = 0;

  /// How long a statement takes.
  Duration work = const Duration(milliseconds: 5);
  late final FakePostgres server;

  static Future<_Full> start() async {
    final full = _Full();
    final sessions = <FakeSession>{};
    final answers = <FakeSession, FakeTransactions>{};
    full.server = await FakePostgres.start(
      onBatch: (session, last) async {
        if (last == '') {
          if (full.open >= full.room) {
            full.refused++;
            session.send(
              Reply.error(
                '53300',
                'sorry, too many clients already',
                severity: 'FATAL',
              ),
            );
            await session.socket.close();
            return;
          }
          full.open++;
          sessions.add(session);
          answers[session] = FakeTransactions(
            replies: {
              'select n': [
                ...Reply.columns(const {'n': 23}),
                ...Reply.row([Reply.int32(1)]),
                ...Reply.done('SELECT 1'),
              ],
            },
          );
          unawaited(
            session.socket.done.then(
              (_) => sessions.remove(session) ? full.open-- : 0,
              onError: (_) => sessions.remove(session) ? full.open-- : 0,
            ),
          );
          session.send(Reply.trusted);
          return;
        }
        await Future<void>.delayed(full.work);
        await answers[session]!.answer(session, last);
      },
    );
    addTearDown(full.server.stop);
    return full;
  }

  final List<String> warnings = [];

  PostgresDriver driver({
    int pool = 6,
    Duration connectTimeout = const Duration(seconds: 3),
    int sharedReads = 0,
  }) {
    final driver = PostgresDriver.fromConfig(
      'pgsql',
      ConnectionConfig(
        driver: 'pgsql',
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        options: {
          'pool': pool,
          'sslmode': 'disable',
          'connect_timeout': connectTimeout.inSeconds,
          'shared_reads': sharedReads,
        },
      ),
      onWarning: warnings.add,
    );
    addTearDown(driver.close);
    return driver;
  }
}

void main() {
  for (final sharedReads in [0, 8]) {
    group('A server with no connection left, sharing $sharedReads:', () {
      test('who asks waits for a connection the pool has', () async {
        final full = await _Full.start();
        final db = full.driver(sharedReads: sharedReads);
        await db.connect();
        final rows = await Future.wait([
          for (var i = 0; i < 60; i++) db.select('select n'),
        ]);
        expect(rows, everyElement(hasLength(1)));
        expect(full.open, 2);
        // Not once for each that asks: the server has enough to do.
        expect(full.refused, lessThanOrEqualTo(5));
      });

      test('the pool grows again once the server has room', () async {
        final full = await _Full.start()
          ..work = const Duration(milliseconds: 20);
        final db = full.driver();
        await db.connect();
        Future<void> storm() =>
            Future.wait([for (var i = 0; i < 30; i++) db.select('select n')]);
        await storm();
        expect(full.open, 2);
        full.room = 100;
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        await storm();
        expect(full.open, 6);
      });
    });
  }

  test('who waits meanwhile keeps the place in the queue', () async {
    final full = await _Full.start();
    final db = full.driver(pool: 4);
    await db.connect();
    final order = <int>[];
    await Future.wait([
      for (var i = 0; i < 40; i++)
        db.transaction((tx) async {
          order.add(i);
          await tx.select('select n');
        }),
    ]);
    // Three asked the server for more, and two of them had to come back.
    expect(order.toSet(), hasLength(40));
    expect(order.indexOf(3), lessThan(6));
    expect(order.last, greaterThan(35));
  });

  test('the wait ends with the connect timeout, as in a full pool', () async {
    final full = await _Full.start()
      ..room = 1
      ..work = Duration.zero;
    final db = full.driver(pool: 3, connectTimeout: const Duration(seconds: 1));
    await db.connect();
    full.work = const Duration(milliseconds: 2500);
    final first = db.select('select n');
    final watch = Stopwatch()..start();
    await expectLater(
      db.select('select n'),
      throwsA(isA<PoolExhaustedException>()),
    );
    expect(watch.elapsedMilliseconds, inInclusiveRange(950, 2300));
    await first;
  });

  test('says which numbers to change, once', () async {
    final full = await _Full.start();
    final db = full.driver();
    await db.connect();
    await Future.wait([for (var i = 0; i < 60; i++) db.select('select n')]);
    expect(full.warnings, hasLength(1));
    expect(
      full.warnings.single,
      allOf(
        contains('too many clients'),
        contains('DB_POOL_SIZE'),
        contains('max_connections'),
      ),
    );
  });

  test('a pool without a connection answers 503 and says why', () async {
    final full = await _Full.start()
      ..room = 0;
    final error = await full.driver().connect().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    expect(error, isA<PoolExhaustedException>());
    expect(
      '$error',
      allOf(contains('too many clients'), contains('DB_POOL_SIZE')),
    );
  });

  // The second as on Windows, where it comes on top of its own two. The third
  // is not heard within the connect timeout, as from a host that is gone.
  for (final delay in [
    Duration.zero,
    const Duration(seconds: 2),
    const Duration(seconds: 5),
  ]) {
    test('all that wait hear of it when the last connection goes, and new '
        'ones are refused after ${delay.inSeconds} s', () async {
      const connectTimeout = Duration(seconds: 3);
      final full = await _Full.start()
        ..room = 1;
      final db = full.driver(pool: 3, connectTimeout: connectTimeout);
      await db.connect();
      // The server is gone before it answers, on a machine under load too.
      full.work = const Duration(seconds: 5);
      final asked = [
        for (var i = 0; i < 6; i++)
          db
              .select('select n')
              .then<Object?>((_) => null, onError: (Object error) => error),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 50));
      full.room = 0;
      await full.server.stop();
      refuseAfter(delay);
      final watch = Stopwatch()..start();
      final errors = await Future.wait(asked);
      // The first was sent already. No other hears that the pool was too small.
      expect(errors.first, isA<Exception>());
      expect(errors.skip(1), everyElement(isA<DatabaseUnreachableException>()));
      // A place is waited for that long at most, and then a connection.
      expect(watch.elapsed, lessThan(connectTimeout * 2));
    });
  }

  for (final sharedReads in [0, 8]) {
    test('who waits gets a connection once the server has room, though nobody '
        'else asks, sharing $sharedReads', () async {
      final full = await _Full.start()
        ..room = 1
        ..work = Duration.zero;
      final db = full.driver(sharedReads: sharedReads);
      await db.connect();
      full.work = const Duration(milliseconds: 2500);
      final first = db.transaction((tx) => tx.select('select n'));
      final watch = Stopwatch()..start();
      final second = db.transaction((tx) async => watch.elapsedMilliseconds);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(full.refused, 1);
      full
        ..room = 2
        ..work = Duration.zero;
      expect(await second, inInclusiveRange(900, 2200));
      await first;
    });
  }
}
