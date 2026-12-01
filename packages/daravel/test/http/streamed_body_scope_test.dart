import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A streamed body is read inside the request's scope on both paths: the
/// server engine writes it there, and `Application.handle` (the in-process
/// test client) keeps the scope until the body has been read. A stream
/// that resolves a scoped service after the handler returned used to see
/// `Scope "request" is already disposed` in process only.
void main() {
  late Application app;
  final disposed = <bool>[];

  setUp(() async {
    disposed.clear();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) => router.get('/events', (request) {
            final scope = Container.current.currentScope!;
            scope.onDispose(() => disposed.add(true));
            Stream<Object?> events() async* {
              for (var i = 0; i < 3; i++) {
                await Future<void>.delayed(const Duration(milliseconds: 5));
                // Resolves through the request's scope, after the handler
                // returned its response.
                yield {
                  'path': Request.current?.path,
                  'scope': !scope.disposed,
                  'config': App.make<ConfigRepository>().frozen,
                };
              }
            }

            return Response.sse(events(), endStreamWith: null);
          }),
        )
        .create();
    await app.boot();
  });

  tearDown(() => app.shutdown());

  test('the scope lives until the streamed body is read', () async {
    final response = await TestClient(app).get('/events');
    response.assertOk();
    expect(
      RegExp('"scope":true').allMatches(response.body),
      hasLength(3),
      reason: response.body,
    );
    expect(response.body, contains('"path":"/events"'));
    expect(response.body, isNot(contains('"scope":false')));
    await Future<void>.delayed(Duration.zero);
    expect(disposed, [true], reason: 'disposed once the body was read');
  });

  test('a reader that cancels ends the scope', () async {
    final response = await app.handle(
      Request.fake(method: 'GET', path: '/events'),
    );
    final subscription = (response.body as StreamBody).stream.listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 8));
    expect(disposed, isEmpty, reason: 'still being read');
    await subscription.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(disposed, [true]);
  });

  test('a body that is not streamed is disposed at once', () async {
    final scopes = <Scope>[];
    final plain = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) => router.get('/plain', (request) {
            scopes.add(Container.current.currentScope!);
            return {'ok': true};
          }),
        )
        .create();
    await plain.boot();
    addTearDown(plain.shutdown);
    (await TestClient(plain).get('/plain')).assertOk();
    expect(scopes.single.disposed, isTrue);
  });
}
