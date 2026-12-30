import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_alarm.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_pool.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// Whoever waits for a connection is told in time.
void main() {
  PgSettings settings(
    int port, {
    Duration connectTimeout = const Duration(seconds: 1),
    int connections = 1,
  }) => PgSettings(
    endpoint: pg.Endpoint(
      host: '127.0.0.1',
      port: port,
      database: 'd',
      username: 'u',
    ),
    sslMode: pg.SslMode.disable,
    securityContext: null,
    connectTimeout: connectTimeout,
    queryTimeout: const Duration(seconds: 5),
    applicationName: 'test',
    maxConnections: connections,
    onOpen: (_) async {},
  );

  test('a connection that opens for one that waited takes no longer than the '
      'connect timeout, and is for the next then', () async {
    const limit = Duration(seconds: 3);
    final server = FakeTransactions();
    final gate = Completer<void>();
    var logins = 0;
    final fake = await FakePostgres.start(
      onBatch: (session, last) async {
        if (last != '') {
          return server.answer(session, last);
        }
        if (++logins == 2) {
          await gate.future;
        }
        session.send(Reply.trusted);
      },
    );
    addTearDown(fake.stop);
    final pool = PgWirePool(
      settings(fake.port, connectTimeout: limit),
      (_, _) {},
    );
    addTearDown(() => pool.close(force: true));

    final first = await pool.acquire();
    final watch = Stopwatch()..start();
    final waits = expectLater(
      pool.acquire().whenComplete(watch.stop),
      throwsA(isA<TimeoutException>()),
    );
    // The connection that opens from now on has the whole time for itself, so
    // it still has as much of it when the first gives up as this waits: the
    // room of all that is below.
    await Future<void>.delayed(limit ~/ 2);
    first.isSpent = true;
    await pool.giveBack(first, pgNow(), null);
    await waits;
    expect(
      watch.elapsed,
      allOf(greaterThan(limit * 0.9), lessThan(limit * 1.4)),
    );
    final next = pool.acquire();
    gate.complete();

    // It was no fault of the connection: it opens for whoever waits.
    final got = await next;
    expect(got.isOpen, isTrue);
    expect(logins, 2);
    pool.giveBack(got, pgNow(), null)?.ignore();
    expect(identical(await pool.acquire(), got), isTrue);
  });

  for (final client in PostgresClient.values) {
    test(
      'two that connect at once share one attempt (client ${client.name})',
      () async {
        final fake = await FakePostgres.start(
          onBatch: (session, last) => session.send(
            last == ''
                ? Reply.trusted
                : last == 'Q'
                ? [...Reply.done('SET'), ...Reply.ready()]
                : Reply.result(
                    const {'c': 23},
                    [
                      [Reply.int32(1)],
                    ],
                  ),
          ),
        );
        addTearDown(fake.stop);
        final driver = PostgresDriver(
          host: '127.0.0.1',
          port: fake.port,
          database: 'd',
          username: 'u',
          client: client,
        );
        addTearDown(driver.close);
        await Future.wait([driver.connect(), driver.connect()]);
        expect(driver.isConnected, isTrue);
        expect(fake.sessions, 1);
        // One closed while it connects does not keep the next from connecting.
        await driver.close();
        final closed = expectLater(driver.connect(), throwsStateError);
        await driver.close();
        final again = driver.connect();
        await closed;
        await again;
        expect(driver.isConnected, isTrue);
      },
    );
  }

  test('two that connect at once in vain are both told so, each in the error '
      'zone of its request', () async {
    final fake = await FakePostgres.start(onBatch: (_, _) {});
    await fake.stop();
    final driver = PostgresDriver(
      host: '127.0.0.1',
      port: fake.port,
      database: 'd',
      username: 'u',
    );
    Future<Object?> connect() {
      final told = Completer<Object?>();
      runZonedGuarded(
        () => driver.connect().then(told.complete, onError: told.complete),
        (error, _) => told.complete('uncaught: $error'),
      );
      return told.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => 'never told',
      );
    }

    expect(
      await Future.wait([connect(), connect()]),
      everyElement(isA<Exception>()),
    );
  });
}
