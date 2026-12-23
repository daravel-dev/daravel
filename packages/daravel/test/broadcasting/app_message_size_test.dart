import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../http/support/websocket_counts.dart';

/// A provider that cannot list its applications, as one that reads a table.
final class _Lookup implements BroadcastAppProvider {
  static const large = BroadcastApp(
    id: '1',
    key: 'large',
    secret: 'secret',
    maxMessageSize: 65536,
  );
  static const small = BroadcastApp(
    id: '2',
    key: 'small',
    secret: 'secret',
    maxMessageSize: 500,
  );

  @override
  Future<BroadcastApp?> byId(String id) async =>
      [large, small].where((app) => app.id == id).firstOrNull;

  /// The keys asked for since the test began.
  final asked = <String>[];

  /// What the next lookup throws, as at a lost connection.
  Object? failOnce;

  @override
  Future<BroadcastApp?> byKey(String key) async {
    asked.add(key);
    if (failOnce case final failure?) {
      failOnce = null;
      throw failure;
    }
    return switch (key) {
      'large' => large,
      'small' => small,
      'broken' => throw StateError('the table cannot be read'),
      'refused' => throw const BroadcastAppRefused('its row cannot work'),
      _ => null,
    };
  }
}

void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  late Application app;
  late ServerEngine engine;
  late _Lookup lookup;

  setUp(() async {
    lookup = _Lookup();
    app =
        Application.configure(
              basePath: Directory.systemTemp
                  .createTempSync('daravel_message_size')
                  .path,
            )
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withBroadcasting(apps: lookup)
            .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 5),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.emergency),
    );
    await engine.start();
  });

  tearDown(() async {
    await engine.stop();
    await app.shutdown();
  });

  /// The events and the close code of a connection to [key] that sends a
  /// message of [bytes] and then a ping.
  Future<(List<Object?>, int?)> send(String key, int bytes) async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${engine.port}/app/$key?protocol=7',
    );
    final events = <Object?>[];
    socket
      ..add(jsonEncode({'event': 'client-x', 'data': 'x' * bytes}))
      ..add(jsonEncode({'event': 'pusher:ping', 'data': <String, Object?>{}}));
    await for (final message in socket.timeout(const Duration(seconds: 5))) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      final data = frame['event'] == 'pusher:error' ? frame['data'] : null;
      events.add(switch (data) {
        final String text => (jsonDecode(text) as Map)['code'],
        _ => frame['event'],
      });
      if (frame['event'] == 'pusher:pong') {
        break;
      }
    }
    final code = socket.closeCode;
    await socket.close();
    return (events, code);
  }

  test("a message up to the application's own max_message_size is taken, "
      'above REVERB_APP_MAX_MESSAGE_SIZE too', () async {
    final (events, code) = await send('large', 20000);
    expect(events, contains('pusher:pong'));
    expect(events, isNot(contains(4200)));
    expect(code, isNull);
  });

  test("a message above the application's own limit closes the connection "
      'with 1009', () async {
    final (events, code) = await send('large', 70000);
    expect(events, isNot(contains('pusher:pong')));
    expect(code, 1009);
  }, tags: 'security');

  test('an application with a smaller limit answers 4200 between it and '
      'REVERB_APP_MAX_MESSAGE_SIZE, and 1009 above', () async {
    expect((await send('small', 2000)).$1, containsAll([4200, 'pusher:pong']));
    expect((await send('small', 12000)).$2, 1009);
  }, tags: 'security');

  test('an unknown key and a provider that fails: closed as before', () async {
    expect((await send('nobody', 10)).$1, [4001]);
    final (events, code) = await send('broken', 10);
    expect(events, isEmpty);
    expect(code, 1011);
  });

  test('a lookup that fails refuses the connection, and the next one has the '
      "application's own limit", () async {
    lookup.failOnce = StateError('the connection was lost');
    final (events, code) = await send('large', 20000);
    expect(events, isEmpty);
    // The client connects again after it.
    expect(code, 1011);
    expect((await send('large', 20000)).$1, contains('pusher:pong'));
  });

  test('an application whose settings are refused closes with 4100', () async {
    final (events, code) = await send('refused', 10);
    expect(events, [4100]);
    expect(code, 4100);
  });

  test('the provider is asked once for each connection', () async {
    for (final key in ['large', 'nobody', 'broken', 'refused']) {
      lookup.asked.clear();
      await send(key, 10);
      expect(lookup.asked, [key]);
    }
  });
}
