import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'storm_app.dart';

/// Not part of the release gate (`--tags storm`), which allows no 500.
void main() {
  test('an upstream that hangs, and whose ConnectionException nobody catches, '
      'is a 500 as in Laravel; other pages go on', () async {
    final app = await bootStormApp(await TestRedis.start(), const {
      'CACHE_STORE': 'database',
      'CACHE_LIMITER': 'database',
    });
    final client = TestClient(app, transport: TestTransport.socket);
    final storm = await Storm.hungUpstream(app, 'api.pay.test/*');
    final [uncaught, caught, plain] = await Future.wait([
      client.get('/api/charge-uncaught'),
      client.get('/api/charge'),
      client.get('/api/plain'),
    ]);
    expect(uncaught.status, 500);
    expect(caught.status, 503);
    expect(plain.status, 200);
    expect(storm.hits, 2);
  });
}
