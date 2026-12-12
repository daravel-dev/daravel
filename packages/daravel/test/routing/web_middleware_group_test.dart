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

/// Registers the `web` group when it boots, as a package's provider may.
final class WebGroupProvider extends ServiceProvider {
  WebGroupProvider();
  @override
  void boot(Container container) =>
      container.make<Application>().middleware.group('web', const ['other']);
}

/// Counts its `terminate` calls in [calls].
final class Terminated implements TerminableMiddleware {
  const Terminated(this.calls);
  final List<String> calls;
  @override
  Future<Response> handle(Request request, Next next) => next(request);
  @override
  void terminate(Request request, Response response) => calls.add('end');
}

void main() {
  late Directory base;
  late Application app;
  late TestClient client;
  final calls = <String>[];

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_web_group');
    calls.clear();
  });

  tearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  /// Boots an application with [routing] and, unless [webGroup] is false,
  /// a `web` group of `a` and `b`; `other` and `p:<n>` are aliases too.
  Future<void> boot(
    ApplicationBuilder Function(ApplicationBuilder builder) routing, {
    bool webGroup = true,
  }) async {
    final builder = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withMiddleware((middleware) {
          middleware
            ..alias('a', Counted('a', calls))
            ..alias('b', Counted('b', calls))
            ..alias('other', Counted('other', calls))
            // A new instance per resolution, like `throttle`.
            ..aliasFactory(
              'p',
              (params) => Counted('p:${params.join()}', calls),
            );
          if (webGroup) {
            middleware.group('web', const <Object>['a', 'b']);
          }
        });
    app = routing(builder).create();
    await app.boot();
    client = TestClient(app);
  }

  Future<List<String>> run(String uri) async {
    calls.clear();
    (await client.get(uri)).assertOk();
    return List.of(calls);
  }

  RouteEntry route(String path) =>
      app.router.routes.singleWhere((route) => route.path == path);

  group('withRouting(web:)', () {
    test('mounts the web routes in the web group when one is '
        'registered', () async {
      await boot((b) => b.withRouting(web: (r) => r.get('/w', (_) => 'w')));
      expect(await run('/w'), ['a', 'b']);
      expect(route('/w').activeMiddlewareEntries, ['web']);
    });

    test('leaves api, health and then routes out of it', () async {
      await boot(
        (b) => b.withRouting(
          api: (r) => r.get('/x', (_) => 'x'),
          web: (r) => r.get('/w', (_) => 'w'),
          then: [(r) => r.get('/then', (_) => 't')],
        ),
      );
      expect(await run('/api/x'), isEmpty);
      expect(await run('/then'), isEmpty);
      expect(await run('/up'), isEmpty);
      expect(await run('/w'), ['a', 'b']);
    });

    test('a web group a provider registers at boot counts', () async {
      await boot(
        (b) => b
            .withProviders([WebGroupProvider()])
            .withRouting(web: (r) => r.get('/w', (_) => 'w')),
        webGroup: false,
      );
      expect(await run('/w'), ['other']);
    });

    test('without a web group, mounts them as before', () async {
      await boot(
        (b) => b.withRouting(web: (r) => r.get('/w', (_) => 'w')),
        webGroup: false,
      );
      expect(await run('/w'), isEmpty);
      expect(route('/w').activeMiddlewareEntries, isEmpty);
    });

    test('webMiddleware: const [] mounts them with none', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w'),
          webMiddleware: const [],
        ),
      );
      expect(await run('/w'), isEmpty);
    });

    test('webMiddleware names what they run instead', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w'),
          webMiddleware: const ['other'],
        ),
      );
      expect(await run('/w'), ['other']);
    });

    test('an unregistered entry in webMiddleware is refused at boot', () {
      expect(
        boot(
          (b) => b.withRouting(
            web: (r) => r.get('/w', (_) => 'w'),
            webMiddleware: const ['nope'],
          ),
        ),
        throwsA(isA<StateError>()),
      );
      // Nothing booted: give tearDown an application to shut down.
      app = Application.configure(basePath: base.path).create();
    });

    test('routes the application already wraps in web run each of its '
        'middleware once', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/wrapped', (_) => 'w');
            r.post('/posted', (_) => 'p');
          }, middleware: const ['web']),
        ),
      );
      expect(await run('/wrapped'), ['a', 'b']);
      calls.clear();
      (await client.post('/posted')).assertOk();
      expect(calls, ['a', 'b']);
      expect(route('/wrapped').activeMiddlewareEntries, ['web']);
      expect(route('/wrapped').runningMiddlewareEntries, ['a', 'b']);
    });

    test('a member listed again runs once, where the group puts it', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) {
            r.get('/members', (_) => 'm').middleware(const ['a', 'b']);
            r.get('/second', (_) => 's').middleware(const ['b', 'other']);
          },
        ),
      );
      expect(await run('/members'), ['a', 'b']);
      expect(await run('/second'), ['a', 'b', 'other']);
      expect(route('/second').activeMiddlewareEntries, ['web', 'other']);
    });
  });

  group('a route runs each middleware once', () {
    test('the web group comes first: a middleware the routes put before '
        'web now runs after it', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'web']),
        ),
      );
      expect(await run('/before'), ['a', 'b', 'other']);
      expect(route('/before').activeMiddlewareEntries, ['web', 'other']);
    });

    test('webMiddleware puts it before the group again', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/before', (_) => 'b');
          }, middleware: const ['other', 'web']),
          webMiddleware: const ['other', 'web'],
        ),
      );
      expect(await run('/before'), ['other', 'a', 'b']);
    });

    test('a terminable middleware named twice is terminated once', () async {
      final terminable = Terminated(calls);
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/t', (_) => 't').middleware([terminable]);
          }, middleware: [terminable]),
          webMiddleware: const [],
        ),
      );
      final request = Request.fake(method: 'GET', path: '/t');
      final response = await app.handle(request);
      calls.clear();
      // What the server calls once the response is sent.
      await app.kernel.terminate(request, response);
      expect(calls, ['end']);
    });

    test('an alias listed twice', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w').middleware(const ['other']),
          webMiddleware: const ['other'],
        ),
      );
      expect(await run('/w'), ['other']);
    });

    test('an alias with the same parameters once, with others '
        'again', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/same', (_) => 's').middleware(const ['p:1']);
            r.get('/spaced', (_) => 's').middleware(const ['p: 1']);
            r.get('/other', (_) => 'o').middleware(const ['p:2']);
          }, middleware: const ['p:1']),
          webMiddleware: const [],
        ),
      );
      expect(await run('/same'), ['p:1']);
      expect(await run('/spaced'), ['p:1']);
      expect(await run('/other'), ['p:1', 'p:2']);
    });

    test('an instance listed twice, and the alias that hands it out', () async {
      final shared = Counted('shared', calls);
      await boot(
        (b) => b
            .withMiddleware((m) => m.alias('shared', shared))
            .withRouting(
              web: (r) => r.group((r) {
                r.get('/twice', (_) => 't').middleware([shared]);
                r.get('/alias', (_) => 'a').middleware(const ['shared']);
              }, middleware: [shared]),
              webMiddleware: const [],
            ),
      );
      expect(await run('/twice'), ['shared']);
      expect(await run('/alias'), ['shared']);
    });

    test('throttle:2,1 named twice counts a request once', () async {
      await boot(
        (b) => b.withRouting(
          web: (r) => r.group((r) {
            r.get('/t', (_) => 't').middleware(const ['throttle:2,1']);
          }, middleware: const ['throttle:2,1']),
          webMiddleware: const [],
        ),
      );
      (await client.get('/t')).assertOk();
      (await client.get('/t')).assertOk();
      expect((await client.get('/t')).status, 429);
    });

    test('two closures stay two', () async {
      FunctionalMiddleware closure(String tag) =>
          FunctionalMiddleware((request, next) {
            calls.add(tag);
            return next(request);
          });
      await boot(
        (b) => b.withRouting(
          web: (r) => r.get('/w', (_) => 'w').middleware([
            closure('one'),
            closure('two'),
          ]),
          webMiddleware: const [],
        ),
      );
      expect(await run('/w'), ['one', 'two']);
    });
  });
}
