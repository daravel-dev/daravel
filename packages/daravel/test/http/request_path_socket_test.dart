import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// What the server does once for every request, and may leave out for one
/// that does not need it: nothing here may show that it did.
void main() {
  late HttpClient client;
  setUp(() => client = HttpClient());
  tearDown(() => client.close(force: true));

  Future<ServerEngine> serve(
    void Function(Router router) routes, {
    Logger? logger,
    ServeOptions options = const ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
    ),
    void Function(MiddlewareRegistry middleware)? middleware,
  }) async {
    var builder = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(apiPrefix: '', api: routes);
    if (middleware != null) {
      builder = builder.withMiddleware(middleware);
    }
    final app = builder.create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      logger: logger ?? Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
    return engine;
  }

  Future<String> get(ServerEngine engine, String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    final response = await request.close();
    return utf8.decodeStream(response);
  }

  /// Until no request is in flight: the access line is written before.
  Future<void> settled(ServerEngine engine) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (engine.inFlight > 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(engine.inFlight, 0);
  }

  group('the access line', () {
    test('goes to a handler from the moment it is added, and no longer than '
        'it is there', () async {
      final logger = Logger(handlers: []);
      final engine = await serve(
        (router) => router.get('/hello', (_) => 'ok'),
        logger: logger,
      );
      final memory = MemoryHandler();
      await get(engine, '/hello');
      await settled(engine);
      logger.addHandler(memory);
      await get(engine, '/hello');
      await settled(engine);
      final line = memory.records.single;
      expect(line.level, LogLevel.info);
      expect(line.message, matches(r'^GET /hello 200 \d+\.\d\dms$'));
      expect(line.context.keys, contains('request_id'));
      logger.removeHandler(memory);
      await get(engine, '/hello');
      await settled(engine);
      expect(memory.records, hasLength(1));
    });

    test('goes to a handler that the request itself added, also as it is '
        'terminated', () async {
      final logger = Logger(handlers: []);
      final memory = MemoryHandler();
      final engine = await serve((router) {
        router
          ..get('/now', (_) {
            logger.addHandler(memory);
            return 'ok';
          })
          ..get('/after', (request) {
            request.defer(() => logger.addHandler(memory));
            return 'ok';
          });
      }, logger: logger);
      for (final path in ['/now', '/after']) {
        await get(engine, path);
        await settled(engine);
        expect(
          memory.records.single.message,
          matches(
            '^GET $path '
            r'200 \d+\.\d\dms$',
          ),
        );
        logger.removeHandler(memory);
        memory.records.clear();
      }
    });

    test('is dropped above info, and never goes to another channel', () async {
      final own = MemoryHandler();
      final other = MemoryHandler();
      final logger = Logger(minimumLevel: .warning, handlers: [own])
        ..registerChannel('audit', Logger(handlers: [other]));
      final engine = await serve(
        (router) => router.get('/hello', (_) {
          logger.warning('from the handler');
          logger.channelNamed('audit').info('to the channel');
          return 'ok';
        }),
        logger: logger,
      );
      await get(engine, '/hello');
      await settled(engine);
      expect(own.records.map((r) => r.message), ['from the handler']);
      expect(other.records.map((r) => r.message), ['to the channel']);
    });
  });

  test(
    'on the native core nobody reads all headers before the handler does',
    () async {
      final unread = <bool>[];
      final engine = await serve((router) {
        router.get('/', (request) {
          unread.add(request.headers.unreadLength > 0);
          request.headers.first('cookie');
          unread.add(request.headers.unreadLength > 0);
          request.headers.names;
          unread.add(request.headers.unreadLength > 0);
          return 'ok';
        });
      });
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/'),
      );
      request.headers.add('cookie', 'a=b');
      await (await request.close()).drain<void>();
      expect(
        unread,
        onNativeCore ? [true, true, false] : [false, false, false],
      );
    },
  );

  test(
    'the headers of a request stay its own, whenever they are read',
    () async {
      final kept = <Request>[];
      final late = <Object?>[];
      final session = Completer<Object?>();
      final go = Completer<void>();
      final engine = await serve((router) {
        router
          ..get('/keep', (request) {
            kept.add(request);
            request.defer(() => late.add(request.headers.all('x-mine')));
            return 'ok';
          })
          ..get(
            '/socket',
            (request) => Response.webSocket((socket, _) async {
              await go.future;
              session.complete([
                request.headers.all('x-mine'),
                request.headers.toSingleValueMap()['x-other'],
              ]);
              await socket.close();
            }),
          );
      });
      Future<void> ask(int i) async {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${engine.port}/keep'),
        );
        request.headers
          ..add('X-Mine', 'mine $i')
          ..add('x-other', 'other $i ${'x' * (i + 1)}');
        await (await request.close()).drain<void>();
      }

      WebSocket? socket;
      if (testEngine == 'io' || onNativeCore) {
        socket = await WebSocket.connect(
          'ws://127.0.0.1:${engine.port}/socket',
          headers: {'x-mine': 's, t', 'x-other': 'of the session'},
        );
      } else {
        session.complete(null);
      }
      for (var i = 0; i < 50; i++) {
        await ask(i);
      }
      go.complete();
      if (socket != null) {
        expect(await session.future, [
          ['s, t'],
          'of the session',
        ]);
        await socket.close();
      }
      await settled(engine);
      expect(kept, hasLength(50));
      for (final (i, request) in kept.indexed) {
        expect(late[i], ['mine $i']);
        expect(request.headers.first('X-Other'), 'other $i ${'x' * (i + 1)}');
        expect(
          request.headers.toSingleValueMap(),
          containsPair('x-mine', 'mine $i'),
        );
        expect(request.headers.all('x-mine'), ['mine $i']);
      }
    },
  );

  test('the URI is the one the request came with, whenever it is asked '
      'for', () async {
    final engine = await serve(
      (router) => router.get('/a/{b}', (request) async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        final uri = request.uri;
        return [
          '$uri',
          request.url,
          request.host,
          request.port,
          request.scheme,
          request.path,
          request.query,
          identical(uri, request.uri),
        ];
      }),
      middleware: (middleware) => middleware.prepend(
        FunctionalMiddleware((request, next) {
          request.headers.set('host', 'other.test');
          return next(request);
        }),
      ),
    );
    for (final (path, own) in [
      ('/a/b?c=d&c=e', '/a/b'),
      ('/a/b%20c?c=e', '/a/b%20c'),
    ]) {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}$path'),
      );
      request.headers.set('host', 'Shop.Test:81');
      expect(jsonDecode(await utf8.decodeStream(await request.close())), [
        'http://shop.test:81$path',
        'http://shop.test:81$own',
        'shop.test',
        81,
        'http',
        own,
        {'c': 'e'},
        true,
      ]);
    }
  });

  group('the log context has the ids of the start of the request', () {
    const given = '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01';
    const other = '00-11111111111111111111111111111111-2222222222222222-01';

    Future<(Map<String, Object?>, String?)> logged(
      String? sent,
      void Function(Headers headers) change,
    ) async {
      final memory = MemoryHandler();
      final logger = Logger(minimumLevel: .warning, handlers: [memory]);
      String? seen;
      String? id;
      final engine = await serve(
        (router) => router.get('/x', (request) async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          seen = request.traceContext?.traceId;
          id = request.id;
          request.defer(() => logger.warning('late'));
          return 'ok';
        }),
        logger: logger,
        middleware: (middleware) => middleware.prepend(
          FunctionalMiddleware((request, next) {
            change(request.headers);
            return next(request);
          }),
        ),
      );
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/x'),
      );
      if (sent != null) {
        request.headers.set('traceparent', sent);
      }
      await (await request.close()).drain<void>();
      await settled(engine);
      final context = memory.matching(.warning, 'late').single.context;
      expect(context['request_id'], id);
      return (context, seen);
    }

    test('whatever a middleware makes of the headers', () async {
      final (context, seen) = await logged(
        given,
        (headers) => headers.set('traceparent', other),
      );
      expect(context['trace_id'], '0af7651916cd43dd8448eb211c80319c');
      expect(context['parent_span_id'], 'b7ad6b7169203331');
      expect(context['span_id'], matches(r'^[0-9a-f]{16}$'));
      expect(seen, '0af7651916cd43dd8448eb211c80319c');
    });

    test('and no trace when none came', () async {
      final (context, seen) = await logged(
        null,
        (headers) => headers.set('traceparent', other),
      );
      expect(context.keys, isNot(contains('trace_id')));
      expect(seen, isNull);
    });
  });

  test('a LogContext keeps a copy of what it was given', () {
    final given = {'a': 1};
    final context = LogContext(given);
    given['a'] = 2;
    expect(context.values, {'a': 1});
    context.values['b'] = 3;
    expect(given, {'a': 2});
    expect(LogContext().values, isEmpty);
  });

  group('with a handler limit that the worker sets itself', () {
    const auto = ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      concurrency: HandlerConcurrency.auto(),
    );

    test('what a handler leaves behind has the scope of its request, and '
        'counts as no handler', () async {
      final seen = <String, (Scope?, String?, Object?)>{};
      void see(String where) => seen[where] = (
        Container.current.currentScope,
        Container.current.currentScope?.get<Request>()?.id,
        Container.current.currentScope?.get<LogContext>()?.values['by'],
      );
      final counts = <String, bool>{};
      void count(String where) =>
          counts[where] = ConnectionWaits.current != null;
      final left = Completer<void>();
      final session = Completer<void>();
      final log = Logger(handlers: []);
      final engine = await serve((router) {
        router
          ..get('/leaves', (request) async {
            log.withContext({'by': 'handler'});
            see('handler');
            count('handler');
            await Future<void>.delayed(Duration.zero);
            count('handler, later');
            await Container.current.runScoped('job', (_) async {
              await Future<void>.delayed(Duration.zero);
              count('a scope in the handler');
            });
            Timer(const Duration(milliseconds: 1), () => see('timer'));
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 1),
                () => see('future'),
              ),
            );
            request.defer(() async {
              see('deferred');
              count('deferred');
              await Future<void>.delayed(const Duration(milliseconds: 50));
              left.complete();
            });
            Stream<List<int>> body() async* {
              see('stream');
              count('stream');
              yield utf8.encode('a');
              await Future<void>.delayed(const Duration(milliseconds: 20));
              see('stream, later');
              yield utf8.encode('b');
            }

            return Response.stream(body(), contentType: 'text/plain');
          })
          ..ws('/socket', (socket, request) async {
            count('session');
            await socket.close();
            session.complete();
          });
      }, options: auto);
      expect(await get(engine, '/leaves'), 'ab');
      await left.future;
      final (scope, id, by) = seen['handler']!;
      expect(id, isNotNull);
      expect(by, 'handler');
      expect(seen.keys, containsAll(['timer', 'future', 'deferred', 'stream']));
      for (final MapEntry(key: where, :value) in seen.entries) {
        expect(value.$1, same(scope), reason: where);
        expect(value.$2, id, reason: where);
        expect(value.$3, by, reason: where);
      }
      expect(counts, {
        'handler': true,
        'handler, later': true,
        'a scope in the handler': true,
        'deferred': false,
        'stream': false,
      });
      if (testEngine == 'io' || onNativeCore) {
        final socket = await WebSocket.connect(
          'ws://127.0.0.1:${engine.port}/socket',
        );
        await session.future;
        await socket.close();
        expect(counts['session'], isFalse);
      }
    });

    test('a body that is still sent keeps nothing of the turn', () async {
      late WeakReference<ConnectionWaits> turn;
      final more = Completer<void>();
      final engine = await serve((router) {
        router
          ..get('/long', (_) {
            turn = WeakReference(ConnectionWaits.current!);
            Stream<List<int>> body() async* {
              yield utf8.encode('a');
              await more.future;
              yield utf8.encode('b');
            }

            return Response.stream(body(), contentType: 'text/plain');
          })
          ..get('/hello', (_) => 'ok');
      }, options: auto);
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/long'),
      );
      final body = StreamIterator(await request.close());
      expect(await body.moveNext(), isTrue);
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (turn.target != null && DateTime.now().isBefore(deadline)) {
        // Enough to fill the new space, and to have the old one looked at.
        for (var i = 0; i < 200; i++) {
          List<Object?>.filled(1 << 15, i);
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(engine.inFlight, 1);
      expect(turn.target, isNull);
      more.complete();
      while (await body.moveNext()) {}
      await settled(engine);
    });
  });

  group('the time limit of a route counts', () {
    const limit = Duration(seconds: 2);
    // Late requests are looked for once a second, from the first on: a limit
    // that counted [before] too would be found over within [long]. The work
    // itself is far from it, also on a machine that halts for a moment.
    const long = Duration(milliseconds: 1100);
    const before = Duration(milliseconds: 2200);
    const untimed = ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      requestTimeout: null,
    );

    test('not the time in line for a handler', () async {
      final engine = await serve(
        (router) => router
          ..get('/first', (_) => Future.delayed(before, () => 'first'))
          ..get(
            '/second',
            (_) => Future.delayed(long, () => 'second'),
          ).timeout(limit),
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          concurrency: HandlerConcurrency.fixed(1),
        ),
      );
      final first = get(engine, '/first');
      while (engine.inFlight == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await get(engine, '/second'), 'second');
      expect(await first, 'first');
    });

    test('not the time a middleware of every request waited', () async {
      final engine = await serve(
        (router) => router
            .get('/long', (_) => Future.delayed(long, () => 'long'))
            .timeout(limit),
        middleware: (middleware) => middleware.prepend(
          FunctionalMiddleware((request, next) async {
            await Future<void>.delayed(before);
            return next(request);
          }),
        ),
      );
      expect(await get(engine, '/long'), 'long');
    });

    test('not the time a middleware of every request took', () async {
      final engine = await serve(
        (router) => router
            .get('/long', (_) => Future.delayed(long, () => 'long'))
            .timeout(limit),
        middleware: (middleware) => middleware.prepend(
          FunctionalMiddleware((request, next) {
            sleep(before);
            return next(request);
          }),
        ),
      );
      expect(await get(engine, '/long'), 'long');
    });

    test('for a request that a handler serves itself, from then on', () async {
      late ServerEngine engine;
      engine = await serve(options: untimed, (router) {
        router
          ..get('/outer', (_) async {
            sleep(before);
            final inner = await engine.kernel.handle(
              Request.fake(path: '/inner'),
            );
            return '${inner.status}';
          })
          ..get(
            '/inner',
            (_) => Future.delayed(long, () => 'x'),
          ).timeout(limit);
      });
      expect(await get(engine, '/outer'), '200');
    });

    test('and ends one that takes too long', () async {
      final engine = await serve(
        (router) => router
            .get(
              '/late',
              (_) => Future.delayed(const Duration(seconds: 6), () => 'x'),
            )
            .timeout(limit),
      );
      final watch = Stopwatch()..start();
      expect(await get(engine, '/late'), contains('did not complete'));
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(watch.elapsed, greaterThanOrEqualTo(limit));
    });
  });

  test('Logger.writes says what log() does', () {
    for (final minimum in LogLevel.values) {
      for (final level in LogLevel.values) {
        final memory = MemoryHandler();
        final logger = Logger(minimumLevel: minimum, handlers: []);
        expect(logger.writes(level), isFalse);
        logger
          ..addHandler(memory)
          ..log(level, 'x');
        expect(logger.writes(level), memory.records.isNotEmpty);
      }
    }
  });
}
