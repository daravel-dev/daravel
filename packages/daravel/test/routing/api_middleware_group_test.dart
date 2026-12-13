import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// Records its [tag] in [calls] each time it runs.
final class Counted implements Middleware {
  const Counted(this.tag, this.calls);
  final String tag;
  final List<String> calls;
  @override
  Future<Response> handle(Request request, Next next) {
    calls.add(tag);
    return next(request);
  }
}

/// Registers the `api` group when it boots, as a package's provider may.
final class ApiGroupProvider extends ServiceProvider {
  ApiGroupProvider();
  @override
  void boot(Container container) =>
      container.make<Application>().middleware.group('api', const ['other']);
}

/// Registers the `api` group in `register`, before any provider boots.
final class ApiGroupRegisterProvider extends ServiceProvider {
  ApiGroupRegisterProvider();
  @override
  void register(Container container) =>
      container.make<Application>().middleware.group('api', const ['b']);
}

/// Mounts a route from its `boot`, as the dashboards (Pulse, Horizon, the
/// log viewer) do.
final class DashboardProvider extends ServiceProvider {
  DashboardProvider();
  @override
  void boot(Container container) =>
      container.make<Router>().get('/dashboard', (_) => 'd');
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  final calls = <String>[];

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_api_group');
    calls.clear();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// Boots an application with [routing] and, unless [apiGroup] is false,
  /// an `api` group of `a` and `b`; with [webGroup], a `web` group of
  /// `w`. `other` is an alias too.
  Future<void> boot(
    ApplicationBuilder Function(ApplicationBuilder builder) routing, {
    bool apiGroup = true,
    bool webGroup = false,
  }) async {
    final builder = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'METRICS_ENABLED': 'true',
          'API_DOCS': 'true',
        })
        .withLogLevel(LogLevel.critical)
        .withMiddleware((middleware) {
          middleware
            ..alias('a', Counted('a', calls))
            ..alias('b', Counted('b', calls))
            ..alias('w', Counted('w', calls))
            ..alias('other', Counted('other', calls));
          if (apiGroup) {
            middleware.group('api', const <Object>['a', 'b']);
          }
          if (webGroup) {
            middleware.group('web', const <Object>['w']);
          }
        });
    app = routing(builder).create();
    await app.boot();
    client = TestClient(app);
  }

  Future<List<String>> run(String uri, {String method = 'GET'}) async {
    calls.clear();
    final response = method == 'GET'
        ? await client.get(uri)
        : await client.post(uri);
    response.assertOk();
    return List.of(calls);
  }

  RouteEntry route(String path) =>
      app.router.routes.singleWhere((route) => route.path == path);

  group('withRouting(api:)', () {
    test('mounts the api routes in the api group when one is '
        'registered', () async {
      await boot((b) => b.withRouting(api: (r) => r.get('/x', (_) => 'x')));
      expect(await run('/api/x'), ['a', 'b']);
      expect(route('/api/x').activeMiddlewareEntries, ['api']);
    });

    test('keeps the api prefix', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          apiPrefix: '/v1',
        ),
      );
      expect(await run('/v1/x'), ['a', 'b']);
      expect((await client.get('/api/x')).status, 404);
    });

    test('web and api routes each run their own group only', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          web: (r) => r.get('/w', (_) => 'w'),
        ),
        webGroup: true,
      );
      expect(await run('/api/x'), ['a', 'b']);
      expect(await run('/w'), ['w']);
      expect(route('/api/x').activeMiddlewareEntries, ['api']);
      expect(route('/w').activeMiddlewareEntries, ['web']);
    });

    test('leaves health, metrics, the API reference, then and dashboard '
        'routes out of it', () async {
      await boot(
        (b) => b
            .withProviders([DashboardProvider()])
            .withRouting(
              api: (r) => r.get('/x', (_) => 'x'),
              then: [(r) => r.get('/then', (_) => 't')],
            ),
      );
      expect(await run('/api/x'), ['a', 'b']);
      expect(await run('/up'), isEmpty);
      expect(await run('/up/ready'), isEmpty);
      expect(await run('/metrics'), isEmpty);
      expect(await run('/docs/api.json'), isEmpty);
      expect(await run('/then'), isEmpty);
      expect(await run('/dashboard'), isEmpty);
    });

    test('an api group a provider registers at boot counts', () async {
      await boot(
        (b) => b
            .withProviders([ApiGroupProvider()])
            .withRouting(api: (r) => r.get('/x', (_) => 'x')),
        apiGroup: false,
      );
      expect(await run('/api/x'), ['other']);
    });

    test('an api group a provider registers in register counts', () async {
      await boot(
        (b) => b
            .withProviders([ApiGroupRegisterProvider()])
            .withRouting(api: (r) => r.get('/x', (_) => 'x')),
        apiGroup: false,
      );
      expect(await run('/api/x'), ['b']);
    });

    test('without an api group, mounts them as before', () async {
      await boot(
        (b) => b.withRouting(api: (r) => r.get('/x', (_) => 'x')),
        apiGroup: false,
      );
      expect(await run('/api/x'), isEmpty);
      expect(route('/api/x').activeMiddlewareEntries, isEmpty);
    });

    test('apiMiddleware: const [] mounts them with none', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          apiMiddleware: const [],
        ),
      );
      expect(await run('/api/x'), isEmpty);
      expect(route('/api/x').activeMiddlewareEntries, isEmpty);
    });

    test('apiMiddleware names what they run instead', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          apiMiddleware: const ['other'],
        ),
      );
      expect(await run('/api/x'), ['other']);
    });

    test('apiMiddleware does not reach the web routes, nor webMiddleware '
        'the api routes', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          web: (r) => r.get('/w', (_) => 'w'),
          apiMiddleware: const ['other'],
          webMiddleware: const [],
        ),
        webGroup: true,
      );
      expect(await run('/api/x'), ['other']);
      expect(await run('/w'), isEmpty);
    });

    test('an unregistered entry in apiMiddleware is refused at boot', () {
      expect(
        boot(
          (b) => b.withRouting(
            api: (r) => r.get('/x', (_) => 'x'),
            apiMiddleware: const ['nope'],
          ),
        ),
        throwsA(isA<StateError>()),
      );
      // Nothing booted: give tearDown an application to shut down.
      app = Application.configure(basePath: base.path).create();
    });

    test('routes the application already wraps in api run each of its '
        'middleware once', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.group((r) {
            r.get('/wrapped', (_) => 'w');
            r.post('/posted', (_) => 'p');
          }, middleware: const ['api']),
        ),
      );
      expect(await run('/api/wrapped'), ['a', 'b']);
      expect(await run('/api/posted', method: 'POST'), ['a', 'b']);
      expect(route('/api/wrapped').activeMiddlewareEntries, ['api']);
      expect(route('/api/wrapped').runningMiddlewareEntries, ['a', 'b']);
    });

    test('a member listed again runs once, where the group puts it', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) {
            r.get('/members', (_) => 'm').middleware(const ['b', 'a']);
            r.get('/second', (_) => 's').middleware(const ['b', 'other']);
          },
        ),
      );
      expect(await run('/api/members'), ['a', 'b']);
      expect(await run('/api/second'), ['a', 'b', 'other']);
      expect(route('/api/second').activeMiddlewareEntries, ['api', 'other']);
    });

    test('the api group comes first: a middleware the routes put before '
        'api now runs after it', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'api']),
        ),
      );
      expect(await run('/api/before'), ['a', 'b', 'other']);
    });

    test('apiMiddleware puts it before the group again', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'api']),
          apiMiddleware: const ['other', 'api'],
        ),
      );
      expect(await run('/api/before'), ['other', 'a', 'b']);
    });

    test('withoutMiddleware leaves the group out of one route', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) {
            r.get('/x', (_) => 'x');
            r.get('/bare', (_) => 'b').withoutMiddleware(const ['api']);
          },
        ),
      );
      expect(await run('/api/x'), ['a', 'b']);
      expect(await run('/api/bare'), isEmpty);
    });
  });
}
