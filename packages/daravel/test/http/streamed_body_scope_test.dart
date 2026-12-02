import 'dart:async';
import 'dart:convert';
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

  group('what ends the scope of a streamed response', () {
    late Application streams;
    final ended = <String>[];

    void track(String name) =>
        Container.current.currentScope!.onDispose(() => ended.add(name));

    setUp(() async {
      ended.clear();
      streams = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:${'A' * 43}=',
          })
          .withLogLevel(LogLevel.critical)
          .withAuth(
            (auth) => auth.viaRequest<_Member>('header', (request) {
              final id = request.header('x-member');
              return id == null
                  ? null
                  : (_Member()..setAttr('id', int.parse(id)));
            }),
          )
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/stray', (request) async {
                track('stray');
                unawaited(Future<void>.error(StateError('stray')));
                // The handler goes on (a query, a cache read) and answers.
                await Future<void>.delayed(const Duration(milliseconds: 1));
                return Response.stream(
                  _bytes(['a']),
                  contentType: 'text/plain',
                );
              });
              router.get('/refuses', (request) {
                track('refuses');
                return Response.stream(
                  _RefusesListener(),
                  contentType: 'text/plain',
                );
              });
              router.get('/late', (request) {
                track('late');
                Stream<List<int>> body() async* {
                  try {
                    yield utf8.encode('first');
                    await Future<void>.delayed(
                      const Duration(milliseconds: 20),
                    );
                    yield utf8.encode('second');
                  } finally {
                    // Runs once the reader has cancelled.
                    _refuse('after cancel');
                  }
                }

                return Response.stream(body(), contentType: 'text/plain');
              });
              router.get('/fails', (request) {
                track('fails');
                Stream<List<int>> body() async* {
                  yield utf8.encode('one');
                  _refuse('source failed');
                }

                return Response.stream(body(), contentType: 'text/plain');
              });
              router.get('/who', (request) async {
                // Something the scope lets go of slowly (a connection): the
                // guards are read after it, where the scope is disposed.
                Container.current.currentScope!.onDispose(
                  () => Future<void>.delayed(const Duration(milliseconds: 20)),
                );
                await Auth.guard('header').id();
                return Response.stream(
                  _bytes(['x', 'y']),
                  contentType: 'text/plain',
                );
              });
            },
          )
          .create();
      await streams.boot();
    });

    tearDown(() => streams.shutdown());

    test('a stray error fails the call and the scope ends', () async {
      // Nobody receives the response, so nobody reads its body: the scope
      // must not wait for that.
      await expectLater(
        streams.handle(Request.fake(method: 'GET', path: '/stray')),
        throwsStateError,
      );
      await _settle();
      expect(ended, ['stray']);
    });

    test('a source that refuses its listener fails the read', () async {
      final uncaught = <Object>[];
      Object? readError;
      await runZonedGuarded(() async {
        final response = await streams.handle(
          Request.fake(method: 'GET', path: '/refuses'),
        );
        try {
          await response.bodyBytes().timeout(const Duration(seconds: 2));
        } on Object catch (error) {
          readError = error;
        }
      }, (error, _) => uncaught.add(error));
      await _settle();
      expect(readError, isStateError, reason: 'the reader got the error');
      expect(uncaught, isEmpty);
      expect(ended, ['refuses']);
    });

    test('a source that fails: the reader gets it, the scope ends', () async {
      final response = await streams.handle(
        Request.fake(method: 'GET', path: '/fails'),
      );
      await expectLater(response.bodyBytes(), throwsStateError);
      await _settle();
      expect(ended, ['fails']);
    });

    test('a refused listener ends the body of a reader that goes on', () async {
      final response = await streams.handle(
        Request.fake(method: 'GET', path: '/refuses'),
      );
      final events = <String>[];
      final done = Completer<void>();
      // Unlike bodyBytes(), this reader does not cancel on an error.
      (response.body as StreamBody).stream.listen(
        (_) => events.add('data'),
        onError: (Object _) => events.add('error'),
        onDone: () {
          events.add('done');
          done.complete();
        },
      );
      await done.future.timeout(const Duration(seconds: 2));
      await _settle();
      expect(events, ['error', 'done']);
      expect(ended, ['refuses']);
    });

    test('a refused listener ends the scope of a paused reader', () async {
      final response = await streams.handle(
        Request.fake(method: 'GET', path: '/refuses'),
      );
      // Paused at once: neither the error nor the end reaches this reader,
      // so it cancels nothing.
      final subscription = (response.body as StreamBody).stream.listen(
        (_) {},
        onError: (Object _) {},
      )..pause();
      await _settle();
      expect(ended, ['refuses']);
      await subscription.cancel();
    });

    test('what a source throws after a cancel stays out of the reader\'s '
        'zone', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(() async {
        final response = await streams.handle(
          Request.fake(method: 'GET', path: '/late'),
        );
        final first = Completer<void>();
        final subscription = (response.body as StreamBody).stream.listen((_) {
          if (!first.isCompleted) {
            first.complete();
          }
        });
        await first.future;
        await subscription.cancel();
        expect(ended, ['late'], reason: 'the scope does not wait');
        // The source reaches its next yield, sees the cancel and runs its
        // finally block.
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }, (error, _) => uncaught.add(error));
      expect(uncaught, isEmpty);
      expect(ended, ['late']);
    });

    test('a cancel while paused ends the scope', () async {
      final response = await streams.handle(
        Request.fake(method: 'GET', path: '/late'),
      );
      final subscription = (response.body as StreamBody).stream.listen((_) {})
        ..pause();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(ended, isEmpty);
      await subscription.cancel();
      await _settle();
      expect(ended, ['late']);
    });

    test(
      'the in-process client reads the guards of a streamed response',
      () async {
        final response = await TestClient(
          streams,
          transport: TestTransport.inProcess,
        ).withHeaders({'x-member': '7'}).get('/who');
        expect(response.body, 'xy');
        response.assertAuthenticated(guard: 'header');
        final guest = await TestClient(
          streams,
          transport: TestTransport.inProcess,
        ).get('/who');
        guest.assertGuest(guard: 'header');
      },
    );
  });

  group('runScoped holdOpen', () {
    test(
      'a stray error before the body returns: no hold, the scope ends',
      () async {
        final container = Container();
        var called = false;
        late Scope scope;
        await expectLater(
          container.runScoped<int>(
            'x',
            (s) async {
              scope = s;
              unawaited(Future<void>.error(StateError('stray')));
              await Future<void>.delayed(const Duration(milliseconds: 1));
              return 1;
            },
            holdOpen: (_) {
              called = true;
              return Completer<void>().future;
            },
          ),
          throwsStateError,
        );
        await _settle();
        expect(called, isFalse);
        expect(scope.disposed, isTrue);
      },
    );

    test('a body that throws: holdOpen is not called', () async {
      final container = Container();
      var called = false;
      late Scope scope;
      await expectLater(
        container.runScoped<int>(
          'x',
          (s) {
            scope = s;
            throw StateError('body');
          },
          holdOpen: (_) {
            called = true;
            return null;
          },
        ),
        throwsStateError,
      );
      expect(called, isFalse);
      expect(scope.disposed, isTrue);
    });

    test('a holdOpen that throws fails the call, the scope ends', () async {
      final container = Container();
      late Scope scope;
      await expectLater(
        container.runScoped<int>('x', (s) {
          scope = s;
          return 1;
        }, holdOpen: (_) => throw StateError('callback')),
        throwsStateError,
      );
      expect(scope.disposed, isTrue);
    });

    test('a hold that fails is reported and the scope ends', () async {
      final container = Container();
      final reported = <Object>[];
      late Scope scope;
      final result = await container.runScoped<int>(
        'x',
        (s) {
          scope = s;
          return 1;
        },
        holdOpen: (_) => Future<void>.error(StateError('hold failed')),
        onUncaughtError: (error, _) => reported.add(error),
      );
      expect(result, 1);
      await _settle();
      expect(scope.disposed, isTrue);
      expect(reported, [isStateError]);
    });

    test(
      'a stray error raised inside holdOpen: no hold, the scope ends',
      () async {
        final container = Container();
        late Scope scope;
        await expectLater(
          container.runScoped<int>(
            'x',
            (s) {
              scope = s;
              return 1;
            },
            holdOpen: (_) {
              Zone.current.handleUncaughtError(
                StateError('stray'),
                StackTrace.current,
              );
              return Completer<void>().future;
            },
          ),
          throwsStateError,
        );
        await _settle();
        expect(scope.disposed, isTrue);
      },
    );

    test('the scope lives while the hold is open', () async {
      final container = Container();
      final hold = Completer<void>();
      late Scope scope;
      final result = await container.runScoped<int>('x', (s) {
        scope = s;
        return 1;
      }, holdOpen: (_) => hold.future);
      expect(result, 1);
      await _settle();
      expect(scope.disposed, isFalse);
      hold.complete();
      await _settle();
      expect(scope.disposed, isTrue);
    });
  });
}

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

Stream<List<int>> _bytes(Iterable<String> parts) =>
    Stream.fromIterable(parts.map(utf8.encode));

Never _refuse(String message) => throw StateError(message);

final class _Member extends Model with AuthenticatableModel {
  static final ModelDefinition<_Member> definition = ModelDefinition<_Member>(
    table: 'members',
    factory: _Member.new,
  );

  @override
  ModelDefinition<_Member> get modelDefinition => _Member.definition;
}

/// A stream that cannot be listened to, as one that was read already.
final class _RefusesListener extends Stream<List<int>> {
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => throw StateError('listened to already');
}
