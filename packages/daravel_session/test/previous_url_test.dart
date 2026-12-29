import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `StartSession::storeCurrentUrl`: the page `back()` goes to when the
/// browser sends no `Referer`.
void main() {
  late TestClient client;

  setUp(() async {
    final base = Directory.systemTemp.createTempSync('daravel_previous');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.critical)
        .withSession(csrfExcept: const ['*'])
        .withRouting(
          web: (router) => router
            ..get('/search', (_) => 'page')
            ..get('/other', (_) => 'page')
            ..post('/items', (request) async {
              await request.validate({'title': 'required'});
              return 'saved';
            }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = TestClient(app);
  });

  /// The answer to an invalid form without a `Referer`, sent after [path] was
  /// asked for, and before it `/search`.
  Future<String?> backAfter(
    String path, {
    Map<String, String> headers = const {},
  }) async {
    final first = await client.get('/search');
    final session = first.headers
        .all('set-cookie')
        .firstWhere((line) => line.startsWith('daravel_session='));
    final cookie = {'cookie': session.split(';').first};
    await client.get(path, headers: {...cookie, ...headers});
    final answer = await client.post(
      '/items',
      headers: {...cookie, 'accept': 'text/html'},
    );
    expect(answer.status, 302);
    return answer.headers['location'];
  }

  test('holds the query of the page', () async {
    expect(
      await backAfter('/other?q=red+shoes&page=2'),
      'http://localhost/other?q=red+shoes&page=2',
    );
  });

  for (final (name, value) in const [
    ('purpose', 'prefetch'),
    ('purpose', 'Prefetch'),
    ('sec-purpose', 'prefetch'),
    ('sec-purpose', 'prefetch;prerender'),
    ('x-moz', 'prefetch'),
  ]) {
    test('is not that of a page fetched ahead ($name: $value)', () async {
      expect(
        await backAfter('/other', headers: {name: value}),
        'http://localhost/search',
      );
    });
  }
}
