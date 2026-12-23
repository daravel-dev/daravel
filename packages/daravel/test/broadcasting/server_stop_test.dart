import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// How long the release of an application waits for the connections of its
/// broadcasting server, with a shared state whose `leave` takes as long as a
/// test says.
void main() {
  late Directory dir;
  late Application app;
  late _State state;
  late Stopwatch sinceStop;

  /// When the release came to what closes Redis.
  Duration? closing;
  final sockets = <WebSocket>[];

  Future<void> boot({String shutdownTimeout = '30s'}) async {
    dir = Directory.systemTemp.createTempSync('daravel_server_stop_');
    state = _State();
    sinceStop = Stopwatch();
    closing = null;
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'REVERB_APP_ID': '1',
          'REVERB_APP_KEY': 'key',
          'REVERB_APP_SECRET': 'secret',
          'REVERB_DRAIN_SPREAD': '0',
          'REVERB_SCALING_ENABLED': 'true',
          'REVERB_SCALING_DRIVER': 'test',
          // What an engine of the caller's own does not go by.
          'SHUTDOWN_TIMEOUT': shutdownTimeout,
        })
        .withBroadcasting()
        .withBroadcastScaling(
          'test',
          (_, _, _) => (state: state, relay: _Relay()),
        )
        .withShutdown((_) async {
          closing = sinceStop.elapsed;
          state.closed = true;
        }, phase: ShutdownPhase.close)
        .create();
    await app.boot();
  }

  tearDown(() async {
    state.leaves.complete();
    for (final socket in sockets) {
      await socket.close();
    }
    sockets.clear();
    await app.shutdown();
    await deleteTempDirectory(dir);
  });

  Future<ServerEngine> serve(Duration shutdownTimeout) async {
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: shutdownTimeout,
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    addTearDown(engine.stop);
    await engine.start();
    return engine;
  }

  /// A client on channel `news`.
  Future<void> subscribe(ServerEngine engine) async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${engine.port}/app/key?protocol=7',
    );
    sockets.add(socket);
    final subscribed = Completer<void>();
    socket.listen((message) {
      if ('$message'.contains('subscription_succeeded')) {
        subscribed.complete();
      }
    });
    socket.add(
      jsonEncode({
        'event': 'pusher:subscribe',
        'data': {'channel': 'news'},
      }),
    );
    await subscribed.future.timeout(const Duration(seconds: 10));
  }

  test('a leave that hangs leaves half of the timeout of the server that '
      'stopped to the rest of the release', () async {
    await boot();
    final engine = await serve(const Duration(seconds: 4));
    await subscribe(engine);
    sinceStop.start();
    await engine.stop();
    await app.shutdown().timeout(const Duration(seconds: 20));
    expect(state.leaving, 1);
    expect(closing, greaterThan(const Duration(milliseconds: 1900)));
    expect(closing, lessThan(const Duration(milliseconds: 3500)));
  });

  test('the connections of a server that still runs are not waited '
      'for', () async {
    await boot();
    await subscribe(await serve(const Duration(seconds: 30)));
    sinceStop.start();
    await app.shutdown().timeout(const Duration(seconds: 10));
    expect(closing, isNotNull);
    expect(state.leaving, 0, reason: 'nobody told it to go');
  });

  test('those of a second server have its time, however long ago the first '
      'one stopped', () async {
    await boot(shutdownTimeout: '2s');
    await (await serve(const Duration(seconds: 2))).stop();
    final second = await serve(const Duration(seconds: 10));
    await subscribe(second);
    await Future<void>.delayed(const Duration(seconds: 2));
    Timer(const Duration(seconds: 1), state.leaves.complete);
    await second.stop();
    await app.shutdown().timeout(const Duration(seconds: 20));
    expect(state.leftWhileOpen, 1);
    state.leaves = Completer(); // for the tear-down
  });
}

/// A state whose leaves end with [leaves].
final class _State implements ChannelState {
  Completer<void> leaves = Completer();
  int leaving = 0;
  int leftWhileOpen = 0;
  bool closed = false;

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    if (op != 'leave') {
      return const <String, Object?>{'added': false};
    }
    leaving++;
    await leaves.future;
    if (!closed) {
      leftWhileOpen++;
    }
    return const <String, Object?>{};
  }
}

final class _Relay implements BroadcastRelay {
  @override
  Future<void> start(void Function(String, String) deliver) async {}

  @override
  Future<void> send(String channel, String envelope) async {}

  @override
  Future<void> close() async {}
}
