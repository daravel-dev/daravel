import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The session is saved when the route has run. A database that is gone by
/// then is no reason to have the client send a `POST` again: what the route
/// wrote is there.
void main() {
  late TestClient client;
  var runs = 0;

  setUp(() async {
    runs = 0;
    final base = Directory.systemTemp.createTempSync('daravel_session_db');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'gone',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession(csrfExcept: const ['*'])
        .withRouting(
          web: (router) => router
            ..get('/orders', (_) => '${++runs}')
            ..post('/orders', (_) => '${++runs}'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.container.make<SessionManager>().extend('gone', (_) => _Gone());
    client = TestClient(app);
  });

  test('a POST whose session cannot be saved is a 500 without '
      'Retry-After', () async {
    final answer = await client.post('/orders');
    expect(runs, 1);
    expect(answer.status, 500);
    expect(answer.headers['retry-after'], isNull);
  });

  test('a GET is a 503: to send it again does no harm', () async {
    final answer = await client.get('/orders');
    expect(runs, 1);
    expect(answer.status, 503);
    expect(answer.headers['retry-after'], isNotNull);
  });
}

/// The `database` driver whose server goes away while the route runs.
final class _Gone implements SessionHandler {
  @override
  Future<String?> read(String id) async => null;

  @override
  Future<void> write(String id, String payload, {Request? request}) =>
      throw DatabaseUnreachableException(
        'main',
        const SocketException('Connection refused'),
        sql: 'update sessions set payload = ?',
      );

  @override
  Future<void> destroy(String id) async {}

  @override
  Future<void> gc(Duration lifetime) async {}
}
