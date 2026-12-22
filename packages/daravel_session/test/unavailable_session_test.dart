import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A handler that says its store is gone, and what a request sees then.
void main() {
  final unavailable = throwsA(
    isA<ServiceUnavailableHttpException>().having((e) => e.status, 'st', 503),
  );

  test('reading, changing and saving an unavailable session throw the '
      "handler's 503", () async {
    final handler = _Gone();
    final session = Session(name: 's', handler: handler);
    await expectLater(session.start(), unavailable);
    expect(session.isUnavailable, isTrue);
    for (final touch in <Object? Function()>[
      () => session.get<Object>('a'),
      () => session.has('a'),
      () => session.exists('a'),
      () => session.token,
      () => session.all,
      () => session.errors,
      () => session.old<Object>('a'),
      () => session.previousUrl,
      () => session.put('a', 1),
      () => session.flash('a'),
      () => session.forget('a'),
      session.flush,
      session.regenerateToken,
    ]) {
      expect(touch, unavailable);
    }
    await expectLater(session.save(), unavailable);
    await expectLater(session.migrate(destroy: true), unavailable);
    await expectLater(session.invalidate(), unavailable);
    expect(handler.writes, 0);
  });

  test('a session that was read is available', () async {
    final session = Session(
      name: 's',
      handler: ArraySessionHandler(lifetime: const Duration(minutes: 1)),
    );
    await session.start();
    expect(session.isUnavailable, isFalse);
  });

  test('a previous URL the route set itself is a change, the one of the '
      'visit is not', () async {
    final session = Session(name: 's', handler: _ReadOnce(), id: 'a' * 40);
    await session.start();
    await expectLater(session.save(), unavailable);
    expect(session.lostChanges(), isFalse);
    session.previousUrl = '/wizard/2';
    expect(session.lostChanges(), isTrue);
    expect(session.lostChanges(visited: true), isFalse);
  });

  group('the cache driver', () {
    test('a store that throws is a 503 with its error as the cause', () async {
      final handler = CacheSessionHandler(
        CacheRepository(_ThrowingStore()),
        lifetime: const Duration(minutes: 1),
      );
      await expectLater(
        handler.read('id'),
        throwsA(
          isA<ServiceUnavailableHttpException>().having(
            (e) => e.cause,
            'cause',
            isA<SocketException>(),
          ),
        ),
      );
    });

    test('a session whose file is damaged has ended, and the id works '
        'again', () async {
      final dir = Directory.systemTemp.createTempSync('daravel_damaged');
      addTearDown(() => dir.deleteSync(recursive: true));
      final handler = CacheSessionHandler(
        CacheRepository(FileStore(dir.path, pruneInterval: null)),
        lifetime: const Duration(minutes: 1),
      );
      await handler.write('id', 'payload');
      dir
          .listSync(recursive: true)
          .whereType<File>()
          .single
          .writeAsStringSync('');
      expect(await handler.read('id'), isNull);
      await handler.write('id', 'new');
      expect(await handler.read('id'), 'new');
    });
  });

  group('a request', () {
    Future<Application> boot(SessionHandler handler) async {
      final base = Directory.systemTemp.createTempSync('daravel_unavailable');
      addTearDown(() => base.deleteSync(recursive: true));
      final app = Application.configure(basePath: base.path)
          .withSession()
          .withAuth(
            (auth) => auth
              ..session<_User>('web', _Users())
              ..jwt<_User>('jwt', _Users()),
          )
          .withRouting(
            web: (router) {
              router
                ..get('/plain', (_) => 'plain')
                ..get(
                  '/who',
                  (_) async => {'guest': !await Auth.guard('web').check()},
                );
              router.get('/mine', (_) => 'mine').middleware(['auth:web']);
              router.get('/login', (_) => 'login').name('login');
              router.get('/token', (_) => 'mine').middleware(['auth:jwt']);
            },
          )
          .withEnv({
            'APP_ENV': 'testing',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'SESSION_DRIVER': 'gone',
          })
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(
        () async => App.make<SessionManager>().extend('gone', (_) => handler),
      );
      return app;
    }

    Future<int> status(Application app, String path) async => (await app.handle(
      Request.fake(path: path, headers: {'accept': 'text/html'}),
    )).status;

    test('does not run as a guest: the auth middleware and Auth.check() '
        'answer 503, a page that asks neither is served', () async {
      final app = await boot(_Gone());
      expect(await status(app, '/mine'), 503);
      expect(await status(app, '/who'), 503);
      expect(await status(app, '/plain'), 200);
    });

    test('a guest that another guard sends to the login page goes there, '
        'without the page to come back to', () async {
      final handler = _Gone();
      final app = await boot(handler);
      final response = await app.handle(
        Request.fake(path: '/token', headers: {'accept': 'text/html'}),
      );
      expect(response.status, 302);
      expect(response.headers.first('location'), endsWith('/login'));
      expect(response.headers.all('set-cookie'), isEmpty);
      expect(handler.writes, 0);
    });

    test('any other error of a handler still fails the request', () async {
      final app = await boot(_Broken());
      expect(await status(app, '/plain'), 500);
    });
  });
}

final class _Gone implements SessionHandler {
  int writes = 0;

  @override
  Future<String?> read(String id) async =>
      throw const ServiceUnavailableHttpException('Service Unavailable', 'x');

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      writes++;

  @override
  Future<void> destroy(String id) async => writes++;

  @override
  Future<void> gc(Duration lifetime) async {}
}

/// Gives a session and does not take it back.
final class _ReadOnce implements SessionHandler {
  @override
  Future<String?> read(String id) async => '{"_token":"${'t' * 40}","n":1}';

  @override
  Future<void> write(String id, String payload, {Request? request}) async =>
      throw const ServiceUnavailableHttpException();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Broken implements SessionHandler {
  @override
  Future<String?> read(String id) async => throw const FormatException('bug');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ThrowingStore implements CacheStore {
  @override
  Future<Object?> get(String key) async => throw const SocketException('gone');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _User implements Authenticatable {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Users implements UserProvider<_User> {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
