@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// `ON DUPLICATE KEY UPDATE` answers to every unique index of the table, not
/// only to the id, and an UPDATE counts the rows it changed.
void main() {
  if (_url == null) {
    test(
      'session rows (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  late Application app;
  final handler = DatabaseSessionHandler(
    table: 'session_rows',
    lifetime: const Duration(hours: 1),
  );
  final request = Request.fake(headers: {'user-agent': 'one'});

  setUp(() async {
    final uri = Uri.parse(_url!);
    final user = uri.userInfo.split(':');
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'mysql',
          'DB_HOST': uri.host,
          'DB_PORT': '${uri.port}',
          'DB_DATABASE': uri.pathSegments.first,
          'DB_USERNAME': Uri.decodeComponent(user.first),
          'DB_PASSWORD': user.length > 1 ? Uri.decodeComponent(user[1]) : '',
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    await app.run(() async {
      await DB.statement('DROP TABLE IF EXISTS session_rows');
      await DB.statement(
        'CREATE TABLE session_rows (id VARCHAR(255) PRIMARY KEY, '
        'user_id BIGINT NULL, ip_address VARCHAR(45) NULL, '
        'user_agent VARCHAR(191) NULL, payload LONGTEXT NOT NULL, '
        'last_activity INT NOT NULL)',
      );
    });
  });
  tearDown(() async {
    await app.run(() => DB.statement('DROP TABLE IF EXISTS session_rows'));
    await app.shutdown();
  });

  test(
    'a write never touches the row of another id',
    () => app.run(() async {
      await DB.statement(
        'CREATE UNIQUE INDEX one_each ON session_rows (user_agent)',
      );
      await handler.write('a', 'first', request: request);
      await handler.write('b', 'second', request: request);
      expect(await handler.read('a'), 'first');
      expect(await handler.read('b'), isNull);
    }),
  );

  test(
    'writes of one id at once make one row',
    () => app.run(() async {
      await Future.wait([
        for (var i = 0; i < 8; i++)
          handler.write('a', 'same', request: request),
      ]);
      expect(await DB.table('session_rows').count(), 1);
      await handler.write('a', 'later', request: request);
      expect(await handler.read('a'), 'later');
    }),
  );

  test('replace knows an unchanged row from one that is gone', () async {
    Clock.fake(DateTime.utc(2026, 12, 1, 8));
    addTearDown(Clock.restore);
    await app.run(() async {
      await handler.write('a', 'same', request: request);
      expect(await handler.replace('a', 'same', request: request), isTrue);
      expect(await handler.replace('b', 'same', request: request), isFalse);
      expect(await DB.table('session_rows').count(), 1);
    });
  });
}
