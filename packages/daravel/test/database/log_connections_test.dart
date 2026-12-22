import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DB_LOG_CONNECTIONS`: a connection that opens and closes is said only on
/// request, so the output of a test, `migrate` or `tinker` is its own.
void main() {
  /// The messages of an application at `LOG_LEVEL=debug` that opened its
  /// connection and was shut down.
  Future<List<String>> logged(Map<String, String> env) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'debug',
          ...env,
        })
        .create();
    await app.boot();
    final logs = await app.run(() async => Log.spy());
    await app.run(() async {
      await DB.select('SELECT 1');
      Log.debug('from the application');
    });
    await app.shutdown();
    return [
      for (final record in logs.matching(LogLevel.debug, '')) record.message,
    ];
  }

  test('opening and closing a connection logs nothing by default, and the '
      "application's own debug lines stay", () async {
    final messages = await logged(const {});
    expect(messages, contains('from the application'));
    expect(messages.where((m) => m.contains('Database connection')), isEmpty);
  });

  test('DB_LOG_CONNECTIONS=true logs both at debug', () async {
    expect(
      (await logged(const {'DB_LOG_CONNECTIONS': 'true'}))
          .where((m) => m.contains('Database connection')),
      [
        'Database connection [sqlite] (sqlite) opened.',
        'Database connection [sqlite] (sqlite) closed.',
      ],
    );
  });

  test('connections added in code keep the setting', () {
    const config = DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {},
      logConnections: true,
    );
    expect(
      config.withConnections(const {
        'reports': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      }).logConnections,
      isTrue,
    );
  });
}
