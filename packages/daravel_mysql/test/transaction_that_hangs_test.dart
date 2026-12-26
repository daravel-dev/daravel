import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that stops answering without closing the connection.
void main() {
  for (final mode in StatementTimeoutMode.values) {
    test('a transaction whose statement is never answered ends, and gives its '
        'place back (timeouts of the ${mode.name})', () async {
      final server = await FakeMySql.start();
      final driver = MySqlDriver(
        host: '127.0.0.1',
        port: server.port,
        database: 'd',
        username: 'u',
        password: 'p',
        maxConnections: 1,
        queryTimeout: const Duration(seconds: 1),
        statementTimeoutMode: mode,
      );
      addTearDown(() async {
        await server.close();
        await driver.close();
      });
      server.other = (_, text) =>
          text.contains('VERSION()') ? MySqlReply.texts({'v': '8.4.0'}) : null;
      await driver.connect();
      server.before = (value) async {
        if (value == 1) await Completer<void>().future;
      };

      final since = Stopwatch()..start();
      await expectLater(
        driver.transaction(
          // As `DB.transaction(timeout:)` gives its body up.
          (tx) => tx
              .select('SELECT ? AS n', [1])
              .timeout(const Duration(milliseconds: 500)),
        ),
        throwsA(isA<TimeoutException>()),
      ).timeout(const Duration(seconds: 12));
      expect(since.elapsed, lessThan(const Duration(seconds: 10)));
      expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
    }, timeout: const Timeout(Duration(seconds: 25)));
  }
}
