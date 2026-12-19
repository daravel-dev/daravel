import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';
import 'package:chirper/app/names.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;

  setUp(() async {
    app = await bootTestApp(createApp);
  });

  tearDown(() => app.shutdown());

  test('GET / renders the welcome page for browsers', () async {
    // The URL from the route's name (lib/app/names.dart, names:sync).
    (await TestClient(app)
            .get(Routes.welcome(), headers: {'accept': 'text/html'}))
        .assertOk()
        .assertHeader('content-type', 'text/html; charset=utf-8')
        .assertSee('compiled to native Dart');
  });

  test('GET / answers JSON clients with a status document', () async {
    (await TestClient(app).get('/'))
        .assertOk()
        .assertJsonPath('daravel', daravelVersion);
  });
}
