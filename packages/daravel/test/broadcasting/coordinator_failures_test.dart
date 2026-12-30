import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Coordinator failures (a timeout, a full queue) in the middle of
/// broadcasting: nothing may be left in a state it never recovers from
/// (#151).
void main() {
  late Coordinator coordinator;
  late _FaultyChannel channel;
  late Broadcaster broadcaster;

  setUp(() {
    coordinator = createStandardCoordinator();
    channel = _FaultyChannel(LocalCoordinatorChannel(coordinator));
    broadcaster = Broadcaster(channel);
  });

  tearDown(() => broadcaster.close());

  Map<String, Object?> broadcastStats() =>
      coordinator.service('broadcast')!.stats();

  group('Broadcaster', () {
    test('a failed subscribe does not poison the channel', () async {
      channel.failNext('broadcast', 'subscribe');
      await expectLater(
        broadcaster.subscribe('news'),
        throwsA(isA<CoordinatorTimeoutException>()),
      );
      final subscription = await broadcaster.subscribe('news');
      final received = <String>[];
      subscription.messages.listen(received.add);
      expect(await broadcaster.publish('news', 'hello'), 1);
      await pumpEventQueue();
      expect(received, ['hello']);
      await subscription.cancel();
      expect(broadcastStats()['channels'], 0);
    });

    test('a failed unsubscribe is retried by the next stray message', () async {
      final subscription = await broadcaster.subscribe('news');
      subscription.messages.listen((_) {});
      channel.failNext('broadcast', 'unsubscribe');
      await subscription.cancel(); // does not throw
      expect(broadcastStats()['channels'], 1, reason: 'still registered');
      // Nobody listens here any more: the message unsubscribes again.
      expect(await broadcaster.publish('news', 'stray'), 1);
      await pumpEventQueue();
      expect(broadcastStats()['channels'], 0);
      expect(await broadcaster.publish('news', 'nobody'), 0);
    });
  });

  group('PusherServer', () {
    late HttpServer http;
    late PusherServer pusher;
    late _FlakyRelay relay;
    final errors = <String>[];
    final sessions = <Future<void>>[];
    final uncaught = <Object>[];
    final observed = _CountingObserver();

    /// Each connection in a request scope of its own, as the server runs
    /// it (an error zone per request).
    var inRequestScopes = false;

    setUp(() async {
      errors.clear();
      sessions.clear();
      uncaught.clear();
      observed.reset();
      inRequestScopes = false;
      relay = _FlakyRelay();
      pusher = PusherServer(
        const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
        broadcaster,
        channel,
        relay: relay,
        onError: (message, _) => errors.add(message),
        observer: observed,
      );
      http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      http.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        Future<void> serve() =>
            pusher.connect(socket, Request.fake(path: '/app/key'), 'key');
        sessions.add(
          inRequestScopes
              ? Container().runScoped(
                  'request',
                  (_) => serve(),
                  onUncaughtError: (error, _) => uncaught.add(error),
                )
              : serve(),
        );
      });
    });

    tearDown(() => http.close(force: true));

    Future<_Client> connect() async =>
        _Client(await WebSocket.connect('ws://127.0.0.1:${http.port}/app/key'));

    Future<Map<Object?, Object?>> info(String name) async =>
        (await channel.call('channels', 'channel', {'channel': name}))! as Map;

    test('a leave that fails on close does not keep the other channels '
        'subscribed', () async {
      final client = await connect();
      expect((await client.next())['event'], 'pusher:connection_established');
      for (final name in ['a', 'b']) {
        client.subscribe(name);
        expect(
          (await client.next())['event'],
          'pusher_internal:subscription_succeeded',
        );
      }
      // Every leave of `a` fails, the first try and the retry.
      channel.failAlways('channels', 'leave', channel: 'a');
      await client.socket.close();
      await Future.wait(sessions);

      expect((await info('b'))['occupied'], isFalse);
      expect(broadcastStats()['channels'], 0, reason: 'both cancelled');
      expect(errors, ['Connection ${client.socketId} could not leave a']);
    });

    group('close(), at the application\'s shutdown,', () {
      Future<_Client> subscribed(String name) async {
        final client = await connect();
        await client.next();
        client.subscribe(name);
        expect(
          (await client.next())['event'],
          'pusher_internal:subscription_succeeded',
        );
        return client;
      }

      test('waits until the open connections have left', () async {
        final client = await subscribed('a');
        var closed = false;
        final closing = pusher
            .close(within: const Duration(seconds: 20))
            .then((_) => closed = true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(closed, isFalse);
        expect(relay.closed, isFalse, reason: 'it carries member_removed');
        await client.socket.close();
        await closing;
        expect((await info('a'))['occupied'], isFalse);
        expect(relay.closed, isTrue);
      });

      test('waits no longer than it may', () async {
        final client = await subscribed('a');
        await pusher
            .close(within: const Duration(milliseconds: 100))
            .timeout(const Duration(seconds: 10));
        expect(relay.closed, isTrue);
        await client.socket.close();
        await Future.wait(sessions);
      });

      test('stops waiting once a connection could not leave, its retry '
          'neither', () async {
        final (failing, staying) = (
          await subscribed('a'),
          await subscribed('b'),
        );
        final closing = pusher.close(within: const Duration(minutes: 1));
        channel.failAlways('channels', 'leave', channel: 'a');
        await failing.socket.close();
        await closing.timeout(const Duration(seconds: 10));
        expect(relay.closed, isTrue);
        expect(errors, ['Connection ${failing.socketId} could not leave a']);
        await staying.socket.close();
        await Future.wait(sessions);
      });

      test('stops waiting once the retry of a leave hangs', () async {
        final (failing, staying) = (
          await subscribed('a'),
          await subscribed('b'),
        );
        final closing = pusher.close(within: const Duration(minutes: 1));
        channel
          ..failNext('channels', 'leave')
          ..hangs = Completer();
        await failing.socket.close();
        await closing.timeout(const Duration(seconds: 10));
        expect(relay.closed, isTrue);
        channel.hangs!.complete();
        await staying.socket.close();
        await Future.wait(sessions);
      });

      test('goes on waiting after one failed call: a leave whose retry '
          'succeeds, a join of a client still connected', () async {
        final (leaving, staying) = (
          await subscribed('a'),
          await subscribed('b'),
        );
        final joining = await connect();
        await joining.next();
        var closed = false;
        final closing = pusher
            .close(within: const Duration(minutes: 1))
            .then((_) => closed = true);
        channel.failNext('channels', 'leave');
        await leaving.socket.close();
        await sessions.first;
        channel.failNext('channels', 'join');
        joining.subscribe('c');
        await joining.ended;
        await sessions.last;
        await pumpEventQueue();
        expect(closed, isFalse);
        expect(relay.closed, isFalse);
        expect(errors, isEmpty);
        await staying.socket.close();
        await closing;
        expect((await info('b'))['occupied'], isFalse);
      });

      test('waits for nobody when it is not told how long', () async {
        final client = await subscribed('a');
        await pusher.close().timeout(const Duration(seconds: 5));
        expect(relay.closed, isTrue);
        await client.socket.close();
        await Future.wait(sessions);
      });

      test(
        'called twice, both end once a connection could not leave',
        () async {
          final (failing, staying) = (
            await subscribed('a'),
            await subscribed('b'),
          );
          final closing = [
            pusher.close(within: const Duration(minutes: 1)),
            pusher.close(within: const Duration(minutes: 1)),
          ];
          channel.failAlways('channels', 'leave', channel: 'a');
          await failing.socket.close();
          await Future.wait(closing).timeout(const Duration(seconds: 10));
          await staying.socket.close();
          await Future.wait(sessions);
        },
      );
    });

    test('a coordinator failure while handling a message closes the socket '
        'with 4100', () async {
      final client = await connect();
      await client.next();
      channel.failNext('channels', 'join');
      client.subscribe('news');
      final error = await client.next();
      expect(error['event'], 'pusher:error');
      expect(jsonDecode(error['data']! as String), {
        'code': 4100,
        'message': 'Over capacity',
      });
      await client.ended;
      expect(client.socket.closeCode, 4100);
      await Future.wait(sessions);
      expect(broadcastStats()['channels'], 0);
    });

    test('a scaling store that is down while a client subscribes or leaves '
        'closes the socket with 4100 too', () async {
      const down = SocketException('Connection refused');
      for (final op in ['join', 'leave']) {
        final client = await connect();
        await client.next();
        if (op == 'join') {
          channel.failNext('channels', op, error: down);
          client.subscribe('news');
        } else {
          client.subscribe('news');
          await client.next();
          channel.failNext('channels', op, error: down);
          client.socket.add(
            jsonEncode({
              'event': 'pusher:unsubscribe',
              'data': {'channel': 'news'},
            }),
          );
        }
        final error = await client.next();
        expect(error['event'], 'pusher:error', reason: op);
        expect(jsonDecode(error['data']! as String), {
          'code': 4100,
          'message': 'Over capacity',
        });
        await client.ended;
        expect(client.socket.closeCode, 4100, reason: op);
      }
      await Future.wait(sessions);
      expect(broadcastStats()['channels'], 0);
    });

    test('a failed leave of an unsubscribe is tried again when the '
        'connection closes', () async {
      final client = await connect();
      await client.next();
      client.subscribe('news');
      await client.next();
      channel.failNext('channels', 'leave');
      client.socket.add(
        jsonEncode({
          'event': 'pusher:unsubscribe',
          'data': {'channel': 'news'},
        }),
      );
      await client.ended;
      await Future.wait(sessions);
      expect((await info('news'))['occupied'], isFalse);
      expect(errors, isEmpty);
    });

    test('a join that fails leaves the channel neither subscribed nor '
        'counted', () async {
      final client = await connect();
      await client.next();
      channel.failNext('channels', 'join');
      client.subscribe('news');
      await client.ended;
      await Future.wait(sessions);
      expect(observed.subscriptions, 0, reason: 'never joined');
      expect(observed.unsubscriptions, 0);
      expect(broadcastStats()['channels'], 0);
      expect(errors, isEmpty);
    });

    test('a join that landed although its reply timed out is left, the '
        'leave tried twice, so no member stays behind', () async {
      final client = await connect();
      await client.next();
      channel
        ..landNext('channels', 'join')
        ..failNext('channels', 'leave');
      client.subscribe('news');
      await client.ended;
      await Future.wait(sessions);
      expect((await info('news'))['occupied'], isFalse);
      expect(errors, isEmpty);
    });

    test('a message on a channel topic that is no envelope is dropped; the '
        'connection goes on', () async {
      inRequestScopes = true;
      final client = await connect();
      await client.next();
      client.subscribe('news');
      expect(
        (await client.next())['event'],
        'pusher_internal:subscription_succeeded',
      );
      await broadcaster.publish('news', 'no newline here');
      await broadcaster.publish(
        'news',
        'other.1\n${jsonEncode({'event': 'e', 'channel': 'news', 'data': '1'})}',
      );
      expect((await client.next())['event'], 'e');
      expect(uncaught, isEmpty);
      expect(errors, isEmpty);
      await client.socket.close();
      await Future.wait(sessions);
    });

    test('a relay that failed to start is started again by the next '
        'client', () async {
      relay.failures = 1;
      pusher.relayRetryPause = Duration.zero;
      final first = await connect();
      final refused = await first.next();
      expect(jsonDecode(refused['data']! as String), {
        'code': 4100,
        'message': 'Over capacity',
      });
      await first.ended;
      expect(first.socket.closeCode, 4100);
      expect(errors, ['Broadcast relay did not start']);

      final second = await connect();
      expect((await second.next())['event'], 'pusher:connection_established');
      expect(relay.starts, 2);
      await second.socket.close();
      await Future.wait(sessions);
    });

    test('a relay that fails to start reaches every connection waiting on '
        'it, each in its own request', () async {
      inRequestScopes = true;
      relay
        ..failures = 1
        ..delay = const Duration(milliseconds: 200);
      // Both arrive while the one start is running.
      final clients = await Future.wait([connect(), connect()]);
      for (final client in clients) {
        final refused = await client.next().timeout(const Duration(seconds: 5));
        expect(jsonDecode(refused['data']! as String), {
          'code': 4100,
          'message': 'Over capacity',
        });
        await client.ended;
      }
      expect(relay.starts, 1, reason: 'one start, shared');
      expect(errors, [
        'Broadcast relay did not start',
        'Broadcast relay did not start',
      ]);
      expect(uncaught, isEmpty);
      await Future.wait(sessions);
    });

    test('a relay whose start stands still refuses who waits for it, and '
        'serves again once it has started', () async {
      final held = relay.held = Completer<void>();
      pusher.subscriptionLimit = const Duration(milliseconds: 500);
      final clients = await Future.wait([connect(), connect()]);
      for (final client in clients) {
        final refused = await client.next().timeout(const Duration(seconds: 5));
        expect(refused['event'], 'pusher:error');
        await client.ended;
        expect(client.socket.closeCode, 4100);
      }
      // Its time is over: nobody waits as long for it again.
      pusher.subscriptionLimit = const Duration(hours: 1);
      final late = await connect();
      final refused = await late.next().timeout(const Duration(seconds: 5));
      expect(refused['event'], 'pusher:error');
      await late.ended;
      held.complete();
      await pumpEventQueue();
      final after = await connect();
      expect((await after.next())['event'], 'pusher:connection_established');
      expect(relay.starts, 1, reason: 'never two at once');
      await after.socket.close();
      await Future.wait(sessions);
    });

    test('after a failed start, clients are refused without a new try for '
        'the pause; the first after it starts the relay again', () async {
      relay.failures = 1;
      pusher.relayRetryPause = const Duration(milliseconds: 500);
      Future<int?> refusedCode() async {
        final client = await connect();
        final frame = await client.next().timeout(const Duration(seconds: 5));
        expect(jsonDecode(frame['data']! as String), {
          'code': 4100,
          'message': 'Over capacity',
        });
        await client.ended;
        return client.socket.closeCode;
      }

      expect(await refusedCode(), 4100, reason: 'the start fails');
      // Redis is back, but the pause lasts: refused, and no new start.
      expect(await refusedCode(), 4100);
      expect(relay.starts, 1, reason: 'not tried again during the pause');
      expect(errors, ['Broadcast relay did not start']);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final after = await connect();
      expect((await after.next())['event'], 'pusher:connection_established');
      expect(relay.starts, 2);
      await after.socket.close();
      await Future.wait(sessions);
    });
  });
}

