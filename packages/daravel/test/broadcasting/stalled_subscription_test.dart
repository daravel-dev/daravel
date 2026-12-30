import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A subscription whose shared state does not answer (a database that waits
/// for a lock, a Redis that hangs): what is published meanwhile waits up to
/// a limit in bytes, the subscription up to a limit in time, and a client
/// that goes away is let go at once.
void main() {
  late Coordinator coordinator;
  late Broadcaster broadcaster;
  late _HangingState state;
  late PusherServer pusher;
  late HttpServer http;
  final errors = <String>[];
  final sessions = <Future<void>>[];
  final observed = _CountingObserver();
  late WebSocket Function(WebSocket socket) wrap;

  setUp(() async {
    errors.clear();
    sessions.clear();
    observed.reset();
    wrap = (socket) => socket;
    coordinator = createStandardCoordinator();
    final channel = LocalCoordinatorChannel(coordinator);
    broadcaster = Broadcaster(channel);
    state = _HangingState(channel);
    pusher = PusherServer(
      const BroadcastConfig(
        appId: '1',
        appKey: 'key',
        appSecret: 'secret',
        maxBufferedBytes: 50000,
        clientEventsPerSecond: 0,
      ),
      broadcaster,
      channel,
      state: state,
      onError: (message, _) => errors.add(message),
      observer: observed,
    );
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      sessions.add(
        pusher.connect(
          wrap(await WebSocketTransformer.upgrade(request)),
          Request.fake(path: '/app/key'),
          'key',
        ),
      );
    });
  });

  tearDown(() async {
    state.release();
    await http.close(force: true);
    await Future.wait(sessions).timeout(const Duration(seconds: 5));
    await broadcaster.close();
  });

  Future<_Client> connect() async {
    final client = _Client(
      await WebSocket.connect('ws://127.0.0.1:${http.port}/app/key'),
    );
    await client.next();
    return client;
  }

  int listened() =>
      coordinator.service('broadcast')!.stats()['channels']! as int;

  Future<Map<Object?, Object?>> info(String name) async =>
      (await state.inner.call('channels', 'channel', {'channel': name}))!
          as Map;

  Future<void> eventually(FutureOr<bool> Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (!await condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await condition(), isTrue);
  }

  for (final op in ['join', 'cache_get']) {
    group('while $op stands still', () {
      test('what is published to the channel waits up to '
          'REVERB_MAX_BUFFERED_BYTES, then the client is closed', () async {
        state.hang(op);
        final client = await connect();
        client.subscribe('cache-news');
        await state.reached;
        for (var i = 0; i < 10; i++) {
          await pusher.publish('e', ['cache-news'], 'x' * 10000);
        }
        await client.ended.timeout(const Duration(seconds: 3));
        expect(client.socket.closeCode, 4100);
        await sessions.single.timeout(const Duration(seconds: 3));
        expect(listened(), 0, reason: 'nothing is kept for it any more');
        expect(errors, ['Connection ${client.id} gave up on cache-news']);
      });

      test('the client is closed after the limit in time', () async {
        pusher.subscriptionLimit = const Duration(milliseconds: 200);
        state.hang(op);
        final client = await connect();
        client.subscribe('cache-news');
        await client.ended.timeout(const Duration(seconds: 3));
        expect(client.socket.closeCode, 4100);
        await sessions.single.timeout(const Duration(seconds: 3));
        expect(listened(), 0);
      });

      test('a client that goes away is let go at once, and is no member '
          'once the state answers after all', () async {
        final watcher = await connect();
        await watcher.join('presence-cache-room', 'watcher');
        await watcher.next(); // cache_miss
        state.hang(op);
        final client = await connect();
        unawaited(client.join('presence-cache-room', 'gone'));
        await state.reached;
        await client.socket.close();
        await sessions.last.timeout(const Duration(seconds: 3));
        expect(observed.connections, 1);

        state.release();
        // Joined and left, in that order: the others are told both.
        expect(await watcher.memberEvent(), ('member_added', 'gone'));
        expect(await watcher.memberEvent(), ('member_removed', 'gone'));
        expect((await info('presence-cache-room'))['subscription_count'], 1);
        await watcher.socket.close();
        await sessions.first;
        expect(observed.subscriptions, observed.unsubscriptions);
        expect(errors, isEmpty);
      });
    });
  }

  group('events of a cache channel published while a client subscribes come '
      'once each, in their order', () {
    Future<void> send(String name) => pusher.publish(name, ['cache-news'], '');

    /// What the client gets after subscription_succeeded, up to `end`.
    Future<List<Object?>> heard(_Client client) async {
      expect(
        (await client.next())['event'],
        'pusher_internal:subscription_succeeded',
      );
      await send('end');
      final names = <Object?>[];
      while (names.lastOrNull != 'end') {
        names.add((await client.next())['event']);
      }
      await client.socket.close();
      return names;
    }

    Future<_Client> subscribing(String op, {bool answered = false}) async {
      state.hang(op, answered: answered);
      final client = await connect();
      client.subscribe('cache-news');
      await state.reached;
      return client;
    }

    test('while it joins', () async {
      await send('old');
      final client = await subscribing('join');
      await send('a');
      await send('b');
      state.release();
      expect(await heard(client), ['a', 'b', 'end']);
    });

    test('before the last event is read', () async {
      await send('old');
      final client = await subscribing('cache_get');
      await send('a');
      await send('b');
      state.release();
      expect(await heard(client), ['a', 'b', 'end']);
    });

    test('after the last event was read', () async {
      await send('old');
      final client = await subscribing('cache_get', answered: true);
      await send('a');
      await send('b');
      state.release();
      expect(await heard(client), ['old', 'a', 'b', 'end']);
    });

    test('and one that is kept already but not published yet comes after '
        'them', () async {
      final client = await subscribing('join');
      await send('a');
      await pumpEventQueue();
      await state.inner.call('channels', 'cache_set', {
        'channel': 'cache-news',
        'frame': '{"event":"b","channel":"cache-news","data":""}',
      });
      state.release();
      expect(await heard(client), ['a', 'b', 'end']);
    });

    test('with nothing published meanwhile it is the last event', () async {
      await send('old');
      final client = await connect();
      client.subscribe('cache-news');
      expect(await heard(client), ['old', 'end']);
    });
  });

  test('a leave that stands still does not keep a connection that ended '
      'either', () async {
    pusher.subscriptionLimit = const Duration(milliseconds: 200);
    final client = await connect();
    client.subscribe('news');
    await client.next();
    state.hang('leave');
    await client.socket.close();
    await sessions.single.timeout(const Duration(seconds: 3));
    state.release();
    await eventually(() async => (await info('news'))['occupied'] == false);
  });

  test('a leave that stands still does not keep the other channels '
      'either', () async {
    pusher.subscriptionLimit = const Duration(milliseconds: 200);
    final client = await connect();
    for (final channel in ['a', 'b', 'c']) {
      client.subscribe(channel);
      await client.next();
    }
    state.hang('leave', once: true);
    await client.socket.close();
    await sessions.single.timeout(const Duration(seconds: 3));
    await eventually(() async => (await info('c'))['occupied'] == false);
    expect((await info('b'))['occupied'], isFalse);
    expect((await info('a'))['occupied'], isTrue, reason: 'it hangs');
    expect(listened(), 0);
    expect(observed.subscriptions, observed.unsubscriptions);
  });

  test('a client that is on another channel as well is let go at once '
      'too', () async {
    final client = await connect();
    client.subscribe('first');
    await client.next();
    state.hang('join', and: 'leave');
    client.subscribe('news');
    await state.reached;
    await client.socket.close();
    await sessions.single.timeout(const Duration(seconds: 3));
    expect(observed.connections, 0);
    state.release();
    await eventually(() => state.made.where((op) => op == 'leave').length == 2);
    expect((await info('first'))['occupied'], isFalse);
    expect((await info('news'))['occupied'], isFalse);
    expect(observed.subscriptions, observed.unsubscriptions);
  });

  test('a client event on a channel its connection did not join yet as it '
      'went away reaches nobody', () async {
    final other = await connect();
    await other.subscribePrivate('private-room');
    final client = await connect();
    state.hang('join');
    unawaited(
      client.subscribePrivate('private-room').catchError((Object _) {}),
    );
    await state.reached;
    client.whisper('private-room', 'early');
    await client.socket.close();
    await sessions.last.timeout(const Duration(seconds: 3));
    state.release();
    await pusher.publish('after', ['private-room'], '');
    expect((await other.next())['event'], 'after');
    await other.socket.close();
  });

  test('a subscription on its way that is unsubscribed as its client goes '
      'away counts for nothing', () async {
    final client = await connect();
    state.hang('join');
    client.subscribe('news');
    await state.reached;
    client.socket.add(
      '{"event":"pusher:unsubscribe","data":{"channel":"news"}}',
    );
    await client.socket.close();
    await sessions.single.timeout(const Duration(seconds: 3));
    state.release();
    // Of the unsubscribe, and once it joined after all.
    await eventually(() => state.made.where((op) => op == 'leave').length == 2);
    expect((await info('news'))['occupied'], isFalse);
    expect((observed.subscriptions, observed.unsubscriptions), (0, 0));
  });

  test('many subscriptions at once may take longer together than one may '
      'alone', () async {
    pusher.subscriptionLimit = const Duration(milliseconds: 400);
    // The fifty that are read ahead take a second. A join is answered at the
    // next beat of a clock that runs already: due before the limit that is set
    // for that join, it comes first on a machine that halts as well.
    var beat = Completer<void>();
    final clock = Timer.periodic(const Duration(milliseconds: 20), (_) {
      beat.complete();
      beat = Completer<void>();
    });
    addTearDown(clock.cancel);
    state.joinWaits = () => beat.future;
    final client = await connect();
    // More than is read ahead.
    const channels = 90;
    final name = 'c' * 150;
    for (var i = 0; i < channels; i++) {
      client.subscribe('$name$i');
    }
    for (var i = 0; i < channels; i++) {
      expect((await client.next())['channel'], '$name$i');
    }
    await client.socket.close();
  });

  test('what waits behind an unsubscribe that stands still does not wait '
      'for ever', () async {
    pusher.subscriptionLimit = const Duration(milliseconds: 200);
    final client = await connect();
    client.subscribe('news');
    await client.next();
    state.hang('leave');
    client.socket
      ..add('{"event":"pusher:unsubscribe","data":{"channel":"news"}}')
      ..add('{"event":"pusher:ping"}');
    await client.ended.timeout(const Duration(seconds: 3));
    expect(client.socket.closeCode, 4100);
    await sessions.single.timeout(const Duration(seconds: 3));
  });

  test('messages that each wait for less than the limit are all '
      'handled', () async {
    pusher.subscriptionLimit = const Duration(milliseconds: 600);
    state.joinWaits = () =>
        Future<void>.delayed(const Duration(milliseconds: 150));
    final client = await connect();
    for (var i = 0; i < 8; i++) {
      client.subscribe('c$i');
    }
    for (var i = 0; i < 8; i++) {
      expect((await client.next())['channel'], 'c$i');
    }
    // Nothing waits any more: no limit is left over.
    await Future<void>.delayed(const Duration(milliseconds: 700));
    client.socket.add('{"event":"pusher:ping"}');
    expect((await client.next())['event'], 'pusher:pong');
    await client.socket.close();
  });

  test('what a client sent before it closed is still handled', () async {
    final other = await connect();
    await other.subscribePrivate('private-room');
    final client = await connect();
    await client.subscribePrivate('private-room');
    for (var i = 0; i < 20; i++) {
      client.whisper('private-room', i);
    }
    await client.socket.close();
    for (var i = 0; i < 20; i++) {
      expect((await other.next())['data'], i);
    }
    await other.socket.close();
  });

  test('more messages than wait beside the one being handled are handled '
      'in their order, once', () async {
    final other = await connect();
    await other.subscribePrivate('private-room');
    final client = await connect();
    state.hang('join');
    client.subscribe('news');
    await state.reached;
    unawaited(client.subscribePrivate('private-room'));
    // Several times the 10 000 bytes one message may have.
    for (var i = 0; i < 100; i++) {
      client.whisper('private-room', '$i${'.' * 500}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    state.release();
    for (var i = 0; i < 100; i++) {
      expect((await other.next())['data'], startsWith('$i.'));
    }
    await client.socket.close();
    await other.socket.close();
  });

  test('binary messages that wait are measured as well: the rest stays in '
      'the socket', () async {
    var handed = 0;
    wrap = (socket) => _CountedSocket(socket, () => handed++);
    final client = await connect();
    state.hang('join');
    client.subscribe('news');
    await state.reached;
    const messages = 300;
    for (var i = 0; i < messages; i++) {
      client.socket.add(List.filled(5000, 0));
    }
    client.socket.add('{"event":"pusher:ping"}');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The subscription, and two or three of them.
    expect(handed, inInclusiveRange(2, 5));

    state.release();
    expect(
      (await client.next())['event'],
      'pusher_internal:subscription_succeeded',
    );
    for (var i = 0; i < messages; i++) {
      expect((await client.next())['event'], 'pusher:error');
    }
    expect((await client.next())['event'], 'pusher:pong');
    await client.socket.close();
  });
}

/// A server's socket that tells of each message it hands on.
final class _CountedSocket extends Stream<dynamic> implements WebSocket {
  _CountedSocket(this._inner, this._onMessage);

  final WebSocket _inner;
  final void Function() _onMessage;

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (event) {
      _onMessage();
      onData?.call(event);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(dynamic data) => _inner.add(data);

  @override
  Future<dynamic> close([int? code, String? reason]) =>
      _inner.close(code, reason);

  @override
  int? get closeCode => _inner.closeCode;

  @override
  set pingInterval(Duration? interval) => _inner.pingInterval = interval;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The coordinator's channel state, one operation of which hangs on demand.
final class _HangingState implements ChannelState {
  _HangingState(this.inner);

  final CoordinatorChannel inner;
  Set<String> _ops = const {};

  /// The calls that were answered.
  final List<String> made = [];

  /// What each join waits for.
  Future<void> Function()? joinWaits;
  Completer<void> _released = Completer<void>();
  Completer<void> _reached = Completer<void>();

  bool _answered = false;
  bool _once = false;

  /// From now on [op] waits for [release] ([and] too); with [answered],
  /// once it was made, with its answer.
  /// With [once], only the next one does.
  void hang(
    String op, {
    String? and,
    bool answered = false,
    bool once = false,
  }) {
    _ops = {op, ?and};
    _once = once;
    _answered = answered;
    _released = Completer<void>();
    _reached = Completer<void>();
  }

  /// Completes when a call hangs.
  Future<void> get reached => _reached.future;

  void release() {
    _ops = const {};
    if (!_released.isCompleted) {
      _released.complete();
    }
  }

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    if (joinWaits case final waits? when op == 'join') {
      await waits();
    }
    if (_ops.contains(op)) {
      if (_once) {
        _ops = const {};
      }
      final answer = _answered ? await inner.call('channels', op, args) : null;
      if (!_reached.isCompleted) {
        _reached.complete();
      }
      final answered = _answered;
      await _released.future;
      if (answered) {
        return answer;
      }
    }
    final answer = await inner.call('channels', op, args);
    made.add(op);
    return answer;
  }
}

final class _CountingObserver extends PusherObserver {
  int connections = 0;
  int subscriptions = 0;
  int unsubscriptions = 0;

  void reset() => connections = subscriptions = unsubscriptions = 0;

  @override
  void connectionOpened(String app) => connections++;

  @override
  void connectionClosed(String app) => connections--;

  @override
  void subscribed(String app, String channel) => subscriptions++;

  @override
  void unsubscribed(String app, String channel) => unsubscriptions++;
}

final class _Client {
  _Client(this.socket) {
    socket.listen((message) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      if (frame['event'] == 'pusher:connection_established') {
        id =
            (jsonDecode(frame['data']! as String) as Map)['socket_id']!
                as String;
      }
      _frames.add(frame);
    }, onDone: _ended.complete);
  }

  final WebSocket socket;
  late final String id;
  final Completer<void> _ended = Completer<void>();
  final StreamController<Map<String, Object?>> _frames = StreamController();
  late final StreamIterator<Map<String, Object?>> _reader = StreamIterator(
    _frames.stream,
  );

  /// Completes when the connection closed.
  Future<void> get ended => _ended.future;

  Future<Map<String, Object?>> next() async {
    await _reader.moveNext().timeout(const Duration(seconds: 3));
    return _reader.current;
  }

  /// The next frame, a member event: which, and whose.
  Future<(String, Object?)> memberEvent() async {
    final frame = await next();
    return (
      '${frame['event']}'.replaceFirst('pusher_internal:', ''),
      (jsonDecode(frame['data']! as String) as Map)['user_id'],
    );
  }

  void subscribe(String channel, {String? auth, String? data}) => socket.add(
    jsonEncode({
      'event': 'pusher:subscribe',
      'data': {'channel': channel, 'auth': ?auth, 'channel_data': ?data},
    }),
  );

  Future<void> _guarded(String channel, [String? data]) async {
    subscribe(
      channel,
      auth: PusherSignature.authorizeChannel(
        key: 'key',
        secret: 'secret',
        socketId: id,
        channel: channel,
        channelData: data,
      )['auth'],
      data: data,
    );
    if (!_ended.isCompleted) {
      await next();
    }
  }

  Future<void> subscribePrivate(String channel) => _guarded(channel);

  Future<void> join(String channel, String user) =>
      _guarded(channel, jsonEncode({'user_id': user})).catchError((Object _) {
        // It went away before the answer.
      });

  void whisper(String channel, Object? data) => socket.add(
    jsonEncode({'event': 'client-e', 'channel': channel, 'data': data}),
  );
}
