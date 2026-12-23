import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// #441: with APP_DEBUG a request that no route answers is told the nearest
/// routes, or the routes of the path when only the method is wrong.
void main() {
  Future<Application> app({
    bool debug = true,
    Map<String, String> env = const {},
    void Function(ExceptionHandler exceptions)? exceptions,
    void Function(Router router)? routes,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          // Not 'testing', where no route is named.
          'APP_ENV': 'local',
          'APP_DEBUG': '$debug',
          'DB_DATABASE': ':memory:',
          'LOG_LEVEL': 'emergency',
          ...env,
        })
        .withExceptions((handler) => exceptions?.call(handler))
        .withRouting(
          web:
              routes ??
              (router) {
                String ok(Request request) => 'ok';
                router.get('/users', ok).name('users.index');
                router.post('/users', ok).name('users.store');
                router.get('/users/{user}', ok).name('users.show');
                router.get('/user-posts/{post}/comments', ok);
                router
                    .get('/orders/{order}', ok)
                    .name('orders.show')
                    .where('order', '[0-9]+');
                router.get('/api/v1/invoices', ok).name('api.invoices');
                router.get('/files/{path*}', ok).name('files');
                router.get('/reports/{year?}', ok).name('reports');
                router
                    .get('/admin/secret-area', ok)
                    .name('admin.area')
                    .middleware(['auth']);
                router.get('/gone', (Request request) => abort(404, 'Gone.'));
                router.group(
                  domain: 'admin.example.com',
                  (router) =>
                      router.get('/dashboard', ok).name('admin.dashboard'),
                );
              },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<TestResponse> ask(
    Application app,
    String path, {
    String method = 'GET',
    bool html = false,
  }) => TestClient(app).send(
    method,
    path,
    headers: {'accept': html ? 'text/html,*/*' : 'application/json'},
  );

  /// The one solution of a JSON answer.
  Map<String, Object?> solution(TestResponse response) {
    final body = jsonDecode(response.body) as Map<String, Object?>;
    return (body['solutions']! as List).single as Map<String, Object?>;
  }

  group('a 404 with APP_DEBUG', () {
    test(
      'names the nearest route in JSON, beside the message it had',
      () async {
        final response = await ask(await app(), '/usres');
        expect(response.status, 404);
        final body = jsonDecode(response.body) as Map<String, Object?>;
        expect(body.keys, ['message', 'solutions']);
        expect(body['message'], 'The route usres could not be found.');
        expect(solution(response), {
          'title': 'Did you mean /users?',
          'description':
              'The nearest routes: GET|HEAD /users (users.index), '
              'POST /users (users.store).',
          'command': 'dartisan route:list',
        });
      },
    );

    test('is a page for a browser, with the status, the routes and the '
        'request, and without an empty stack trace', () async {
      final response = await ask(await app(), '/usres?token=t441', html: true);
      expect(response.status, 404);
      expect(response.headers.first('content-type'), startsWith('text/html'));
      expect(response.headers.first('cache-control'), 'no-store');
      expect(response.body, contains('The route usres could not be found.'));
      expect(response.body, contains('Did you mean /users?'));
      expect(response.body, contains('GET|HEAD /users (users.index)'));
      expect(response.body, isNot(contains('Stack trace')));
      expect(response.body, isNot(contains('t441')));
    });

    for (final (path, title) in [
      ('/usres/7', '/users/{user}'),
      ('/Users', '/users'),
      ('/user_posts/7/coments', '/user-posts/{post}/comments'),
      // A segment too few or too many, at either end.
      ('/v1/invoices', '/api/v1/invoices'),
      ('/app/api/v1/invoices', '/api/v1/invoices'),
      ('/api/v1', '/api/v1/invoices'),
      ('/api/v1/invoices/7', '/api/v1/invoices'),
      ('/fiels/a/b/c', '/files/{path*}'),
      ('/report/2026', '/reports/{year?}'),
      ('/report', '/reports/{year?}'),
      // The path is right, the host is not.
      ('/dashboard', 'admin.example.com/dashboard'),
    ]) {
      test('$path: $title', () async {
        expect(
          solution(await ask(await app(), path))['title'],
          'Did you mean $title?',
        );
      });
    }

    test('says which constraint the path does not meet', () async {
      final said = solution(await ask(await app(), '/orders/abc'));
      expect(said['title'], 'Did you mean /orders/{order}?');
      expect(
        said['description'],
        'The nearest route: GET|HEAD /orders/{order} (orders.show), where '
        '{order} must match [0-9]+.',
      );
    });

    test('names no route when none is near', () async {
      for (final path in ['/', '/zzzzzz', '/x/y/z/a/b/c/d']) {
        final response = await ask(await app(), path);
        expect(solution(response), {
          'title': 'No route is near this path',
          'description': 'route:list shows every route.',
          'command': 'dartisan route:list',
        }, reason: path);
      }
    });

    test('names three paths at most', () async {
      final response = await ask(
        await app(
          routes: (router) {
            for (final name in ['pagea', 'pageb', 'pagec', 'paged', 'pagee']) {
              router.get('/$name', (Request request) => name);
            }
          },
        ),
        '/pagex',
      );
      expect(
        solution(response)['description'],
        'The nearest routes: GET|HEAD /pagea, GET|HEAD /pageb, '
        'GET|HEAD /pagec.',
      );
    });

    test('of routes as near prefers those of the requested host', () async {
      final running = await app(
        routes: (router) {
          for (final host in ['a', 'b', 'c', 'd']) {
            router.group(
              domain: '$host.example.com',
              (router) => router.get('/items', (Request request) => host),
            );
          }
        },
      );
      final response = await TestClient(running).get(
        '/itmes',
        headers: {'accept': 'application/json', 'host': 'd.example.com'},
      );
      expect(solution(response)['title'], 'Did you mean d.example.com/items?');
    });

    test('of a handler or a missing model keeps its body: the route was '
        'found', () async {
      final running = await app();
      final response = await ask(running, '/gone');
      expect(response.status, 404);
      expect(jsonDecode(response.body), {'message': 'Gone.'});
      final page = await ask(running, '/gone', html: true);
      expect(page.headers.first('content-type'), 'application/json');
    });

    test('goes to a renderer of the application first', () async {
      final running = await app(
        exceptions: (handler) => handler.render<NotFoundHttpException>(
          (error, request) => Response.text('mine', status: 404),
        ),
      );
      expect((await ask(running, '/usres')).body, 'mine');
      expect((await ask(running, '/usres', html: true)).body, 'mine');
    });

    test('shows the solutions of the application before its own', () async {
      final running = await app(
        exceptions: (handler) => handler
          ..solution<NotFoundHttpException>(
            (error, request) => [
              const Solution('Read the wiki', description: 'It has a list.'),
            ],
          )
          ..solution<NotFoundHttpException>((error, request) => throw 'broken'),
      );
      final body = jsonDecode(
        (await ask(running, '/usres')).body,
      ) as Map<String, Object?>;
      expect(
        [for (final one in body['solutions']! as List) (one as Map)['title']],
        ['Read the wiki', 'Did you mean /users?'],
      );
    });

    test('escapes what a route or a path holds', () async {
      final response = await ask(
        await app(
          routes: (router) =>
              router.get('/<b>bold</b>', (Request request) => 'ok'),
        ),
        '/<b>bolt</b>',
        html: true,
      );
      expect(response.body, isNot(contains('<b>bol')));
    });
  });

  group('a 405 with APP_DEBUG', () {
    test('names the methods and the routes that have them', () async {
      final response = await ask(await app(), '/users', method: 'DELETE');
      expect(response.status, 405);
      expect(response.headers.first('allow'), 'GET, HEAD, POST');
      final body = jsonDecode(response.body) as Map<String, Object?>;
      expect(body.keys, ['message', 'solutions']);
      expect(solution(response), {
        'title': 'Use GET, HEAD or POST',
        'description':
            'The routes of this path: GET|HEAD /users (users.index), '
            'POST /users (users.store).',
        'command': 'dartisan route:list',
      });
    });

    test('is a page for a browser, and keeps Allow', () async {
      final response = await ask(
        await app(),
        '/users/7',
        method: 'PATCH',
        html: true,
      );
      expect(response.status, 405);
      expect(response.headers.first('content-type'), startsWith('text/html'));
      expect(response.headers.first('allow'), 'GET, HEAD');
      expect(response.body, contains('Use GET or HEAD'));
      expect(response.body, contains('GET|HEAD /users/{user} (users.show)'));
    });

    test('leaves out a route whose constraint refuses the path', () async {
      final response = await ask(
        await app(
          routes: (router) {
            router
                .post('/n/{id}', (Request request) => 'ok')
                .where('id', '[0-9]+');
            router.put('/n/{slug}', (Request request) => 'ok');
          },
        ),
        '/n/abc',
      );
      expect(solution(response)['title'], 'Use PUT');
      expect(
        solution(response)['description'],
        'The route of this path: PUT /n/{slug}.',
      );
    });
  });

  group('without APP_DEBUG', () {
    test('no route is named, to a browser or in JSON', () async {
      final running = await app(debug: false);
      for (final html in [false, true]) {
        for (final (method, path) in [
          ('GET', '/usres'),
          ('GET', '/admin/secret-aera'),
          ('DELETE', '/users'),
          ('PATCH', '/admin/secret-area'),
        ]) {
          final response = await ask(running, path, method: method, html: html);
          expect(response.headers.first('content-type'), 'application/json');
          expect((jsonDecode(response.body) as Map).keys, ['message']);
          for (final name in ['users.index', 'admin.area', 'secret-area (']) {
            expect(response.body, isNot(contains(name)), reason: path);
          }
        }
      }
    });

    test('nor in a test, whose environment has the APP_DEBUG=true of .env: '
        'the tests of a new project compare the whole body', () async {
      final running = await app(env: {'APP_ENV': 'testing'});
      for (final html in [false, true]) {
        final missed = await ask(running, '/usres', html: html);
        expect(jsonDecode(missed.body), {
          'message': 'The route usres could not be found.',
        });
        final refused = await ask(
          running,
          '/users',
          method: 'DELETE',
          html: html,
        );
        expect(refused.status, 405);
        expect((jsonDecode(refused.body) as Map).keys, ['message']);
      }
    });

    test('nor in production where APP_ALLOW_DEBUG_IN_PRODUCTION lets '
        'APP_DEBUG=true boot', () async {
      final running = await app(
        env: {
          'APP_ENV': 'production',
          'APP_ALLOW_DEBUG_IN_PRODUCTION': 'true',
          'APP_KEY': 'base64:${base64.encode(List.generate(32, (i) => i + 7))}',
        },
      );
      for (final (method, path) in [
        ('GET', '/admin/secret-aera'),
        ('PATCH', '/admin/secret-area'),
      ]) {
        for (final html in [false, true]) {
          final response = await ask(running, path, method: method, html: html);
          expect((jsonDecode(response.body) as Map).keys, ['message']);
          expect(response.body, isNot(contains('admin.area')));
        }
      }
    });

    test('nor when the application turned only the handler to debug, which '
        'production does not refuse', () async {
      final running = await app(
        debug: false,
        env: {
          'APP_ENV': 'production',
          'APP_KEY': 'base64:${base64.encode(List.generate(32, (i) => i + 7))}',
        },
        exceptions: (handler) => handler.debug = true,
      );
      for (final html in [false, true]) {
        final response = await ask(running, '/admin/secret-aera', html: html);
        expect(response.status, 404);
        expect((jsonDecode(response.body) as Map).keys, ['message']);
      }
    });
  });

  test('a hostile path stays cheap', () async {
    final running = await app(
      routes: (router) {
        for (var i = 0; i < 1000; i++) {
          router.get(
            '/section-of-the-shop-$i/{a}/{b}/{c}/edit',
            (Request request) => 'ok',
          );
        }
      },
    );
    await ask(running, '/warm-up');
    for (final path in [
      '/${'s' * 60000}',
      '/${'-' * 60000}',
      '/${'a/' * 30000}',
      // As long as the names, and like none of them.
      '/${List.filled(5, 'z' * 40).join('/')}',
    ]) {
      final watch = Stopwatch()..start();
      // Not over a socket, where the limit of the headers comes first.
      final response = await running.handle(
        Request.fake(path: path, headers: {'accept': 'application/json'}),
      );
      final body = jsonDecode(await response.bodyText()) as Map;
      watch.stop();
      expect(response.status, 404);
      expect(
        ((body['solutions'] as List).single as Map)['title'],
        'No route is near this path',
      );
      expect(watch.elapsedMilliseconds, lessThan(1000));
    }
  });
}