/// A coordinator channel whose calls fail on demand, as a timeout would.
final class _FaultyChannel implements CoordinatorChannel {
  _FaultyChannel(this._inner);

  final CoordinatorChannel _inner;
  final List<(String, String)> _once = [];
  final List<(String, String, String)> _always = [];

  void failNext(String service, String op, {Exception? error}) {
    _once.add((service, op));
    _error = error;
  }

  /// What [failNext] throws instead of a timeout.
  Exception? _error;

  /// The next [op] of [service] is made, and its reply times out: a call
  /// that landed late.
  void landNext(String service, String op) => _landing.add((service, op));

  final List<(String, String)> _landing = [];

  /// What every other leave waits for, when set.
  Completer<void>? hangs;

  void failAlways(String service, String op, {required String channel}) =>
      _always.add((service, op, channel));

  @override
  StateScope get scope => _inner.scope;

  @override
  bool get isRemote => _inner.isRemote;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    if (_once.remove((service, op)) ||
        _always.contains((service, op, args['channel']))) {
      throw _error ?? CoordinatorTimeoutException(service, timeout);
    }
    if (op == 'leave') {
      await hangs?.future;
    }
    if (_landing.remove((service, op))) {
      await _inner.call(service, op, args, timeout: timeout);
      throw CoordinatorTimeoutException(service, timeout);
    }
    return _inner.call(service, op, args, timeout: timeout);
  }
}

