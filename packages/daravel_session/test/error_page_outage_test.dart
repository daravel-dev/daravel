import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The error page of an application while the store of its sessions is gone.
/// Most layouts show a flash message, so they read the session.
void main() {
  Future<TestClient> boot(void Function(ExceptionHandler e) exceptions) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withCacheStore('gone', (_) => _GoneStore())
        .withEnv({
          'APP_ENV': 'testing',
          'AUTH_GUARD': 'web',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'cache',
          'SESSION_STORE': 'gone',
        })
        .withLogLevel(LogLevel.emergency)
        .withSession()
        .withExceptions(exceptions)
        .withRouting(
          web: (router) => router
            ..get('/account', (request) => request.session.get<String>('name'))
            ..get('/post', (_) => throw const NotFoundHttpException())
            ..get('/cache', (_) => Cache.store('gone').put('k', 1))
            ..get(
              '/database',
              (_) => throw DatabaseUnreachableException(
                'main',
                const SocketException('Connection refused'),
              ),
            )
            ..get(
              '/orders',
              (_) => DB.transaction<String>(() async {
                await DB.select('SELECT 1');
                // The rows are saved when this runs.
                await DB.afterCommit(
                  () => throw DatabaseUnreachableException(
                    'main',
                    const SocketException('Connection refused'),
                  ),
                );
                return 'done';
              }),
            )
            ..get('/busy', (_) => abort(503))
            ..get(
              '/commit',
              (_) => throw const ServiceUnavailableHttpException(
                'Service Unavailable',
                _LostCommit(),
              ),
            )
            ..get('/bug', (_) => throw const FormatException('the bug')),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return TestClient(app);
  }

  const browser = {'accept': 'text/html'};

  test('one that reads the session leaves the status and Retry-After of the '
      'error', () async {
    final client = await boot(
      (e) => e.render<HttpException>(
        (error, request) => Response.html(
          '${request.session.get<String>('notice')}',
          status: error.status,
        ),
      ),
    );
    final lost = await client.get('/account', headers: browser);
    expect(lost.status, 503);
    expect(lost.headers['retry-after'], anyOf('1', '2', '3'));
    expect(lost.headers['content-type'], startsWith('text/html'));
    final json = await client.get('/account');
    expect(json.status, 503);
    expect(jsonDecode(json.body), {'message': 'Service Unavailable'});
    final missing = await client.get('/post', headers: browser);
    expect(missing.status, 404);
  });

  test(
    "the guide's page is shown, with the Retry-After of the error",
    () async {
      final client = await boot(_exceptions);
      for (final path in ['/account', '/cache', '/database']) {
        final lost = await client.get(path, headers: browser);
        expect((lost.status, lost.body), (503, '<h1>503</h1>'), reason: path);
        expect(lost.headers['retry-after'], anyOf('1', '2', '3'));
        final json = await client.get(
          path,
          headers: {'accept': 'application/json'},
        );
        expect(json.status, 503);
        expect(jsonDecode(json.body), {'message': 'Service Unavailable'});
      }
      final missing = await client.get('/post', headers: browser);
      expect((missing.status, missing.body), (404, '<h1>404</h1>'));
      expect(missing.headers['retry-after'], isNull);
      final bug = await client.get('/bug', headers: browser);
      expect((bug.status, bug.body), (500, '<h1>500</h1>'));
      final busy = await client.get('/busy', headers: browser);
      expect((busy.status, busy.body), (503, '<h1>503</h1>'));
    },
  );

  test("the guide's page does not ask for the request again when something "
      'is saved, or may be', () async {
    final client = await boot(_exceptions);
    for (final path in ['/orders', '/commit']) {
      final answer = await client.get(path, headers: browser);
      expect((answer.status, answer.body), (500, '<h1>500</h1>'), reason: path);
      expect(answer.headers['retry-after'], isNull, reason: path);
    }
  });
}

String _errorPage(int status, String? notice) =>
    '<h1>$status</h1>${notice ?? ''}';

void _exceptions(ExceptionHandler e) {
  const errorPage = _errorPage;
  // #region error-page
  // In withExceptions((e) { ... }) of bootstrap/app.dart
  e.render<Object>((error, request) {
    // JSON for a client of the API, back to the form, or to the login page.
    if (request.expectsJson ||
        error is ValidationException ||
        error is AuthenticationException) {
      return null;
    }
    // 503 with Retry-After for what is busy or gone, but not when something
    // is saved already.
    final (:status, :headers) = e.statusOf(error, request);
    // The store of the sessions may be what is down.
    final session = request.sessionOrNull;
    final notice = session == null || session.isUnavailable
        ? null
        : session.get<String>('notice');
    return Response.html(
      errorPage(status, notice),
      status: status,
      headers: headers,
    );
  });
  // #endregion error-page
}

final class _LostCommit implements UnknownCommitException {
  const _LostCommit();

  @override
  Object get cause => const SocketException('Connection reset');
}

final class _Gone implements CacheUnreachableException {
  const _Gone();

  @override
  String toString() => 'no server at cache.test';
}

final class _GoneStore implements CacheStore {
  @override
  StateScope get scope => StateScope.cluster;

  @override
  Object? noSuchMethod(Invocation invocation) => throw const _Gone();
}
