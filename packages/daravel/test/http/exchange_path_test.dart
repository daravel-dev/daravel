// The transport interface is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

/// The way of a request through the engine on a transport, step by step and
/// in order: what is ready at once and what has to be waited for end alike.
void main() {
  late List<String> events;
  late MemoryHandler log;
  late ServerEngine engine;
  late _Transport transport;
  late Map<String, FutureOr<Object?> Function(Request request)> handlers;

  Future<void> serve({
    ServeOptions options = const ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      engine: 'steps',
      drainGrace: Duration.zero,
    ),
    bool terminates = false,
    List<Middleware> before = const [],
    FutureOr<void> Function(Request request)? prepare,
  }) async {
    transport = _Transport();
    log = MemoryHandler();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withHttpEngine('steps', (_) => transport)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withMiddleware((middleware) {
          if (terminates) {
            middleware.use([_Terminates(events)]);
          }
          if (before.isNotEmpty) {
            middleware.use(before);
          }
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            FutureOr<Object?> handle(Request request) {
              final scope = Container.current.currentScope!;
              scope.onDispose(() => events.add('disposed'));
              events.add('handler');
              return handlers[request.routeParams['name']]!(request);
            }

            router
              // Nothing to dispose of, which would be waited for.
              ..get('/plain', (_) => 'a')
              ..get('/plain-later', (_) async => 'a')
              ..get(
                '/limited/{name}',
                handle,
              ).timeout(const Duration(milliseconds: 40))
              ..get(
                '/swept/{name}',
                handle,
              ).timeout(const Duration(minutes: 10))
              ..get('/{name}', handle)
              ..post('/{name}', handle);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      prepare: prepare,
      logger: Logger(handlers: [log]),
    );
    await engine.start();
    addTearDown(engine.stop);
  }

  setUp(() {
    events = [];
    handlers = {};
  });

  _Exchange send(String path, {String method = 'GET', List<int>? body}) {
    final exchange = _Exchange(events, method, path, body: body);
    transport.onExchange(exchange);
    return exchange;
  }

  List<String> logged() => [
    for (final record in log.records)
      if (record.level.index >= LogLevel.warning.index)
        '${record.level.name}: ${record.message}',
  ];

  /// [path] in each of the ways [ways] end it, which must all leave the same
  /// [events], in the same order, and nothing in flight.
  Future<void> alike(
    Map<String, FutureOr<Object?> Function(Request request)> ways,
    Object? expected, {
    void Function(_Exchange exchange)? prepare,
    Object? logs = isEmpty,
  }) async {
    handlers = ways;
    for (final name in ways.keys) {
      events.clear();
      log.records.clear();
      final exchange = _Exchange(events, 'GET', '/$name');
      prepare?.call(exchange);
      transport.onExchange(exchange);
      await pumpEventQueue();
      expect(events, expected, reason: name);
      expect(logged(), logs, reason: name);
      expect(engine.inFlight, 0, reason: name);
    }
  }

  Future<T> later<T>(FutureOr<T> Function() body) async {
    await Future<void>.delayed(Duration.zero);
    return await body();
  }

  test('an answer', () async {
    await serve();
    await alike(
      {
        'ready': (_) => 'a',
        'a future that is ready': (_) => Future.value('a'),
        'one microtask': (_) async => 'a',
        'later': (_) => later(() => 'a'),
      },
      ['handler', 'respond 200 a', 'disposed'],
    );
  });

  test('a ready answer is given within the call of the transport', () async {
    await serve();
    handlers = {'ready': (_) => 'a'};
    send('/ready');
    expect(events, ['handler', 'respond 200 a']);
    expect(engine.inFlight, 0);
  });

  test('a ready answer leaves nothing to a future', () async {
    await serve();
    // What a future calls when it completes goes through the zone; the end
    // of the scope is left to the root's.
    Future<int> microtasksOf(String path) async {
      var count = 0;
      runZoned(
        () => send(path),
        zoneSpecification: ZoneSpecification(
          scheduleMicrotask: (self, parent, zone, body) {
            count++;
            parent.scheduleMicrotask(zone, body);
          },
        ),
      );
      await pumpEventQueue();
      return count;
    }

    expect(await microtasksOf('/plain-later'), greaterThan(0));
    expect(await microtasksOf('/plain'), 0);
    expect(events, ['respond 200 a', 'respond 200 a']);
  });

  test('an answer, with work after it', () async {
    await serve(terminates: true);
    FutureOr<Object?> work(Request request, FutureOr<Object?> answer) {
      request
        ..defer(() => events.add('deferred'))
        ..defer(() async {
          await Future<void>.delayed(Duration.zero);
          expect(Request.current, same(request));
          events.add('deferred later, ${engine.inFlight} in flight');
        })
        ..defer(() => throw StateError('one that fails'))
        ..defer(() => events.add('the last'));
      return answer;
    }

    await alike(
      {
        'ready': (request) => work(request, 'a'),
        'later': (request) => work(request, later(() => 'a')),
      },
      [
        'handler',
        'respond 200 a',
        'terminate 200',
        'deferred',
        'deferred later, 1 in flight',
        'the last',
        'disposed',
      ],
    );
  });

  test('a handler that throws', () async {
    await serve(terminates: true);
    await alike(
      {
        'ready': (_) => throw const HttpException(409, 'no'),
        'a future that failed': (_) =>
            Future<Object?>.error(const HttpException(409, 'no')),
        'later': (_) => later(() => throw const HttpException(409, 'no')),
      },
      ['handler', 'respond 409 {"message": "no"}', 'terminate 409', 'disposed'],
    );
  });

  test('a client that left: the write fails, at once or later', () async {
    await serve(terminates: true);
    for (final failure in _WriteFailure.values) {
      final before = engine.writeFailures;
      await alike(
        {'ready': (_) => 'a', 'later': (_) => later(() => 'a')},
        ['handler', 'respond 200 a', 'abort', 'terminate 200', 'disposed'],
        prepare: (exchange) => exchange.failure = failure,
        logs: [startsWith('warning: Failed to write response for request ')],
      );
      expect(engine.writeFailures, before + 2, reason: '$failure');
    }
  });

  test('a write that takes its time holds the request', () async {
    await serve(terminates: true);
    for (final name in ['ready', 'later']) {
      events.clear();
      handlers = {'ready': (_) => 'a', 'later': (_) => later(() => 'a')};
      final written = Completer<void>();
      transport.onExchange(
        _Exchange(events, 'GET', '/$name')..written = written.future,
      );
      await pumpEventQueue();
      expect(events, ['handler', 'respond 200 a'], reason: name);
      expect(engine.inFlight, 1);
      written.complete();
      await pumpEventQueue();
      expect(events.skip(2), ['terminate 200', 'disposed'], reason: name);
      expect(engine.inFlight, 0);
    }
  });

  test('a request past its time: answered, its work ends by itself', () async {
    await serve(terminates: true);
    final hold = Completer<void>();
    handlers = {
      'held': (_) async {
        await hold.future;
        events.add('work ended');
        return 'late';
      },
    };
    send('/limited/held');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(events, [
      'handler',
      startsWith('respond 503 '),
      'terminate 503',
      'disposed',
    ]);
    expect(engine.inFlight, 0);
    hold.complete();
    await pumpEventQueue();
    expect(events.last, 'work ended');
    expect(events.where((event) => event.startsWith('respond')), hasLength(1));
  });

  group('the scope', () {
    test('is there for microtasks of the handler', () async {
      await serve();
      void leave() => scheduleMicrotask(
        () => events.add('scope ${Container.current.currentScope!.disposed}'),
      );
      await alike(
        {
          'ready': (_) {
            leave();
            return 'a';
          },
        },
        ['handler', 'respond 200 a', 'scope false', 'disposed'],
      );
    });

    test('ends after a streamed body', () async {
      await serve();
      Stream<List<int>> body() async* {
        for (var i = 0; i < 2; i++) {
          await Future<void>.delayed(Duration.zero);
          yield utf8.encode('$i ${Container.current.currentScope!.disposed}');
        }
      }

      Response stream() => Response.stream(body(), contentType: 'text/plain');
      await alike(
        {'ready': (_) => stream(), 'later': (_) => later(stream)},
        [
          'handler',
          'respond 200 stream',
          'read 0 false',
          'read 1 false',
          'disposed',
        ],
      );
    });

    test('a failing disposer is logged, the others run', () async {
      await serve();
      FutureOr<Object?> fails(FutureOr<Object?> answer) {
        Container.current.currentScope!
          ..onDispose(() async {
            await Future<void>.delayed(Duration.zero);
            events.add('disposed later');
          })
          ..onDispose(() => throw StateError('disposer'));
        return answer;
      }

      await alike(
        {'ready': (_) => fails('a'), 'later': (_) => fails(later(() => 'a'))},
        ['handler', 'respond 200 a', 'disposed later', 'disposed'],
        logs: [startsWith('error: Uncaught asynchronous error in request ')],
      );
    });
  });

  test('a stray error of a handler is logged, the answer stays', () async {
    await serve();
    void stray() => unawaited(Future<void>.error(StateError('stray')));
    await alike(
      {
        'ready': (_) {
          stray();
          return 'a';
        },
        'later': (_) => later(() {
          stray();
          return 'a';
        }),
      },
      ['handler', 'respond 200 a', 'disposed'],
      logs: [startsWith('error: Uncaught asynchronous error in request ')],
    );
  });

  test('what the engine itself cannot do ends the exchange', () async {
    await serve();
    await alike(
      {'ready': (_) => 'a', 'later': (_) => later(() => 'a')},
      ['handler', 'respond 200 a', 'abort failed', 'disposed', 'abort'],
      prepare: (exchange) => exchange
        ..failure = _WriteFailure.later
        ..abortFailsOnce = true,
      logs: [
        startsWith('warning: Failed to write response for request '),
        startsWith('error: Request scope failed for '),
      ],
    );
  });

  test('a turn is given back by what answers, throws or waits', () async {
    await serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'steps',
        maxConcurrency: 1,
        drainGrace: Duration.zero,
      ),
    );
    final hold = Completer<void>();
    handlers = {
      'held': (_) async {
        await hold.future;
        return 'held';
      },
      'ready': (_) => 'ready',
      'throws': (_) => throw const HttpException(409, 'no'),
      'fails': (_) => later(() => throw const HttpException(409, 'no')),
    };
    send('/held');
    for (final name in ['ready', 'throws', 'fails', 'ready']) {
      send('/$name');
    }
    await pumpEventQueue();
    expect(events, ['handler']);
    expect(engine.waitingRequests, 4);
    hold.complete();
    await pumpEventQueue();
    expect(events.where((event) => event != 'disposed'), [
      'handler',
      'respond 200 held',
      'handler',
      'respond 200 ready',
      'handler',
      'respond 409 {"message": "no"}',
      'handler',
      'respond 409 {"message": "no"}',
      'handler',
      'respond 200 ready',
    ]);
    expect(engine.waitingRequests, 0);
    expect(engine.inFlight, 0);
    // The turn is free again for each that comes alone.
    for (final name in ['ready', 'throws', 'ready']) {
      events.clear();
      send('/$name');
      await pumpEventQueue();
      expect(events, ['handler', startsWith('respond '), 'disposed']);
    }
  });

  test('one sent away from the line gets a 503, and takes no turn', () async {
    await serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'steps',
        maxConcurrency: 1,
        maxQueueDelay: Duration(milliseconds: 40),
        drainGrace: Duration.zero,
      ),
    );
    var handled = 0;
    handlers = {
      'slow': (_) async {
        handled++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return 'slow';
      },
      'ready': (_) => 'ready',
    };
    const refusal = 'respond 503 {"message":"Service Unavailable"}';
    // More than one at a time can do, until the line has grown for a while:
    // those who wait too long are sent away then.
    final waited = <List<String>>[];
    var refusedAtOnce = 0;
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (!waited.any((own) => own.contains(refusal)) &&
        DateTime.now().isBefore(end)) {
      // Four at a time: where a timer fires with a tick of the clock (Windows)
      // the wait below is as long as the handler's.
      for (var n = 0; n < 4; n++) {
        final own = <String>[];
        transport.onExchange(_Exchange(own, 'GET', '/slow'));
        if (own.isEmpty) {
          waited.add(own);
        } else {
          refusedAtOnce++;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    while (engine.inFlight > 0 && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(engine.inFlight, 0);
    final away = waited.where((own) => own.single == refusal).length;
    expect(away, greaterThan(0));
    expect(
      waited.where((own) => own.single == 'respond 200 slow'),
      hasLength(waited.length - away),
    );
    expect(handled, waited.length - away);
    expect(engine.shedRequests, refusedAtOnce + away);
    expect(engine.waitingRequests, 0);
    // The turn is free: none of them took it along.
    events.clear();
    send('/ready');
    expect(events, ['handler', 'respond 200 ready']);
  });

  for (final (label, concurrency, number) in [
    ('a number', null, 1),
    ('auto', const HandlerConcurrency.auto(min: 1, max: 1), null),
  ]) {
    test('a failure that cannot even be logged gives its turn back, once, '
        '$label', () async {
      Never fail() {
        Container.current.currentScope!.put<LogContext>(
          LogContext.lazy(() => throw StateError('the log context')),
        );
        throw StateError('before the application');
      }

      await serve(
        options: ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          engine: 'steps',
          maxConcurrency: number,
          concurrency: concurrency,
          drainGrace: Duration.zero,
        ),
        prepare: (request) => switch (request.path) {
          '/fails' => fail(),
          '/fails-later' => later(fail),
          _ => null,
        },
      );
      final hold = Completer<void>();
      handlers = {
        'held': (_) async {
          await hold.future;
          return 'held';
        },
        'ready': (_) => 'ready',
      };
      for (final path in ['/fails', '/fails-later', '/fails']) {
        events.clear();
        log.records.clear();
        send(path);
        await pumpEventQueue();
        expect(events, ['abort'], reason: path);
        expect(logged(), [startsWith('error: Request scope failed for ')]);
        expect(engine.inFlight, 0, reason: path);
      }
      // There is one turn, and no more than one.
      events.clear();
      send('/held');
      send('/ready');
      await pumpEventQueue();
      expect(events, ['handler']);
      expect(engine.waitingRequests, 1);
      hold.complete();
      await pumpEventQueue();
      expect(events, contains('respond 200 ready'));
      expect(engine.inFlight, 0);
    });
  }

  test('a turn ends with the handler, not with the write', () async {
    await serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'steps',
        maxConcurrency: 1,
        drainGrace: Duration.zero,
      ),
    );
    handlers = {'ready': (_) => 'a', 'later': (_) => later(() => 'a')};
    for (final name in handlers.keys) {
      events.clear();
      final written = Completer<void>();
      transport.onExchange(
        _Exchange(events, 'GET', '/$name')..written = written.future,
      );
      await pumpEventQueue();
      expect(events, ['handler', 'respond 200 a'], reason: name);
      send('/ready');
      expect(events.skip(2), ['handler', 'respond 200 a'], reason: name);
      written.complete();
      await pumpEventQueue();
      expect(engine.inFlight, 0);
    }
  });

  test('a stop waits for the work after the answer', () async {
    await serve();
    final hold = Completer<void>();
    handlers = {
      'ready': (request) {
        request.defer(() => hold.future);
        return 'a';
      },
    };
    send('/ready');
    await pumpEventQueue();
    expect(events, ['handler', 'respond 200 a']);
    final stopped = engine.stop().then((_) => events.add('stopped'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(events, hasLength(2));
    hold.complete();
    await stopped;
    expect(events, containsAll(<String>['disposed', 'stopped']));
  });

  test('a body over its limit is let go of before the work after', () async {
    await serve(
      terminates: true,
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'steps',
        maxBodyBytes: 4,
        drainGrace: Duration.zero,
      ),
    );
    handlers = {'reads': (request) => request.bytes()};
    final arriving = StreamController<List<int>>(
      onCancel: () => events.add('let go'),
    );
    addTearDown(arriving.close);
    transport.onExchange(
      _Exchange(events, 'POST', '/reads', bodyStream: arriving.stream),
    );
    arriving.add(utf8.encode('12345'));
    await pumpEventQueue();
    expect(events, [
      'handler',
      startsWith('respond 413 '),
      'let go',
      'terminate 413',
      'disposed',
    ]);
    expect(engine.inFlight, 0);
  });

  test('a body nobody read is let go of, the request ends', () async {
    await serve();
    handlers = {'ready': (_) => 'a', 'later': (_) => later(() => 'a')};
    for (final name in handlers.keys) {
      events.clear();
      send('/$name', method: 'POST', body: utf8.encode('{"a":1}'));
      await pumpEventQueue();
      expect(events, ['handler', 'respond 200 a', 'disposed'], reason: name);
    }
  });

  group('by a clock that only the test moves,', () {
    const start = 1000000000;
    void at(Duration time) => ServeClock.heldAt = start + time.inMicroseconds;
    setUp(() => at(Duration.zero));
    tearDown(() => ServeClock.heldAt = null);

    test('the timeout of a route is counted from where it begins, not from '
        'when the request came', () async {
      await serve(before: [_Before(() => at(const Duration(minutes: 4)))]);
      final work = Completer<String>();
      handlers = {'work': (_) => work.future};
      // It comes at 0, and its 10 minutes begin at 4.
      send('/swept/work');
      await pumpEventQueue();
      at(const Duration(minutes: 14) - const Duration(microseconds: 1));
      engine.kernel.expirePassed();
      await pumpEventQueue();
      expect(events, ['handler']);

      at(const Duration(minutes: 14));
      engine.kernel.expirePassed();
      await pumpEventQueue();
      expect(events, ['handler', startsWith('respond 503 '), 'disposed']);
      work.complete('a');
    });

    test('whether maintenance mode is due for a look goes by the time it is '
        'asked, not by when the request came', () async {
      final folder = Directory.systemTemp.createTempSync('daravel_due');
      addTearDown(() => folder.deleteSync(recursive: true));
      final mode = MaintenanceMode('${folder.path}/down');
      var asked = Duration.zero;
      await serve(
        before: [
          _Before(() => at(asked)),
          PreventRequestsDuringMaintenance(mode),
        ],
      );
      handlers = {'ready': (_) => 'a'};
      send('/ready');
      await pumpEventQueue();
      expect(events, contains('respond 200 a'));

      mode.activate();
      events.clear();
      // It comes within the second after the last look, which is over once
      // the middleware before lets it on.
      at(const Duration(milliseconds: 999));
      asked = const Duration(seconds: 1);
      send('/ready');
      await pumpEventQueue();
      expect(events, contains(startsWith('respond 503 ')));
    });
  });
}