/// A relay whose first [failures] starts fail, as Redis being down does.
final class _FlakyRelay implements BroadcastRelay {
  int failures = 0;
  int starts = 0;
  Duration delay = Duration.zero;

  /// The start waits for it.
  Completer<void>? held;

  @override
  Future<void> start(
    void Function(String channel, String envelope) deliver,
  ) async {
    starts++;
    await Future<void>.delayed(delay);
    await held?.future;
    if (failures > 0) {
      failures--;
      throw const SocketException('Connection refused');
    }
  }

  @override
  Future<void> send(String channel, String envelope) async {}

  @override
  Future<void> close() async => closed = true;

  bool closed = false;
}

final class _Client {
  _Client(this.socket) {
    _reading = socket.listen((message) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      if (frame['event'] == 'pusher:connection_established') {
        socketId =
            (jsonDecode(frame['data']! as String) as Map)['socket_id']!
                as String;
      }
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(frame);
      } else {
        _frames.add(frame);
      }
    }, onDone: _ended.complete);
  }

  final WebSocket socket;
  late final StreamSubscription<Object?> _reading;
  final List<Map<String, Object?>> _frames = [];
  final List<Completer<Map<String, Object?>>> _waiting = [];
  String? socketId;
  final Completer<void> _ended = Completer<void>();

  /// Completes when the server closed the connection.
  Future<void> get ended => _ended.future;

  Future<Map<String, Object?>> next() {
    if (_frames.isNotEmpty) {
      return Future.value(_frames.removeAt(0));
    }
    final waiting = Completer<Map<String, Object?>>();
    _waiting.add(waiting);
    return waiting.future.timeout(const Duration(seconds: 5));
  }

  void subscribe(String channel) => socket.add(
    jsonEncode({
      'event': 'pusher:subscribe',
      'data': {'channel': channel},
    }),
  );

  Future<void> cancel() => _reading.cancel();
}

/// Counts the subscriptions a [PusherServer] reports.
final class _CountingObserver extends PusherObserver {
  int subscriptions = 0;
  int unsubscriptions = 0;

  void reset() {
    subscriptions = 0;
    unsubscriptions = 0;
  }

  @override
  void subscribed(String app, String channel) => subscriptions++;

  @override
  void unsubscribed(String app, String channel) => unsubscriptions++;
}
