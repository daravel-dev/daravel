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

  for (final again in [false, true]) {
    test('disconnect()${again ? ' and connect()' : ''} from a listener of '
        '`connected`: no timer of that connection is left', () async {
      // Every timer armed in this zone, with how long it was to run.
      final timers = <(Timer, Duration)>[];
      late final Echo client;
      final states = <EchoConnectionState>[];
      runZoned(
        () {
          client = echo(activity: const Duration(milliseconds: 7077));
          client.onConnectionStateChange.listen((state) {
            states.add(state);
            if (state == EchoConnectionState.connected &&
                server.connections.length == 1) {
              unawaited(client.disconnect());
              if (again) {
                client.connect();
              }
            }
          });
          client
            ..channel('news')
            ..connect();
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add((timer, duration));
            return timer;
          },
        ),
      );
      await until(
        () => states.contains(EchoConnectionState.disconnected),
        'disconnected',
      );
      expect(
        [
          for (final (timer, duration) in timers)
            if (timer.isActive && duration.inMilliseconds == 7077) duration,
        ],
        isEmpty,
        reason: 'the ping of a connection that is closed',
      );
      await until(
        () =>
            client.connectionState ==
            (again
                ? EchoConnectionState.connected
                : EchoConnectionState.disconnected),
        'the last word of the application',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(server.connections, hasLength(again ? 2 : 1));
      expect(subscribes('news'), again ? 1 : 0);
    });
  }

  test('a channel whose authorization failed is asked for again when the '
      'application asks for it again', () async {
    var token = 'old';
    final asked = <String>[];
    final client = echo(
      auth: EchoAuth.custom((_, channel) async {
        asked.add(token);
        if (token == 'old') {
          throw EchoAuthException(channel, 401);
        }
        return {'auth': 'key:signature'};
      }),
    )..connect();
    await until(() => client.socketId != null, 'connected');
    final errors = <Object>[];
    final heard = <Map<String, Object?>>[];
    final channel = client.private('orders.7')
      ..listen('.shipped', heard.add)
      ..error(errors.add);
    await until(() => errors.isNotEmpty, 'refused');
    await settle();
    expect(asked, ['old'], reason: 'not asked again by itself');

    token = 'new';
    expect(client.private('orders.7'), same(channel));
    // While that is on its way, and once it is there, asking changes nothing.
    client.private('orders.7');
    await until(() => channel.subscribed, 'subscribed');
    client.private('orders.7');
    await settle();
    expect(asked, ['old', 'new']);
    expect(subscribes('private-orders.7'), 1);
    server.event('private-orders.7', 'shipped', {'n': 1});
    await until(() => heard.isNotEmpty, 'the event');
    expect(heard, [
      {'n': 1},
    ]);
  });

  test('its error listener may ask for it again, with a listener '
      'more', () async {
    var token = 'old';
    final client = echo(
      auth: EchoAuth.custom((_, channel) async {
        if (token == 'old') {
          throw EchoAuthException(channel, 401);
        }
        return {'auth': 'key:signature'};
      }),
    );
    final thrown = <Object>[];
    await runZonedGuarded(() async {
      final channel = client.private('orders.7')
        ..error((_) {
          token = 'new';
          client.private('orders.7').error((_) {});
        });
      client.connect();
      await until(() => channel.subscribed, 'subscribed');
    }, (error, _) => thrown.add(error));
    expect(thrown, isEmpty);
    expect(subscribes('private-orders.7'), 1);
  });

  for (final reconnects in [true, false]) {
    test(
      'a screen left while its channel was on its way hears nothing when '
      'the next one joins it ${reconnects ? 'after a reconnect' : 'at once'}',
      () async {
        server
          ..presence = {
            '1': {'name': 'Ani'},
          }
          ..confirmDelay = const Duration(milliseconds: 100)
          ..intercept = (frame, _) =>
              reconnects &&
              frame['event'] == 'pusher:subscribe' &&
              server.connections.length == 1;
        final client = echo(
          auth: EchoAuth.custom((_, _) => {'auth': 'key:signature'}),
        )..connect();
        await until(() => client.socketId != null, 'connected');

        final heard = <String>[];
        void open(String screen) => client.join('room')
          ..here((_) => heard.add('$screen here'))
          ..joining((_) => heard.add('$screen joining'))
          ..leaving((_) => heard.add('$screen leaving'))
          ..subscribedTo(() => heard.add('$screen subscribed'))
          ..error((_) => heard.add('$screen error'))
          ..listen('.said', (_) => heard.add('$screen said'))
          ..listenToAll((_, _) => heard.add('$screen all'));
        open('old');
        await until(() => subscribes('presence-room') == 1, 'sent');
        client.leave('room');
        if (reconnects) {
          await server.drop();
          await until(
            () => client.connectionState == EchoConnectionState.unavailable,
            'lost',
          );
        }
        open('new');
        await until(() => heard.contains('new subscribed'), 'subscribed');
        server
          ..event('presence-room', 'pusher_internal:member_added', {
            'user_id': '2',
            'user_info': {'name': 'Budi'},
          })
          ..event('presence-room', 'pusher_internal:member_removed', {
            'user_id': '2',
          })
          ..event('presence-room', 'said', {'n': 1})
          ..event('presence-room', 'pusher:subscription_error', {});
        await until(() => heard.contains('new error'), 'everything');
        expect(heard, [
          'new here',
          'new subscribed',
          'new joining',
          'new leaving',
          'new said',
          'new all',
          'new error',
        ]);
      },
    );
  }
}
