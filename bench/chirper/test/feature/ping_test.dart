import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;

  setUp(() async {
    app = await bootTestApp(createApp);
  });

  tearDown(() => app.shutdown());

  test('GET /api/v1/ping answers pong', () async {
    (await TestClient(app).get('/api/v1/ping'))
        .assertOk()
        .assertJsonPath('message', 'pong');
  });
}
