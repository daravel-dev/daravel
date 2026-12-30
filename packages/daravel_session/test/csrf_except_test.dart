import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// `ExcludesPaths::inExceptArray`: the patterns of `$request->is()` and
/// `$request->fullUrlIs()`.
void main() {
  Future<int> post(String path, String pattern) async {
    final base = Directory.systemTemp.createTempSync('daravel_except');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withLogLevel(LogLevel.critical)
        .withSession(csrfExcept: [pattern])
        .withRouting(
          web: (router) =>
              router.post('/{any}', (_) => 'ok').where('any', '.*'),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return (await TestClient(app).post(path)).status;
  }

  for (final (path, pattern) in const [
    ('/webhooks/pay', 'webhooks/*'),
    ('/webhooks/pay', '/webhooks/pay/'),
    ('/shops/7/webhook', 'shops/*/webhook'),
    ('/shops/7/webhook', '*/webhook'),
    ('/webhooks/pay', 'http://localhost/webhooks/*'),
    // fullUrlIs() has the query in it.
    ('/webhooks/pay?id=7', 'http://localhost/webhooks/*'),
    ('/webhooks/pay?id=7', 'webhooks/pay'),
    ('/webhooks/pay', '*://localhost/webhooks/*'),
    ('/webhooks/pay', 'http*://localhost/webhooks/*'),
    ('/proxy/https://shop.test/x', '*/https://shop.test/x'),
  ]) {
    test('$pattern exempts $path', () async {
      expect(await post(path, pattern), 200);
    });
  }

  for (final (path, pattern) in const [
    ('/shops/7/webhook/9', 'shops/*/webhook'),
    ('/webhooks', 'webhooks/*'),
    ('/webhooksXpay', 'webhooks.pay'),
    ('/webhooks/pay', 'https://localhost/webhooks/*'),
    ('/other', 'http://localhost/webhooks/*'),
    // A path is not looked for in the rest of the URL: anybody can write that.
    ('/account?next=webhook', '*webhook'),
    ('/account?next=/webhook', '*/webhook'),
    ('/account', '*localhost/account'),
    // Of the URL only when it begins with a scheme.
    ('/account?next=/proxy/https://shop.test/x', '*/proxy/https://shop.test/x'),
    ('/account?next=https://shop.test/x', '/https://shop.test/x'),
    // And its scheme is the one of the request.
    ('/account?next=https://shop.test/x', '*://shop.test/x'),
    ('/account?next=http://shop.test/x', 'http*://shop.test/x'),
    // A scheme alone is of no path, and no error.
    ('/account', 'https://'),
    ('/account', '*://'),
  ]) {
    test('$pattern does not exempt $path', () async {
      expect(await post(path, pattern), 419);
    });
  }
}
