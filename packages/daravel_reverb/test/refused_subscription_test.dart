import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:test/test.dart';

/// A subscription the server refuses, as Echo's application sees it: its
/// channel is told, and can be joined again on the same connection.
void main() {
  late HttpServer http;
  late Broadcaster broadcaster;
  final clients = <Echo>[];

  setUp(() async {
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    broadcaster = Broadcaster(channel);
    final pusher = PusherServer(
      const BroadcastConfig(
        appId: '1',
        appKey: 'key',
        appSecret: 'secret',
        maxChannelsPerConnection: 2,
        maxPresenceMembers: 1,
        maxPresenceUserIdLength: 5,
        maxPresenceUserInfoBytes: 40,
      ),
      broadcaster,
      channel,
    );
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      unawaited(pusher.connect(socket, Request.fake(path: '/app/key'), 'key'));
    });
  });

  tearDown(() async {
    for (final client in clients) {
      await client.disconnect();
    }
    clients.clear();
    await http.close(force: true);
    await broadcaster.close();
  });

  Echo echo(String user, {String secret = 'secret', String info = ''}) {
    final client = Echo.reverb(
      key: 'key',
      host: 'ws://127.0.0.1:${http.port}',
      auth: _Signing(user, secret, info),
    );
    clients.add(client);
    return client;
  }

  Future<void> joined(EchoChannel channel) {
    final done = Completer<void>();
    channel.subscribedTo(() {
      if (!done.isCompleted) {
        done.complete();
      }
    });
    return done.future.timeout(const Duration(seconds: 3));
  }

  /// What [channel]'s `error` listener is told.
  Future<Object> refused(EchoChannel channel) {
    final told = Completer<Object>();
    channel.error((error) {
      if (!told.isCompleted) {
        told.complete(error);
      }
    });
    return told.future.timeout(const Duration(seconds: 3));
  }

  test('past the channels of a connection: the channel is told, and joins '
      'once there is room', () async {
    final client = echo('1');
    final global = <Object?>[];
    client.onError.listen((error) => global.add(error['code']));
    await joined(client.channel('a'));
    await joined(client.channel('b'));
    expect(await refused(client.channel('c')), {
      'type': 'LimitReached',
      'error': 'Too many channels on this connection (at most 2)',
      'status': 4300,
    });
    expect(global, [4300], reason: 'pusher:error, as before');
    expect(client.channels['a']!.subscribed, isTrue);

    client
      ..leave('a')
      ..leave('c');
    expect(client.channels.keys, ['b']);
    await joined(client.channel('c'));
  });

  test('a full presence channel: the channel is told, and joins once '
      'there is room', () async {
    final first = echo('1');
    await joined(first.join('room'));
    final second = echo('2');
    expect(await refused(second.join('room')), {
      'type': 'LimitReached',
      'error': 'Presence channel is full (at most 1 members)',
      'status': 4300,
    });
    final left = Completer<void>();
    await first.disconnect().then(left.complete);
    second.leave('room');
    // The server may still be at the first one's leave.
    for (var i = 0; i < 20; i++) {
      final again = second.join('room');
      try {
        await joined(again).timeout(const Duration(milliseconds: 100));
        break;
      } on TimeoutException {
        second.leave('room');
      }
    }
    expect(second.channels['presence-room']!.subscribed, isTrue);
  });

  for (final (what, client, name, error) in [
    (
      'a user_id that is too long',
      () => echo('1234567'),
      'room',
      {
        'type': 'LimitReached',
        'error': 'Presence user_id is too long (at most 5 characters)',
        'status': 4300,
      },
    ),
    (
      'a user_info that is too large',
      () => echo('1', info: 'x' * 50),
      'room',
      {
        'type': 'LimitReached',
        'error': 'Presence user_info is too large (at most 40 bytes)',
        'status': 4300,
      },
    ),
    (
      'a signature that is wrong',
      () => echo('1', secret: 'other'),
      'room',
      {
        'type': 'AuthError',
        'error': 'Connection is unauthorized',
        'status': 4009,
      },
    ),
    (
      'a name that is not valid',
      () => echo('1'),
      'a room',
      {
        'type': 'SubscriptionError',
        'error': 'Invalid channel name',
        'status': 4300,
      },
    ),
  ]) {
    test('$what: the channel is told', () async {
      expect(await refused(client().join(name)), error);
    });
  }
}

/// Signs as an application's backend does.
final class _Signing implements EchoAuth {
  _Signing(this.user, this.secret, this.info);

  final String user;
  final String secret;
  final String info;

  @override
  Future<Map<String, Object?>> authorize(
    String socketId,
    String channelName,
  ) async {
    final data = jsonEncode({
      'user_id': user,
      'user_info': {'name': info},
    });
    return PusherSignature.authorizeChannel(
      key: 'key',
      secret: secret,
      socketId: socketId,
      channel: channelName,
      channelData: data,
    );
  }
}
