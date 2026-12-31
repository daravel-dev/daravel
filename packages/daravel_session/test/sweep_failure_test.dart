import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// 2 requests in 100 sweep the expired sessions once their route has run. A
/// sweep that fails (a deadlock, a lock that takes too long) is none of the
/// visitor's business: the next one takes the rows.
void main() {
  for (final (name, error) in [
    (
      'a deadlock',
      QueryException(
        'main',
        'delete',
        const [],
        const FormatException('40P01'),
      ),
    ),
    (
      'a store that is gone',
      const ServiceUnavailableHttpException('Service Unavailable'),
    ),
  ]) {
    test('a sweep that ends with $name does not fail the request, and its '
        'session is saved', () async {
      final base = Directory.systemTemp.createTempSync('daravel_sweep');
      addTearDown(() => base.deleteSync(recursive: true));
      final handler = _FailingSweep(error);
      final app = Application.configure(basePath: base.path)
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'failing',
          })
          .withLogLevel(LogLevel.emergency)
          .withSession()
          .withRouting(
            webMiddleware: const [],
            web: (router) => router.group(
              (r) => r.post('/orders', (request) {
                request.session.put('order', 7);
                return 'saved';
              }),
              middleware: [StartSessionMiddleware(lottery: _AlwaysWin())],
            ),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      app.container.make<SessionManager>().extend('failing', (_) => handler);

      final answer = await TestClient(app).post('/orders');
      expect(handler.sweeps, 1);
      expect(answer.status, 200);
      expect(handler.stored, contains('s:5:"order";i:7;'));
    });
  }
}

final class _FailingSweep implements SessionHandler {
  _FailingSweep(this.error);

  final Exception error;
  int sweeps = 0;
  String? stored;

  @override
  Future<String?> read(String id) async => null;

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      stored = payload;

  @override
  Future<void> destroy(String id) async {}

  @override
  Future<void> gc(Duration lifetime) async {
    sweeps++;
    throw error;
  }
}

final class _AlwaysWin implements Random {
  @override
  int nextInt(int max) => 0;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0;
}
