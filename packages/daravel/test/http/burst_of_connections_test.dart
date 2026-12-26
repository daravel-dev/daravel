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

  setUp(() async {
    final directory = Directory.systemTemp.createTempSync('daravel_burst');
    addTearDown(() => directory.deleteSync(recursive: true));
    sent = File('${directory.path}/sent');
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            // Holds the event loop until every client has sent its request,
            // so that all of them wait in the kernel.
            router.get('/hold', (request) {
              final clock = Stopwatch()..start();
              while (!sent.existsSync() && clock.elapsedMilliseconds < 400) {}
              return 'held';
            });
            router.get('/work', (request) {
              final clock = Stopwatch()..start();
              while (clock.elapsedMicroseconds < _workUs) {}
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
    // 1.2 seconds of work at once.
    final all = await _elsewhere(port, 150, sent.path);
    expect(
      {for (final one in all) one.status},
      {200},
      reason: log.records.map((record) => record.message).join('\n'),
    );
    // It was more than that, or the test says nothing.
    expect(all.map((one) => one.ms).reduce(max), greaterThan(800));
    expect(engine.shedRequests, 0);
  });
}

const int _workUs = 10000;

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
  final hold = await ask(sent == null ? '/work' : '/hold');
  await Future<void>.delayed(const Duration(milliseconds: 30));
  final sockets = await Future.wait([
    for (var n = 0; n < clients; n++) ask('/work'),
  ]);
  sent?.createSync();
  return Future.wait([
    for (final socket in [hold, ...sockets]) answer(socket),
  ]);
}
