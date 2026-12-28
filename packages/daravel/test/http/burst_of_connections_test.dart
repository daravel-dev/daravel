import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Clients that each open a connection of their own, at a worker whose
/// handlers compute: the requests wait where no handler has begun, for the
/// event loop. The clients live in an isolate of their own.
void main() {
  late int port;
  late ServerEngine engine;
  late MemoryHandler log;
  late File sent;

  /// How long the machine kept the worker from its work, while it had some.
  late Duration heldUp;

  setUp(() async {
    final directory = Directory.systemTemp.createTempSync('daravel_burst');
    addTearDown(() => directory.deleteSync(recursive: true));
    heldUp = Duration.zero;
    sent = File('${directory.path}/sent');
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/work', (request) {
              final clock = Stopwatch()..start();
              while (clock.elapsedMicroseconds < _work.inMicroseconds) {}
              heldUp += clock.elapsed - _work;
              return 'done';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: Duration(milliseconds: 500),
        concurrency: HandlerConcurrency.auto(),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(engine.stop);
    port = engine.port!;
  });

  test('a burst is taken in as fast as its requests are read: no timer is '
      'waited for', () async {
    late ServerEngine engine;
    // A timer of a few milliseconds never fires here.
    await runZoned(
      () async {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withRouting(
              apiPrefix: '',
              api: (router) => router.get('/work', (_) => 'done'),
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        engine = ServerEngine(
          app,
          const ServeOptions(port: 0, handleSignals: false),
          kernel: app.kernel,
          logger: Logger(minimumLevel: LogLevel.critical),
        );
        await engine.start();
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, run) => parent.createTimer(
          zone,
          delay > Duration.zero && delay < const Duration(milliseconds: 5)
              ? const Duration(hours: 1)
              : delay,
          run,
        ),
      ),
    );
    addTearDown(() => engine.stop(force: true));
    final all = await _elsewhere(engine.port!, 100, null);
    expect(all.map((one) => one.status), everyElement(200));
  });

  test('a burst that a quiet worker needs more than HTTP_MAX_QUEUE_DELAY for '
      'is answered whole', () async {
    for (var round = 1; ; round++) {
      heldUp = Duration.zero;
      final before = engine.shedRequests;
      // A second of work at once: the event loop stands still until every
      // client has sent its request, so that all of them wait in the kernel
      // (of macOS, which lets no more than 128 wait to be accepted).
      // Not in a handler: how long they take to connect is the machine's, and
      // would count as time that the worker is behind.
      final answers = _elsewhere(port, 100, sent.path);
      final waited = Stopwatch()..start();
      while (!sent.existsSync()) {
        if (waited.elapsed > const Duration(seconds: 15)) {
          fail('Not all have sent their request.');
        }
        sleep(const Duration(milliseconds: 1));
      }
      final all = await answers;
      if (engine.shedRequests > before &&
          heldUp > const Duration(milliseconds: 10) &&
          round < 5) {
        // The worker was no quiet one: others had its processor.
        sent.deleteSync();
        continue;
      }
      expect(
        {for (final one in all) one.status},
        {200},
        reason: log.records.map((record) => record.message).join('\n'),
      );
      // It was more than that, or the test says nothing.
      expect(all.map((one) => one.ms).reduce(max), greaterThan(800));
      expect(engine.shedRequests, before);
      return;
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}

const Duration _work = Duration(milliseconds: 10);

Future<List<({int status, int ms})>> _elsewhere(
  int port,
  int clients,
  String? sent,
) =>
    Isolate.run(() => _clients(port, clients, sent == null ? null : File(sent)))
        .timeout(const Duration(seconds: 20));

Future<List<({int status, int ms})>> _clients(
  int port,
  int clients,
  File? sent,
) async {
  final clock = Stopwatch()..start();
  Future<Socket> ask(String path) async {
    // Closed by answer.
    // ignore: close_sinks
    final socket = await Socket.connect('127.0.0.1', port);
    socket.write('GET $path HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n');
    await socket.flush();
    return socket;
  }

  Future<({int status, int ms})> answer(Socket socket) async {
    final head = String.fromCharCodes(await socket.first);
    socket.destroy();
    return (
      status: int.parse(head.split(' ')[1]),
      ms: clock.elapsedMilliseconds,
    );
  }

  // Closed by answer.
  // ignore: close_sinks
  final first = await ask('/work');
  await Future<void>.delayed(const Duration(milliseconds: 30));
  final sockets = await Future.wait([
    for (var n = 0; n < clients; n++) ask('/work'),
  ]);
  clock.reset();
  sent?.createSync();
  return Future.wait([
    for (final socket in [first, ...sockets]) answer(socket),
  ]);
}
