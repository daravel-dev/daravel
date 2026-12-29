@TestOn('vm')
library;

import 'dart:async';

import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:test/test.dart';

import 'fake_pusher.dart';

/// One subscription per channel and connection, and none that is lost
/// without a word: joined from a listener, refused, left while on its way.
void main() {
  late FakePusher server;
  final clients = <Echo>[];

  setUp(() async => server = await FakePusher.start());

  tearDown(() async {
    for (final echo in clients) {
      await echo.disconnect();
    }
    clients.clear();
    await server.close();
  });

  Echo echo({
    EchoAuth? auth,
    Duration activity = const Duration(seconds: 120),
    Duration pong = const Duration(seconds: 30),
    Duration base = const Duration(milliseconds: 20),
    Duration max = const Duration(milliseconds: 200),
  }) {
    final client = Echo.reverb(
      key: 'app-key',
      host: server.host,
      auth: auth,
      activityTimeout: activity,
      pongTimeout: pong,
      reconnectBase: base,
      reconnectMax: max,
      autoConnect: false,
    );
    clients.add(client);
    return client;
  }

  Future<void> until(bool Function() done, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Never: $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 150));

  int subscribes(String channel) => server.received
      .where(
        (f) =>
            f['event'] == 'pusher:subscribe' &&
            (f['data']! as Map<String, Object?>)['channel'] == channel,
      )
      .length;

  test('a channel joined by a listener of `connected` is subscribed '
      'once', () async {
    final asked = <String>[];
    final client = echo(
      auth: EchoAuth.custom((_, channel) {
        asked.add(channel);
        return {'auth': 'key:signature'};
      }),
    );
    var told = 0;
    client
      ..onConnectionStateChange.listen((state) {
        if (state == EchoConnectionState.connected) {
          client.private('orders.7').subscribedTo(() => told++);
        }
      })
      ..channel('news')
      ..connect();
    await until(() => told > 0, 'subscribed');
    await settle();
    expect(asked, ['private-orders.7']);
    expect(subscribes('private-orders.7'), 1);
    expect(subscribes('news'), 1);
    expect(told, 1);

    // On the next connection it is there before the state changes.
    await server.drop();
    await until(() => told > 2, 'subscribed again');
    await settle();
    expect(subscribes('private-orders.7'), 2);
    expect(asked, hasLength(2));
  });
}
