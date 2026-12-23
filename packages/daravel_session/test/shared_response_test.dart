import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A response that an application keeps and gives to every client: nothing
/// that the framework adds for one of them (the request id, the session's
/// cookie, an `ETag`) may be in it afterwards, or reach another.
void main() {
  late Directory base;
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  final kept = <String, Response>{};
  final terminated = <Response>[];
  // What the application got of the framework, by the way it came.
  final given = <String, Response>{};

  setUp(() async {
    kept.clear();
    terminated.clear();
    given.clear();
    client = HttpClient();
    base = Directory.systemTemp.createTempSync('daravel_shared_');
    app = Application.configure(basePath: base.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
          'DB_DATABASE': ':memory:',
          'SESSION_DRIVER': 'array',
        })
        .withSession()
        .withMiddleware((middleware) {
          middleware
            ..use([
              const RequestIdMiddleware(),
              const SecurityHeadersMiddleware(),
            ])
            ..alias('kept', _Keeping(kept))
            ..alias('ended', _Terminating(terminated))
            ..alias('id', const RequestIdMiddleware())
            ..alias('secure', const SecurityHeadersMiddleware());
        })
        .withExceptions(
          (exceptions) => exceptions
            ..dontReport<_Refused>()
            ..render<_Refused>((_, _) => _Shared.refused),
        )
        .withRouting(
          web: (router) {
            for (final MapEntry(:key, :value) in _handlers.entries) {
              router.get('/$key', value);
              router.get('/etag/$key', value).middleware([
                'cache.headers:etag',
              ]);
              router.get('/kept/$key', value).middleware(['kept']);
              router.get('/steps/$key', value).middleware([
                'kept',
                'id',
                'secure',
              ]);
            }
          },
          api: (router) {
            for (final MapEntry(:key, :value) in _handlers.entries) {
              router.get('/$key', value);
              router.get('/kept/$key', value).middleware(['kept']);
            }
            router
                .get('/ended', (_) => const {'made': 'by the kernel'})
                .middleware(['ended']);
            router
              ..get('/again/{way}', (request) => given[request.param('way')])
              ..get('/asked', (request) async {
                return given['asked'] ??= await app.handle(
                  Request.fake(path: '/api/map'),
                );
              });
          },
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
  });

  tearDown(() async {
    client.close(force: true);
    await engine.stop();
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Future<({String body, List<String> ids, List<String> cookies})> get(
    String path,
    String name,
  ) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    request.headers.set('x-name', name);
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    expect(response.headers['x-content-type-options'], ['nosniff']);
    if (path.startsWith('/etag') && response.statusCode == 200) {
      expect(response.headers['etag'], hasLength(1));
    }
    return (
      body: body,
      ids: response.headers['x-request-id'] ?? const [],
      cookies: response.headers['set-cookie'] ?? const [],
    );
  }

  final paths = [
    for (final name in _handlers.keys) ...[
      '/$name',
      '/api/$name',
      '/api/kept/$name',
      '/etag/$name',
      '/kept/$name',
      '/steps/$name',
    ],
  ];
  for (final path in paths) {
    test('$path gives each client its own', () async {
      final shared = {
        for (final response in _Shared.all) response: '${response.headers}',
      };
      final answers = [
        await get(path, 'one'),
        await get(path, 'two'),
        ...await Future.wait([for (var i = 0; i < 8; i++) get(path, 'n$i')]),
      ];
      final ids = <String>{};
      final cookies = <String>{};
      for (final answer in answers) {
        expect(answer.ids, hasLength(1));
        expect(ids.add(answer.ids.single), isTrue, reason: 'an id twice');
        expect(answer.cookies, hasLength(path.startsWith('/api') ? 0 : 2));
        for (final cookie in answer.cookies) {
          expect(cookies.add(cookie), isTrue, reason: 'a cookie twice');
        }
      }
      shared.forEach((response, before) {
        expect('${response.headers}', before);
      });
      // What a middleware of the application kept has nothing of what was
      // added around it later.
      for (final response in kept.values) {
        expect(response.headers.has('set-cookie'), isFalse);
        expect(response.headers.has('x-request-id'), path.startsWith('/steps'));
      }
    });
  }

  group('a response that the framework made is the application\'s once it '
      'has it', () {
    Future<void> isGivenToAll(String path, Response response) async {
      final before = '${response.headers}';
      final first = await get(path, 'one');
      final second = await get(path, 'two');
      expect('${response.headers}', before);
      expect(first.ids.single, isNot(second.ids.single));
      expect(response.headers.all('x-request-id'), isNot(first.ids));
      expect(response.headers.all('x-request-id'), isNot(second.ids));
    }

    test('from a request of its own', () async {
      await get('/api/asked', 'one');
      await isGivenToAll('/api/asked', given['asked']!);
    });

    test('from terminate()', () async {
      await get('/api/ended', 'one');
      while (terminated.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      given['terminate'] = terminated.first;
      await isGivenToAll('/api/again/terminate', terminated.first);
    });

    test('from the observer of a route', () async {
      app.kernel.observeRoute = (request, response) {
        given['observe'] ??= response;
      };
      await get('/api/map', 'one');
      final observed = given['observe']!;
      expect(observed.headers.has('x-request-id'), isFalse);
      await isGivenToAll('/api/again/observe', observed);
    });
  });
}

final class _Refused implements Exception {}

abstract final class _Shared {
  static final Response json = Response.json(const {'shared': true});
  static final Response html = Response.html('<p>shared</p>');
  static final Response refused = Response.json(const {
    'refused': true,
  }, status: 403);
  static final Response length = Response.text(
    'shared',
    headers: const {'content-length': '6'},
  );
  static final List<Response> all = [json, html, refused, length];
}

final class _Resource implements Responsable {
  const _Resource();

  @override
  Response toResponse(Request request) => _Shared.json;
}

final class _Prepared implements PreparedResponsable {
  const _Prepared();

  @override
  Future<void> prepare(Request request) async {}

  @override
  Response toResponse(Request request) => _Shared.json;
}

final Map<String, Object? Function(Request request)> _handlers = {
  'json': (_) => _Shared.json,
  'html': (_) => _Shared.html,
  'length': (_) => _Shared.length,
  'later': (_) async => _Shared.json,
  'resource': (_) => const _Resource(),
  'prepared': (_) => const _Prepared(),
  'refused': (_) => throw _Refused(),
  'map': (_) => const {'made': 'by the kernel'},
  'text': (_) async => 'made by the kernel',
};

/// Gives everyone the first response it was given, as a cache would.
final class _Keeping implements Middleware {
  _Keeping(this.kept);

  final Map<String, Response> kept;

  @override
  Future<Response> handle(Request request, Next next) async =>
      kept[request.path] ??= await next(request);
}

final class _Terminating implements TerminableMiddleware {
  _Terminating(this.seen);

  final List<Response> seen;

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  Future<void> terminate(Request request, Response response) async =>
      seen.add(response);
}
