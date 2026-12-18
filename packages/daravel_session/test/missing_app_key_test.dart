import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// Adds [handler] to the application's logger once it is booted.
final class _Spy extends ServiceProvider {
  _Spy(this.handler);
  final MemoryHandler handler;
  @override
  void boot(Container container) =>
      container.make<Logger>().addHandler(handler);
}

/// Without APP_KEY a web route answers 500, and the error says that
/// cookie encryption of the web group needed the key, on which route.
void main() {
  test('cookie encryption without APP_KEY names itself and the '
      'route', () async {
    final base = Directory.systemTemp.createTempSync('missing_app_key');
    addTearDown(() => base.deleteSync(recursive: true));
    final spy = MemoryHandler();
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': '',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
          'LOG_CHANNEL': 'null',
        })
        .withSession()
        .withProviders([_Spy(spy)])
        .withRouting(web: (r) => r.get('/reset/{token}', (_) => {'ok': true}))
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final response = await app.handle(
      Request.fake(method: 'GET', path: '/reset/secret-token?key=secret'),
    );
    expect(response.status, 500);
    // The exception itself says it, not only the request log around it.
    final error = [
      for (final record in spy.records)
        if (record.error case final ConfigException error) error.message,
    ].single;
    expect(error, contains('EncryptCookiesMiddleware'));
    expect(error, contains("'web' middleware group"));
    // The route's pattern: the token in the path stays out of logs.
    expect(error, contains('GET /reset/{token}'));
    expect(error, isNot(contains('secret')));
    expect(error, contains('dartisan key:generate'));
  });
}