/// Runs [work] before the rest of the way, without a wait.
final class _Before implements Middleware {
  const _Before(this.work);

  final void Function() work;

  @override
  Future<Response> handle(Request request, Next next) {
    work();
    return next(request);
  }
}

final class _Terminates implements TerminableMiddleware {
  const _Terminates(this.events);

  final List<String> events;

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  Future<void> terminate(Request request, Response response) async {
    events.add('terminate ${response.status}');
  }
}

enum _WriteFailure { atOnce, later }

final class _Transport implements ServerTransport, ServerTransportListener {
  late void Function(ServerTransportExchange exchange) onExchange;

  @override
  ServerTransportInfo get info => const ServerTransportInfo(
    package: 'steps',
    version: '1.0.0',
    backend: 'none',
    backendVersion: '0',
    platform: 'test',
  );

  @override
  Future<String?> unavailableReason() async => null;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) async {
    this.onExchange = onExchange;
    return this;
  }

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  Future<void> close() async {}

  @override
  Future<void> forceClose() async {}
}

/// Tells [events] what becomes of it.
final class _Exchange implements ServerTransportExchange {
  _Exchange(
    this.events,
    this.method,
    String target, {
    this.body,
    this.bodyStream,
  }) : target = Uri(path: target);

  final List<String> events;
  _WriteFailure? failure;
  bool abortFailsOnce = false;
  Future<void>? written;

  @override
  final String method;
  @override
  final Uri target;
  @override
  final Headers headers = Headers({'host': 'localhost'});
  @override
  String get remoteAddress => '127.0.0.1';
  @override
  String get protocolVersion => '1.1';
  @override
  final List<int>? body;
  @override
  final Stream<List<int>>? bodyStream;

  @override
  Future<void> respond(ServerTransportResponse answer) {
    final text = switch (answer.bytes) {
      final bytes? => utf8.decode(bytes).replaceAll(RegExp(r'\n *'), ''),
      null => 'stream',
    };
    events.add('respond ${answer.status} $text');
    const gone = SocketException('peer gone');
    return switch (failure) {
      _WriteFailure.atOnce => throw gone,
      _WriteFailure.later => Future.error(gone),
      null => switch (answer.stream) {
        final stream? => stream.forEach(
          (bytes) => events.add('read ${utf8.decode(bytes)}'),
        ),
        null => written ?? ServerTransportExchange.written,
      },
    };
  }

  @override
  void abort() {
    if (abortFailsOnce) {
      abortFailsOnce = false;
      events.add('abort failed');
      throw StateError('abort');
    }
    events.add('abort');
  }
}
