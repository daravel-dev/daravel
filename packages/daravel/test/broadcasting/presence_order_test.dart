import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A user who leaves on one worker isolate and is there again on another a
/// moment later: whoever watches the presence channel is told in that order,
/// however late the first isolate comes to say what it knows.
void main() {
  late Coordinator coordinator;
  late _HeldChannel slow;
  late _Isolate first;
  late _Isolate second;

  setUp(() async {
    coordinator = createStandardCoordinator();
    slow = _HeldChannel(LocalCoordinatorChannel(coordinator));
    first = await _Isolate.start(slow);
    second = await _Isolate.start(LocalCoordinatorChannel(coordinator));
  });

  tearDown(() async {
    slow.release();
    await first.stop();
    await second.stop();
  });

  List<Object?> users() =>
      coordinator.service('channels')!.handle('users', {
            'channel': 'presence-room',
          })!
          as List;

  test('is in the list of the others', () async {
    final watcher = await _Client.join(second, 'watcher');
    final tab = await _Client.join(first, 'ana');

    slow.hold();
    await tab.socket.close();
    while (users().contains('ana')) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final again = await _Client.join(second, 'ana');
    slow.release();
    await pumpEventQueue();
    await second.pusher.publish('done', ['presence-room'], '{}');
    await watcher.done;

    expect(users(), ['watcher', 'ana']);
    expect(watcher.heard, ['+ana', '-ana', '+ana']);
    expect(watcher.members, {'watcher', 'ana'});
    await again.socket.close();
    await watcher.socket.close();
  });

  test('a second connection of the same user is announced to nobody', () async {
    final watcher = await _Client.join(second, 'watcher');
    final tab = await _Client.join(first, 'ana');
    final other = await _Client.join(second, 'ana');
    await tab.socket.close();
    await first.served();
    await second.pusher.publish('done', ['presence-room'], '{}');
    await watcher.done;
    expect(watcher.heard, ['+ana']);
    expect(other.heard, isEmpty);
    await other.socket.close();
    await watcher.socket.close();
  });
}

/// What a worker isolate has of its own: a broadcaster and a Pusher server.
final class _Isolate {
  _Isolate._(this.broadcaster, this.pusher, this.http);

  static Future<_Isolate> start(CoordinatorChannel channel) async {
    final broadcaster = Broadcaster(channel);
    final isolate = _Isolate._(
      broadcaster,
      PusherServer(
        const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
        broadcaster,
        channel,
      ),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    isolate.http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      isolate._sessions.add(
        isolate.pusher.connect(socket, Request.fake(path: '/app/key'), 'key'),
      );
    });
    return isolate;
  }

  final Broadcaster broadcaster;
  final PusherServer pusher;
  final HttpServer http;
  final List<Future<void>> _sessions = [];

  /// Completes when a connection has ended.
  Future<void> served() => Future.any(_sessions);

  Future<void> stop() async {
    await http.close(force: true);
    await broadcaster.close();
  }
}

/// A coordinator channel whose publishing waits while it is held: that of a
/// busy isolate.
final class _HeldChannel implements CoordinatorChannel {
  _HeldChannel(this._inner);

  final CoordinatorChannel _inner;
  Completer<void>? _held;

  void hold() => _held = Completer<void>();

  void release() {
    _held?.complete();
    _held = null;
  }

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => _inner.isRemote;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (service == 'broadcast' && op == 'publish') {
      await _held?.future;
    }
    return _inner.call(service, op, args, timeout: timeout);
  }
}

/// A client that keeps the members as pusher-js does.
final class _Client {
  _Client._(this.socket);

  static Future<_Client> join(_Isolate isolate, String user) async {
    final client = _Client._(
      await WebSocket.connect('ws://127.0.0.1:${isolate.http.port}/app/key'),
    );
    client.socket.listen((message) => client._read(user, '$message'));
    await client._joined.future;
    return client;
  }

  final WebSocket socket;
  final Set<String> members = {};
  final List<String> heard = [];
  final Completer<void> _joined = Completer<void>();
  final Completer<void> _done = Completer<void>();

  /// Completes at the event `done`.
  Future<void> get done => _done.future;

  void _read(String user, String message) {
    final frame = jsonDecode(message) as Map<String, Object?>;
    final data = jsonDecode('${frame['data']}') as Map<String, Object?>;
    switch (frame['event']) {
      case 'pusher:connection_established':
        final channelData = jsonEncode({'user_id': user});
        socket.add(
          jsonEncode({
            'event': 'pusher:subscribe',
            'data': {
              'channel': 'presence-room',
              'channel_data': channelData,
              ...PusherSignature.authorizeChannel(
                key: 'key',
                secret: 'secret',
                socketId: '${data['socket_id']}',
                channel: 'presence-room',
                channelData: channelData,
              ),
            },
          }),
        );
      case 'pusher_internal:subscription_succeeded':
        final presence = data['presence']! as Map<String, Object?>;
        members.addAll((presence['ids']! as List).cast<String>());
        _joined.complete();
      case 'pusher_internal:member_added':
        members.add('${data['user_id']}');
        heard.add('+${data['user_id']}');
      case 'pusher_internal:member_removed':
        members.remove('${data['user_id']}');
        heard.add('-${data['user_id']}');
      case 'done':
        _done.complete();
    }
  }
}
