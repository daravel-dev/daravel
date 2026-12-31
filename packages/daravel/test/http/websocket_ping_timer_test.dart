import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/websocket_counts.dart';

final class _FailingState implements ChannelState {
  @override
  Future<Object?> call(String op, Map<String, Object?> args) async =>
      throw StateError('The state is away.');
}

final class _QuietRelay implements BroadcastRelay {
  @override
  Future<void> start(void Function(String, String) deliver) async {}

  @override
  Future<void> send(String channel, String envelope) async {}

  @override
  Future<void> close() async {}
}

/// The ping timer of a WebSocket ends with the socket. `dart:io` leaves it
/// running after `close()` when the reader stopped as well (a `break` out
/// of `await for`), and it holds the process for up to two intervals after
/// the server has stopped.
void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  /// No other timer of the server has this length.
  const ping = Duration(seconds: 47);

  /// Runs [body] and returns the [ping] timers it started that still run.
  Future<int> pingTimersAfter(Future<void> Function() body) async {
    final timers = <Timer>[];
    await runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == ping) {
            timers.add(timer);
          }
          return timer;
        },
      ),
    );
    expect(timers, isNotEmpty, reason: 'the test sees the ping timers');
    return timers.where((timer) => timer.isActive).length;
  }

  Future<void> withServer(
    ApplicationBuilder Function(ApplicationBuilder app) configure,
    Future<void> Function(int port) body,
  ) async {
    final directory = Directory.systemTemp.createTempSync('daravel_ping_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final app = configure(
      Application.configure(basePath: directory.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'BROADCAST_CONNECTION': 'reverb',
            'REVERB_APP_ID': '42',
            'REVERB_APP_KEY': 'key',
            'REVERB_APP_SECRET': 'secret',
            'REVERB_APP_ACTIVITY_TIMEOUT': '${ping.inSeconds}',
            // The state fails: every subscription does.
            'REVERB_SCALING_ENABLED': 'true',
            'REVERB_SCALING_DRIVER': 'failing',
          })
          .withBroadcastScaling(
            'failing',
            (_, _, _) => (state: _FailingState(), relay: _QuietRelay()),
          )
          .withLogLevel(LogLevel.critical),
    ).create();
    await app.boot();
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    try {
      await body(engine.port!);
    } finally {
      await engine.stop();
      await app.shutdown();
    }
  }

  test('a socket whose handler stops reading and closes', () async {
    final running = await pingTimersAfter(
      () => withServer(
        (app) => app.withRouting(
          web: (router) => router.ws('/refuse', (socket, _) async {
            socket.pingInterval = ping;
            await for (final _ in socket) {
              await socket.close(4000, 'enough');
              break;
            }
            // Too late to start it again.
            socket.pingInterval = ping;
          }),
        ),
        (port) async {
          final client = await WebSocket.connect('ws://127.0.0.1:$port/refuse');
          client.add('hello');
          await client.drain<void>();
          await client.close();
          expect(client.closeCode, 4000);
        },
      ),
    );
    expect(running, 0);
  });

  test('a close with a code that is refused keeps the pings', () async {
    final interval = Completer<Duration?>();
    await withServer(
      (app) => app.withRouting(
        web: (router) => router.ws('/reserved', (socket, _) async {
          socket.pingInterval = ping;
          await socket.first;
          await expectLater(
            socket.close(1012, 'restart'),
            throwsA(isA<WebSocketException>()),
          );
          interval.complete(socket.pingInterval);
        }),
      ),
      (port) async {
        final client = await WebSocket.connect('ws://127.0.0.1:$port/reserved');
        client.add('hello');
        expect(await interval.future, ping);
        await client.close();
      },
    );
  });

  test('a Pusher client refused because the channel state fails', () async {
    final running = await pingTimersAfter(
      () => withServer((app) => app.withBroadcasting(), (port) async {
        final client = await WebSocket.connect('ws://127.0.0.1:$port/app/key');
        client.add(
          jsonEncode({
            'event': 'pusher:subscribe',
            'data': {'channel': 'news'},
          }),
        );
        await client.drain<void>();
        await client.close();
        expect(client.closeCode, 4100);
      }),
    );
    expect(running, 0);
  });
}
