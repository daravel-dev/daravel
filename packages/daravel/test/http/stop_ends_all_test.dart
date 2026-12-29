import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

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
        shutdownTimeout: const Duration(hours: 1000),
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

  Future<bool> isServed(int port) async {
    try {
      (await Socket.connect('127.0.0.1', port)).destroy();
      return true;
    } on SocketException {
      return false;
    }
  }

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
}
