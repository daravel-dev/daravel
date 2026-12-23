import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// An error page, or the layout it is in, that fails itself: the client gets
/// the default answer to the error it was for, not a bare 500.
void main() {
  late MemoryHandler log;
  late List<Object> reported;
  const browser = {'accept': 'text/html,application/xhtml+xml'};
  const api = {'accept': 'application/json'};

  setUp(() {
    log = MemoryHandler();
    reported = [];
  });

  Future<Application> boot(
    void Function(ExceptionHandler exceptions) exceptions, {
    bool debug = false,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_DEBUG': '$debug',
          'APP_PORT': '0',
          'DB_DATABASE': ':memory:',
        })
        .withExceptions((handler) {
          handler.report<Object>((error, _, _) {
            reported.add(error);
          });
          exceptions(handler);
        })
        .withRouting(
          web: (router) => router
            ..get(
              '/busy',
              (_) => throw const HttpException(
                503,
                'Closed for lunch',
                headers: {'retry-after': '60'},
              ),
            )
            ..get('/pool', (_) => throw _poolFull())
            ..get('/bug', (_) => throw const FormatException('the bug'))
            ..get('/mine', (_) => throw const _Mine())
            ..get('/gone', (_) => throw const NotFoundHttpException('No post'))
            ..get('/own', (_) => throw const _RendersItself())
            ..get(
              '/stream',
              (_) => Response(
                body: StreamBody(() async* {
                  yield utf8.encode('begun');
                  await Future<void>.delayed(const Duration(milliseconds: 20));
                  throw const FormatException('halfway');
                }()),
              ),
            ),
        )
        .create();
    await app.boot();
    app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
    addTearDown(app.shutdown);
    return app;
  }

  Never broken() => throw StateError('secret of the layout');

  List<LogRecord> renderFailures() => [
    for (final record in log.records)
      if (record.message.contains('renderer')) record,
  ];

  test('the answer keeps the status and the headers of the error', () async {
    final app = await boot((e) => e.render<HttpException>((_, _) => broken()));
    final json = await TestClient(app).get('/busy', headers: api);
    expect(json.status, 503);
    expect(json.headers['retry-after'], '60');
    expect(jsonDecode(json.body), {'message': 'Closed for lunch'});

    final page = await TestClient(app).get('/busy', headers: browser);
    expect(page.status, 503);
    expect(page.headers['retry-after'], '60');
    expect(page.headers['content-type'], 'text/html; charset=utf-8');
    expect(page.body, contains('503 Service Unavailable'));
    expect(page.body, isNot(contains('secret')));
  });

  test('a catch-all that fails leaves the 503 of a full pool and the 500 of '
      'a bug', () async {
    final app = await boot(
      (e) => e.render<Object>((_, _) async {
        await Future<void>.delayed(Duration.zero);
        broken();
      }),
    );
    for (final headers in [browser, api]) {
      final pool = await TestClient(app).get('/pool', headers: headers);
      expect(pool.status, 503);
      expect(pool.headers['retry-after'], anyOf('1', '2', '3'));
      final bug = await TestClient(app).get('/bug', headers: headers);
      expect(bug.status, 500);
      expect(bug.body, isNot(contains('the bug')));
      expect(bug.body, isNot(contains('secret')));
    }
    final json = await TestClient(app).get('/bug', headers: api);
    expect(jsonDecode(json.body), {'message': 'Server Error'});
  });

  test('both errors are reported, each once', () async {
    final app = await boot((e) => e.render<Object>((_, _) => broken()));
    await TestClient(app).get('/bug');
    expect(reported, [isA<FormatException>(), isA<StateError>()]);
    expect(log.records, hasLength(2));
    expect(log.records.first.error, isA<FormatException>());
    expect(renderFailures().single.error, isA<StateError>());
    expect(renderFailures().single.message, contains('FormatException'));
    expect(renderFailures().single.message, contains('GET /bug'));
  });

  test('the renderer runs once', () async {
    var runs = 0;
    final app = await boot(
      (e) => e.render<Object>((_, _) {
        runs++;
        broken();
      }),
    );
    final response = await TestClient(app).get('/bug');
    expect(response.status, 500);
    expect(runs, 1);
  });

  test('a page that fails for every 404 is logged once a second', () async {
    final app = await boot((e) => e.render<HttpException>((_, _) => broken()));
    for (var i = 0; i < 5; i++) {
      expect((await TestClient(app).get('/gone')).status, 404);
    }
    expect(renderFailures(), hasLength(lessThan(5)));
    expect(reported.whereType<StateError>(), hasLength(5));
  });

  test('a reporter that fails on the second error leaves the answer', () async {
    final app = await boot(
      (e) => e
        ..report<StateError>((_, _, _) => throw const FormatException('log'))
        ..render<HttpException>((_, _) => broken()),
    );
    expect((await TestClient(app).get('/gone')).status, 404);
  });

  test('an error that renders itself and fails gets the default '
      'answer', () async {
    final app = await boot((_) {});
    final response = await TestClient(app).get('/own', headers: api);
    expect(response.status, 409);
    expect(jsonDecode(response.body), {'message': 'taken'});
    expect(renderFailures(), hasLength(1));
  });

  test('APP_DEBUG shows the first error, not the page that failed', () async {
    final app = await boot(
      (e) => e.render<Object>((_, _) => broken()),
      debug: true,
    );
    final page = await TestClient(app).get('/bug', headers: browser);
    expect(page.status, 500);
    expect(page.body, contains('the bug'));
    expect(page.body, isNot(contains('secret of the layout')));
  });

  group('a renderer that answers by throwing', () {
    test('abort() in it is the answer, as before', () async {
      final app = await boot(
        (e) => e.render<_Mine>((_, _) => abort(404, 'No such thing')),
      );
      final response = await TestClient(app).get('/mine', headers: api);
      expect(response.status, 404);
      expect(jsonDecode(response.body), {'message': 'No such thing'});
      expect(renderFailures(), isEmpty);
    });

    test('a 502 made with abort() too', () async {
      final app = await boot((e) => e.render<_Mine>((_, _) => abort(502)));
      expect((await TestClient(app).get('/mine')).status, 502);
    });

    test('an outage it met is not its answer', () async {
      for (final thrown in [
        const ServiceUnavailableHttpException(),
        _poolFull(),
      ]) {
        final app = await boot((e) => e.render<_Mine>((_, _) => throw thrown));
        final response = await TestClient(app).get('/mine', headers: api);
        expect(response.status, 500, reason: '$thrown');
        expect(jsonDecode(response.body), {'message': 'Server Error'});
        expect(renderFailures().last.error, same(thrown));
        expect(reported.last, same(thrown));
      }
    });

    test('and has its own renderer', () async {
      final app = await boot(
        (e) => e
          ..render<_Mine>((_, _) => abort(404))
          ..render<HttpException>(
            (error, _) => Response.html('page', status: error.status),
          ),
      );
      final response = await TestClient(app).get('/mine');
      expect((response.status, response.body), (404, 'page'));
    });

    test('a page that finds nothing itself does not hide the error, nor '
        'loop', () async {
      var runs = 0;
      final app = await boot(
        (e) => e.render<Object>((_, _) {
          runs++;
          abort(404, 'no menu');
        }),
      );
      final response = await TestClient(app).get('/pool', headers: api);
      expect(response.status, 503);
      expect(response.headers['retry-after'], isNotNull);
      expect(runs, 2);
      expect(renderFailures(), hasLength(1));
    });
  });

  test('an answer that has begun is not touched', () async {
    var rendered = 0;
    final app = await boot(
      (e) => e.render<Object>((_, _) {
        rendered++;
        broken();
      }),
    );
    final started = Completer<ServerEngine>();
    unawaited(
      app.serve(
        options: ServeOptions.fromEnv(app.env, host: '127.0.0.1'),
        onStarted: started.complete,
      ),
    );
    final engine = await started.future;
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.get('127.0.0.1', engine.port!, '/stream');
    final response = await request.close();
    expect(response.statusCode, 200);
    final got = StringBuffer();
    try {
      await response.transform(utf8.decoder).forEach(got.write);
    } on Object catch (_) {
      // Cut off, as a stream that fails is.
    }
    expect('$got', anyOf('begun', isEmpty));
    expect(rendered, 0);
  });
}

PoolExhaustedException _poolFull() =>
    PoolExhaustedException('pgsql', const Duration(seconds: 5));

final class _Mine implements Exception {
  const _Mine();
}

final class _RendersItself extends HttpException {
  const _RendersItself() : super(409, 'taken');

  @override
  Response? render(Request request) => throw StateError('secret');
}
