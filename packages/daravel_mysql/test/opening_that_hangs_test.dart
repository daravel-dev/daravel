import 'dart:async';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that takes the login and then says nothing more.
void main() {
  late FakeMySql server;
  late MySqlDriver driver;

  Future<void> open({Duration? queryTimeout, int pool = 1}) async {
    driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: pool,
      connectTimeout: const Duration(seconds: 1),
      queryTimeout: queryTimeout ?? const Duration(seconds: 20),
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    await driver.connect();
  }

  setUp(() async => server = await FakeMySql.start());
  tearDown(() async {
    await driver.close();
    await server.close();
  });

  test('an opening that stops after the login gives its place back', () async {
    await open();
    var hangs = true;
    final wasConnected = server.connections;
    server.other = (_, text) =>
        hangs && text.contains('CONNECTION_ID') ? [] : null;
    server.drop();
    await expectLater(driver.select('SELECT ? AS n', [1]), throwsA(anything));
    await expectLater(driver.select('SELECT ? AS n', [2]), throwsA(anything));
    expect(server.connections, greaterThan(wasConnected));
    hangs = false;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect((await driver.select('SELECT ? AS n', [3])).single['n'], 3);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a session time that is never told gives its place back', () async {
    var asked = 0;
    server.other = (_, text) =>
        text.contains('session_offset') && asked++ == 0 ? [] : null;
    await open();
    expect(asked, 1);
    expect(
      (await driver
              .select('SELECT ? AS n', [1])
              .timeout(const Duration(seconds: 5)))
          .single['n'],
      1,
    );
  }, timeout: const Timeout(Duration(seconds: 20)));
}
