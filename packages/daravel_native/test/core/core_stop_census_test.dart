// What the core tells of its connections when the server stops
// ([ServerEngine.stopCensus]), against what the clients saw.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

void main() {
  if (testCore() == null) {
    test('the census', () {}, skip: 'No library of the core here.');
    return;
  }

  late ServerEngine engine;
  late List<Completer<void>> held;
  setUp(() => held = []);

  Future<int> serve({
    Duration shutdownTimeout = const Duration(seconds: 5),
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HTTP_NATIVE_BACKEND': 'core',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/ping', (_) => 'pong')
            ..get('/hold', (_) async {
              final hold = Completer<void>();
              held.add(hold);
              await hold.future;
              return 'held';
            })
            ..ws('/ws', (socket, _) => socket.add('hello')),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
        drainGrace: const Duration(milliseconds: 200),
        shutdownTimeout: shutdownTimeout,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: const []),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    expect(engine.engineName, 'native');
    return engine.port!;
  }

  Future<List<_Client>> clients(int port, int count, [String? path]) async {
    final all = <_Client>[];
    for (var n = 0; n < count; n++) {
      final client = _Client(await Socket.connect('127.0.0.1', port));
      addTearDown(client.socket.destroy);
      if (path != null) {
        client.ask(path);
      }
      all.add(client);
    }
    return all;
  }

  Future<void> until(bool Function() isSo) async {
    while (!isSo()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Map<String, Object?> said() =>
      engine.stopCensus!.toJson()..remove('elapsed_ms');

  const unknown = {
    'engine': 'native',
    'accepted': 'unknown',
    'idle_closed': 'unknown',
    'gone': 'unknown',
    'dropped_waiting': 'unknown',
    'dropped_unread': 'unknown',
    'write_failed': 'unknown',
  };

  test('what was open, idle ones and WebSockets too, and who was '
      'answered', () async {
    final port = await serve();
    final idle = await clients(port, 4, '/ping');
    await until(() => idle.every((client) => client.answers == 1));
    final slow = await clients(port, 3, '/hold');
    await until(() => held.length == 3);
    final socket = await WebSocket.connect('ws://127.0.0.1:$port/ws');
    addTearDown(() => socket.close());
    socket.listen(null);
    await until(() => engine.openWebSockets == 1);
    final stopping = engine.stop();
    // One of the idle ones asks once more, and is answered for the last time.
    idle.first.ask('/ping');
    for (final hold in held) {
      hold.complete();
    }
    await stopping;
    await until(() => [...idle, ...slow].every((client) => client.isEnded));
    expect(idle.first.answers, 2);
    expect(slow.map((client) => client.answers), everyElement(1));
    expect(said(), {
      ...unknown,
      'timed_out': false,
      'open': 8,
      'answered': 4,
      'refused': 0,
      'upgraded': 1,
      'dropped_handling': 0,
      'unresolved': 0,
    });
    expect(engine.stopCensus!.hasLosses, isFalse);
  });

  for (final isForced in [true, false]) {
    test('${isForced ? 'a forced stop' : 'SHUTDOWN_TIMEOUT'} says how many '
        'handlers it cut off', () async {
      final port = await serve(
        shutdownTimeout: const Duration(milliseconds: 500),
      );
      final cut = await clients(port, 3, '/hold');
      await until(() => held.length == 3);
      // It left before: nobody was cut off there. (One that only closes may
      // read yet, for all that the server knows.)
      if (Platform.isLinux) {
        cut.first.reset();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final left = Platform.isLinux ? 2 : 3;
      await engine.stop(force: isForced);
      expect(said(), {
        ...unknown,
        'timed_out': !isForced,
        'open': left,
        'answered': 0,
        'refused': 0,
        'upgraded': 0,
        'dropped_handling': left,
        'unresolved': 0,
      });
      expect(engine.stopCensus!.hasLosses, isTrue);
      await until(() => cut.every((client) => client.isEnded));
      expect(cut.map((client) => client.answers), everyElement(0));
      for (final hold in held) {
        hold.complete();
      }
    });
  }
}

final class _Client {
  _Client(this.socket) {
    socket
      ..listen(_bytes.addAll, onDone: _end, onError: (_) => _end())
      ..done.ignore();
  }

  final Socket socket;
  final List<int> _bytes = [];
  bool isEnded = false;

  /// Closes it with a reset, on Linux: `SO_LINGER` of no time.
  void reset() =>
      (socket..setRawOption(
            RawSocketOption(
              1,
              13,
              Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
            ),
          ))
          .destroy();

  void _end() {
    isEnded = true;
    socket.destroy();
  }

  void ask(String path) =>
      socket.write('GET $path HTTP/1.1\r\nHost: x\r\n\r\n');

  int get answers => 'HTTP/1.1 200'.allMatches(latin1.decode(_bytes)).length;
}
