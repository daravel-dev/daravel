import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A server that takes the login and refuses a statement of the opening.
void main() {
  test('a connection whose opening fails is closed', () async {
    final server = await FakeMySql.start();
    addTearDown(server.close);
    var refuses = false;
    server.other = (_, text) => refuses && text.contains('@app')
        ? MySqlReply.error(1193, 'Unknown system variable')
        : null;
    final driver = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 2,
      initCommands: const ['SET @app = 1'],
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    addTearDown(driver.close);

    Future<void> hasOpen(int count) async {
      for (var i = 0; i < 100 && server.open != count; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(server.open, count);
    }

    refuses = true;
    for (var i = 0; i < 3; i++) {
      await expectLater(driver.connect(), throwsA(anything));
    }
    expect(server.connections, 3);
    await hasOpen(0);

    // As one that is opened later, for a pool that works.
    refuses = false;
    await driver.connect();
    refuses = true;
    server.drop();
    for (var i = 0; i < 3; i++) {
      await expectLater(driver.select('SELECT ? AS n', [i]), throwsA(anything));
    }
    expect(server.connections, greaterThan(4));
    await hasOpen(0);
    refuses = false;
    expect((await driver.select('SELECT ? AS n', [7])).single['n'], 7);
  }, timeout: const Timeout(Duration(seconds: 30)));
}
