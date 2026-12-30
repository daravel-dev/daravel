import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// Whoever waits for a connection is told in time.
void main() {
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
