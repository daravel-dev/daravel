import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The places that share one computation between callers of different
/// zones (PR B of the SharedResult work): when the computation fails,
/// every caller gets the error, in its own zone, and none hangs.
void main() {
  late Container container;
  final uncaught = <Object>[];

  setUp(() {
    container = Container();
    uncaught.clear();
  });

  /// [body] in a request scope of its own, as a request runs.
  Future<R> inRequest<R>(Future<R> Function() body) => container.runScoped(
    'request',
    (_) => body(),
    onUncaughtError: (error, _) => uncaught.add(error),
  );

  /// Two callers, each in its own request, joining one computation: what
  /// each got, within a few seconds (a hang fails the test).
  Future<List<String>> both(Future<Object?> Function() call) => Future.wait([
    for (var i = 0; i < 2; i++)
      inRequest(() async {
        try {
          await call();
          return 'value';
        } on Object catch (error) {
          return error.runtimeType.toString();
        }
      }),
  ]).timeout(const Duration(seconds: 5));

  test(
    'remember: a failing loader reaches every request missing the key',
    () async {
      final cache = CacheRepository(MemoryStore());
      final answers = await both(
        () => cache.remember<String>('k', null, () async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          throw StateError('loader failed');
        }),
      );
      expect(answers, ['StateError', 'StateError']);
      expect(uncaught, isEmpty);
    },
  );

  test('a connection that fails to open reaches every request asking for '
      'it', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'failing', database: 'x'),
        },
      ),
      drivers: {'failing': (name, _) => _FailingDriver(name)},
    );
    final answers = await both(db.connection);
    expect(answers, ['StateError', 'StateError']);
    expect(uncaught, isEmpty);
  });

  test('the dummy check of logins with no user: a saturated pool answers '
      'every login waiting on it with the same error', () async {
    final hash = HashManager(
      const HashConfig(
        concurrency: 1,
        maxQueue: 8,
        queueTimeout: Duration(milliseconds: 100),
        bcryptRounds: 14,
      ),
    );
    addTearDown(hash.close);
    // The one hashing isolate busy for a while.
    unawaited(hash.make('keeps the pool busy').then((_) {}, onError: (_) {}));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final answers = await both(() => hash.checkAgainstDummy('guess'));
    expect(answers, ['HashingSaturatedException', 'HashingSaturatedException']);
    expect(uncaught, isEmpty);
  });

  test('logins whose dummy check is refused: each response is the same 503 '
      'as before, and the next login hashes again', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HASH_CONCURRENCY': '1',
          'HASH_QUEUE_TIMEOUT': '100ms',
          'BCRYPT_ROUNDS': '13',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.post('/login', (_) async {
            // What a guard does when no user matched.
            await equalizeLoginTiming(const {'password': 'guess'});
            return {'user': null};
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    // The one hashing isolate busy for a while.
    final busy = app.run(() => Hash.make('keeps the pool busy'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final responses = await Future.wait([
      for (var i = 0; i < 2; i++)
        app.handle(Request.fake(method: 'POST', path: '/login')),
    ]).timeout(const Duration(seconds: 5));
    for (final response in responses) {
      expect(response.status, 503);
      expect(response.headers['Retry-After'], anyOf('1', '2', '3'));
    }
    expect(
      await responses[0].bodyText(),
      await responses[1].bodyText(),
      reason: 'the same error for both',
    );
    await busy;
    final next = await app.handle(Request.fake(method: 'POST', path: '/login'));
    expect(next.status, 200, reason: 'a refused dummy check is not kept');
  });

  test('a channel registration that fails reaches every subscriber of the '
      'channel', () async {
    final broadcaster = Broadcaster(_FailingSubscribe());
    addTearDown(broadcaster.close);
    final answers = await both(() => broadcaster.subscribe('news'));
    expect(answers, [
      'CoordinatorTimeoutException',
      'CoordinatorTimeoutException',
    ]);
    expect(uncaught, isEmpty);
  });
}

/// A driver whose connection fails after a moment.
final class _FailingDriver implements DatabaseDriver {
  _FailingDriver(this.name);

  @override
  final String name;

  @override
  Future<void> connect() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    throw StateError('cannot connect');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A coordinator whose broadcast subscribe times out after a moment.
final class _FailingSubscribe implements CoordinatorChannel {
  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => true;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    throw CoordinatorTimeoutException(service, timeout);
  }
}
