import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:daravel_starter/app/names.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = await bootTestApp(createApp, env: {'APP_NAME': 'Starter'});
    client = TestClient(app);
  });

  tearDown(() => app.shutdown());

  test('GET /up reports the application is healthy', () async {
    (await client.get('/up'))
        .assertOk()
        .assertJsonPath('status', 'ok')
        .assertJsonPath('app', 'Starter')
        .assertHeader('x-request-id');
  });

  test('GET /api/ping pongs with request metadata', () async {
    // The URL from the route's name: lib/app/names.dart, by names:sync.
    final response = (await client.get(Routes.ping()))
        .assertOk()
        .assertHeader('content-type', 'application/json')
        .assertJson(<String, Object?>{'message': 'pong', 'app': 'Starter'});
    expect(response.jsonMap['request_id'], response.headers['x-request-id']);
    expect(response.jsonMap['timestamp'], isA<String>());
  });

  test('unknown routes render JSON 404', () async {
    (await client.get('/api/nope')).assertNotFound().assertJson(
      <String, Object?>{'message': 'The route api/nope could not be found.'},
    );
  });

  test('unsupported methods render 405 with Allow', () async {
    (await client.post(
      '/api/ping',
      json: <String, Object?>{},
    )).assertMethodNotAllowed().assertHeader('allow', 'GET, HEAD');
  });

  test('GET / renders the welcome landing page', () async {
    (await client.get('/', headers: <String, String>{'accept': 'text/html'}))
        .assertOk()
        .assertHeader('content-type', 'text/html; charset=utf-8')
        .assertSee('<title>Starter</title>')
        .assertSee('compiled to native Dart')
        .assertSee('dartisan migrate --seed')
        .assertSee('dartisan make:model Post --all')
        .assertSee('href="https://daravel.dev"')
        .assertSee('href="https://mcp.daravel.dev"')
        .assertSee('Give your coding agent the Daravel docs')
        .assertSee(
          '<span>claude mcp add</span> <span>--scope user</span> '
          '<span>--transport http</span> <span>daravel-docs</span> '
          '<span>https://mcp.daravel.dev/mcp</span>',
        )
        .assertSee('dartisan mcp:serve')
        .assertSee('Running on Daravel $daravelVersion')
        .assertSee(daravelLogoDataUri);
  });

  test('GET / answers JSON clients with a status document', () async {
    (await client.get('/'))
        .assertOk()
        .assertJsonPath('app', 'Starter')
        .assertJsonPath('daravel', daravelVersion);
  });

  test('route parameters are typed', () async {
    (await client.get('/api/users/not-a-number')).assertNotFound();
  });
}
