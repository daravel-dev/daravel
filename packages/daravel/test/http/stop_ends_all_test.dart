import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// What a stop has to end whatever else fails or waits: the port, the
/// WebSockets, the timers and the requests in line.
void main() {
  late Completer<void> hold;
  late MemoryHandler log;
  late List<WebSocket> sessions;

  Future<ServerEngine> make({
    Duration? drainSpread,
    HandlerConcurrency? concurrency,
    int? maxConcurrency,
    int port = 0,
    void Function(int limit)? onHandlerLimit,
  }) async {
    hold = Completer<void>();
    sessions = [];
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/ok', (request) => 'ok');
            router.get('/hold', (request) async {
              await hold.future;
              return 'held';
            });
            router.ws('/socket', (socket, request) {
              sessions.add(socket);
              socket.listen((_) {});
            }, drainSpread: drainSpread);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        shared: false,
        handleSignals: false,
        drainGrace: Duration.zero,
        shutdownTimeout: const Duration(days: 36500000),
        concurrency: concurrency,
        maxConcurrency: maxConcurrency,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
      onHandlerLimit: onHandlerLimit,
    );
    addTearDown(() {
      if (!hold.isCompleted) {
        hold.complete();
      }
      return engine.stop(force: true);
    });
    return engine;
  }

  Future<void> waitFor(bool Function() condition, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('$what within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<bool> isServed(int port) async {
    try {
      (await Socket.connect('127.0.0.1', port)).destroy();
      return true;
    } on SocketException {
      return false;
    }
  }

  group('a second start', () {
    test('while the first binds is refused, and a stop leaves no port '
        'open', () async {
      final engine = await make();
      // A port of its own for each, if both bind.
      final first = engine.start();
      final second = engine.start();
      await expectLater(second, throwsStateError);
      await first;
      final port = engine.port!;
      expect(await isServed(port), isTrue);
      await engine.stop();
      expect(await isServed(port), isFalse);
    });

    test('may come after one that could not bind', () async {
      final taken = await ServerSocket.bind('127.0.0.1', 0);
      final engine = await make(port: taken.port);
      await expectLater(engine.start(), throwsA(isA<SocketException>()));
      await taken.close();
      await engine.start();
      expect(await isServed(engine.port!), isTrue);
    });
  });

  test('a listener of the handler limit that throws keeps no stop from '
      'closing the port', () async {
    var calls = 0;
    final engine = await make(
      concurrency: const HandlerConcurrency.auto(),
      onHandlerLimit: (_) {
        if (++calls == 2) {
          throw StateError('no metrics');
        }
      },
    );
    await engine.start();
    final port = engine.port!;
    await engine.stop();
    expect(calls, 2);
    expect(await isServed(port), isFalse);
    expect(
      log.records.where((it) => it.message.contains('no metrics')),
      hasLength(1),
    );
  });

  test(
    'a forced stop lets nobody wait for a handler that never ends',
    () async {
      final engine = await make(maxConcurrency: 1);
      await engine.start();
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      void ask(String path) => unawaited(
        client
            .get('127.0.0.1', engine.port!, path)
            .then((request) => request.close())
            .then<void>((_) {}, onError: (Object _) {}),
      );
      ask('/hold');
      await waitFor(() => engine.inFlight == 1, 'the first is held');
      ask('/ok');
      ask('/ok');
      await waitFor(() => engine.waitingRequests == 2, 'two are in line');
      await engine.stop(force: true);
      expect(engine.waitingRequests, 0);
      await waitFor(() => engine.inFlight == 1, 'the two have left');
      expect(engine.shedRequests, 0);
    },
  );

  group('a WebSocket with a drain spread', () {
    /// Longer than any that is not for the spread.
    const longTimer = Duration(seconds: 10);

    /// The timers for the spread that the stop has started.
    late List<Timer> timers;
    Future<void> stop(ServerEngine engine, {bool force = false}) => runZoned(
      () => engine.stop(force: force),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) {
          final timer = parent.createTimer(
            zone,
            // The end of the spread, whatever is drawn.
            duration > longTimer ? const Duration(hours: 1) : duration,
            f,
          );
          if (duration > longTimer) {
            timers.add(timer);
          }
          return timer;
        },
      ),
    );

    Future<(ServerEngine, WebSocket)> connected() async {
      timers = [];
      // So long that no draw is a short timer.
      final engine = await make(drainSpread: const Duration(days: 36500000));
      await engine.start();
      final client = await WebSocket.connect(
        'ws://127.0.0.1:${engine.port}/socket',
      );
      addTearDown(client.close);
      await waitFor(() => engine.openWebSockets == 1, 'it is open');
      return (engine, client);
    }

    Future<void> isSentAway(ServerEngine engine, WebSocket client) async {
      await client.drain<void>().timeout(const Duration(seconds: 5));
      expect(client.closeCode, WebSocketStatus.goingAway);
      await waitFor(() => engine.openWebSockets == 0, 'the session ends');
      expect(timers.where((it) => it.isActive), isEmpty);
    }

    test('is closed at once by a forced stop', () async {
      if (dartIoOnly('relic_native does not serve WebSockets')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (engine, client) = await connected();
      await stop(engine, force: true);
      await isSentAway(engine, client);
    });

    test('is closed at once by a forced stop that ends an earlier '
        'one', () async {
      if (dartIoOnly('relic_native does not serve WebSockets')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (engine, client) = await connected();
      await stop(engine);
      expect(engine.openWebSockets, 1);
      await stop(engine, force: true);
      await isSentAway(engine, client);
    });

    test('leaves no timer behind when it closes before its time', () async {
      if (dartIoOnly('relic_native does not serve WebSockets')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (engine, client) = await connected();
      await stop(engine);
      expect(timers.where((it) => it.isActive), isNotEmpty);
      await client.close();
      await waitFor(() => engine.openWebSockets == 0, 'the session ends');
      expect(timers.where((it) => it.isActive), isEmpty);
    });
  });
}
