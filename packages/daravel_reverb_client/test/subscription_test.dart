@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel_reverb_client/daravel_reverb_client.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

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
    Random? random,
  }) {
    final client = Echo.reverb(
      key: 'app-key',
      host: server.host,
      auth: auth,
      activityTimeout: activity,
      pongTimeout: pong,
      reconnectBase: base,
      reconnectMax: max,
      random: random,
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
      await until(
        () => states.last == EchoConnectionState.connected || !again,
        'connected again',
      );
      expect(
        [
          for (final (timer, duration) in timers)
            if (timer.isActive && duration.inMilliseconds == 7077) duration,
        ],
        hasLength(again ? 1 : 0),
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

  group('past the rate limit of the server', () {
    // As Laravel Reverb and Daravel do it: a window per connection, a
    // message past it refused unread, with an error that names no channel.
    void limit(int most, Duration window, {bool terminate = false}) {
      final windows = <WebSocket, (int, DateTime)>{};
      server.intercept = (frame, socket) {
        final now = DateTime.now();
        var (count, ends) = windows[socket] ?? (0, now.add(window));
        if (!now.isBefore(ends)) {
          (count, ends) = (0, now.add(window));
        }
        if (count < most) {
          windows[socket] = (count + 1, ends);
          return false;
        }
        FakePusher.say(socket, {
          'event': 'pusher:error',
          'data': '{"code":4301,"message":"Rate limit exceeded"}',
        });
        if (terminate) {
          unawaited(socket.close(4301));
        }
        return true;
      };
    }

    test('every channel is subscribed in the end, on one connection', () async {
      limit(2, const Duration(milliseconds: 300));
      final client = echo();
      final names = ['a', 'b', 'c', 'd', 'e'];
      for (final name in names) {
        client.channel(name);
      }
      final errors = <Map<String, Object?>>[];
      client.onError.listen(errors.add);
      client.connect();
      await until(
        () => client.channels.values.every((c) => c.subscribed),
        'all of them, only ${[for (final c in client.channels.values)
          if (c.subscribed) c.name]}',
      );
      expect(server.connections, hasLength(1));
      expect(errors, isNotEmpty);
      expect(errors, everyElement(containsPair('code', 4301)));
      // Nothing more is sent once they are.
      final sent = server.received.length;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.received, hasLength(sent));
    });

    test('a channel that was left meanwhile is not asked for again', () async {
      limit(1, const Duration(milliseconds: 300));
      final client = echo()
        ..channel('a')
        ..channel('b')
        ..connect();
      await until(() => subscribes('b') == 1, 'refused');
      client.leave('b');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(subscribes('b'), 1);
      expect(client.channels.keys, ['a']);
      // In case it was only late, and is there after all.
      expect(
        server.received.map((f) => f['event']),
        contains('pusher:unsubscribe'),
      );
      client.channel('b');
      await until(() => client.channels['b']!.subscribed, 'joined after all');
    });

    // The refusal, as the servers send it.
    void refuse(WebSocket socket) => FakePusher.say(socket, {
      'event': 'pusher:error',
      'data': {'code': 4301, 'message': 'Rate limit exceeded'},
    });
    void confirm(WebSocket socket, String channel) => FakePusher.say(socket, {
      'event': 'pusher_internal:subscription_succeeded',
      'channel': channel,
      'data': '{}',
    });

    WebSocket? connection;
    test('a channel left before its confirmation is undone when that comes '
        'late, also when the limit refuses that, too', () async {
      // The server takes its time over `a`: an unsubscribe before that finds
      // nothing. `b` it refuses, and then an unsubscribe twice.
      final there = <Object>{};
      var refusals = 0;
      server.intercept = (frame, socket) {
        connection = socket;
        final channel = (frame['data']! as Map<String, Object?>)['channel']!;
        if (frame['event'] == 'pusher:unsubscribe') {
          if (refusals > 0) {
            refusals--;
            refuse(socket);
          } else {
            there.remove(channel);
          }
        } else if (channel == 'b') {
          if (subscribes('b') > 1) {
            return false;
          }
          refuse(socket);
        }
        return true;
      };
      final client = echo();
      final left = client.channel('a');
      client
        ..channel('b')
        ..connect();
      await until(() => subscribes('b') == 1, 'b refused');
      client.leave('a');
      await until(() => client.channels['b']!.subscribed, 'b in the end');
      expect(left.subscribed, isFalse, reason: 'never confirmed, and left');
      await settle();
      there.add('a');
      refusals = 2;
      confirm(connection!, 'a');
      await until(() => there.isEmpty, 'a undone on the server');
      expect(left.subscribed, isFalse);
      // And then nothing more.
      await settle();
      final sent = server.received.length;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.received, hasLength(sent));
    });

    test('a late confirmation of the subscription before is not one of a '
        'channel that has sent none', () async {
      server.intercept = (frame, socket) {
        connection = socket;
        final data = frame['data']! as Map<String, Object?>;
        if (data['channel'] == 'b' && subscribes('b') == 1) {
          refuse(socket);
        }
        return true;
      };
      var answer = Completer<Map<String, Object?>>()
        ..complete({'auth': 'key:signature'});
      final client = echo(auth: EchoAuth.custom((_, _) => answer.future))
        ..private('orders')
        ..connect();
      await until(() => subscribes('private-orders') == 1, 'sent');
      client.channel('b');
      await until(() => subscribes('private-orders') == 2, 'sent again');
      confirm(connection!, 'private-orders');
      await until(
        () => client.channels['private-orders']!.subscribed,
        'subscribed',
      );
      answer = Completer();
      client.leave('orders');
      final errors = <Object>[];
      var told = 0;
      final joined = client.private('orders')
        ..subscribedTo(() => told++)
        ..error(errors.add);
      confirm(connection!, 'private-orders');
      await settle();
      expect((told, joined.subscribed), (0, false));
      answer.completeError(const EchoAuthException('private-orders', 401));
      await until(() => errors.isNotEmpty, 'refused');
      expect((told, joined.subscribed), (0, false));
      // It can be asked for again.
      answer = Completer()..complete({'auth': 'key:signature'});
      client.private('orders');
      await until(() => subscribes('private-orders') == 3, 'asked again');
    });

    test('a channel that waits for its turn is not forgotten, however long '
        'the limit holds', () async {
      final taken = <Object?>[];
      var open = false;
      final client = echo(pong: const Duration(milliseconds: 150))
        ..channel('a')
        ..channel('b')
        ..channel('c')
        ..connect();
      await until(
        () => client.channels.values.every((c) => c.subscribed),
        'subscribed',
      );
      server.intercept = (frame, socket) {
        if (frame['event'] != 'pusher:unsubscribe') {
          return false;
        }
        final channel = (frame['data']! as Map<String, Object?>)['channel'];
        // `a` is taken at once, and then nothing for a while.
        if (open || taken.isEmpty) {
          taken.add(channel);
        } else {
          refuse(socket);
        }
        return true;
      };
      client
        ..leave('a')
        ..leave('b');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      client.leave('c');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(taken, ['a']);
      open = true;
      await until(() => taken.toSet().containsAll(['b', 'c']), 'both undone');
    });

    test('what leaving costs grows with the channels, not with their '
        'square', () async {
      final client = Echo.reverb(
        key: 'app-key',
        host: 'ws://nowhere.invalid',
        connector: (_) => _InMemory(),
      );
      clients.add(client);
      final channels = [for (var i = 0; i < 20000; i++) client.channel('c$i')];
      await until(() => channels.every((c) => c.subscribed), 'subscribed');
      final watch = Stopwatch()..start();
      client.leaveAll();
      expect(watch.elapsedMilliseconds, lessThan(700));
    });

    test('channels left at once are all undone in the end', () async {
      final names = ['a', 'b', 'c', 'd', 'e'];
      final client = echo()..connect();
      for (final name in names) {
        client.channel(name);
      }
      await until(
        () => client.channels.values.every((c) => c.subscribed),
        'subscribed',
      );
      limit(2, const Duration(milliseconds: 300));
      final limited = server.intercept!;
      final taken = <Object?>{};
      server.intercept = (frame, socket) {
        if (limited(frame, socket)) {
          return true;
        }
        if (frame['event'] == 'pusher:unsubscribe') {
          taken.add((frame['data']! as Map<String, Object?>)['channel']);
        }
        return false;
      };
      client
        ..leaveAll()
        // Joined again before that is through: it stays.
        ..channel('e');
      await until(
        () => taken.containsAll(['a', 'b', 'c', 'd']),
        'all of them, only $taken',
      );
      await until(() => client.channels['e']!.subscribed, 'e');
      await settle();
      final sent = server.received.length;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.received, hasLength(sent));
      expect(
        server.received.lastWhere(
          (f) => (f['data']! as Map<String, Object?>)['channel'] == 'e',
        )['event'],
        'pusher:subscribe',
      );
    });

    test('a channel that is confirmed twice is subscribed once', () async {
      server
        ..presence = {
          '1': {'name': 'Ani'},
        }
        ..confirmDelay = const Duration(milliseconds: 300)
        ..intercept = (frame, socket) {
          if (subscribes('b') != 1 || frame['event'] != 'pusher:subscribe') {
            return false;
          }
          refuse(socket);
          return true;
        };
      final client = echo(
        auth: EchoAuth.custom((_, _) => {'auth': 'key:signature'}),
      );
      var told = 0;
      var here = 0;
      client.join('room')
        ..subscribedTo(() => told++)
        ..here((_) => here++);
      client.connect();
      await until(() => subscribes('presence-room') == 1, 'sent');
      client.channel('b');
      await until(() => client.channels['b']!.subscribed, 'b in the end');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(subscribes('presence-room'), greaterThan(1));
      expect((told, here), (1, 1));
    });

    test(
      'authorized once: the frame is sent again, not the question',
      () async {
        limit(1, const Duration(milliseconds: 300));
        var asked = 0;
        final client = echo(
          auth: EchoAuth.custom((_, _) {
            asked++;
            return {'auth': 'key:signature'};
          }),
        )..connect();
        final channels = [client.private('a'), client.private('b')];
        await until(() => channels.every((c) => c.subscribed), 'both');
        expect(asked, 2);
      },
    );

    test('the pauses before a subscription is sent again grow, until one is '
        'confirmed', () async {
      final watch = Stopwatch()..start();
      final sent = <int>[];
      server.intercept = (frame, socket) {
        if ((frame['data']! as Map<String, Object?>)['channel'] != 'b') {
          return false;
        }
        sent.add(watch.elapsedMilliseconds);
        FakePusher.say(socket, {
          'event': 'pusher:error',
          'data': {'code': 4301, 'message': 'Rate limit exceeded'},
        });
        return true;
      };
      final client =
          echo(
              base: const Duration(milliseconds: 100),
              max: const Duration(seconds: 10),
              random: const _Longest(),
            )
            ..channel('b')
            ..connect();
      int pause(int n) => sent[n] - sent[n - 1];
      await until(() => sent.length == 4, 'three times more');
      expect(pause(1), greaterThanOrEqualTo(95));
      expect(pause(2), greaterThanOrEqualTo(195));
      expect(pause(3), greaterThanOrEqualTo(395));
      // The next one waits for 800 ms already; those after it start anew.
      client.channel('a');
      await until(() => client.channels['a']!.subscribed, 'one confirmed');
      await until(() => sent.length == 6, 'twice more');
      expect(pause(4), greaterThanOrEqualTo(795));
      expect(pause(5), lessThan(1000), reason: '1600 without a new start');
    });

    test('closed for it (4301) after a while: the first pause again', () async {
      final client = echo(
        base: const Duration(milliseconds: 100),
        max: const Duration(milliseconds: 600),
        random: const _Longest(),
      );
      final watch = Stopwatch();
      final pauses = <int>[];
      client.onConnectionStateChange.listen((state) {
        if (state == EchoConnectionState.unavailable) {
          watch
            ..reset()
            ..start();
        } else if (state == EchoConnectionState.connecting && watch.isRunning) {
          pauses.add(watch.elapsedMilliseconds);
        }
      });
      client.connect();
      for (final lasts in [0, 0, 0, 900]) {
        final before = pauses.length;
        await until(() => client.socketId != null, 'connected');
        await Future<void>.delayed(Duration(milliseconds: lasts));
        await server.drop(4301);
        await until(() => pauses.length > before, 'the next try');
      }
      expect(pauses[2], greaterThanOrEqualTo(395));
      expect(pauses[3], lessThan(395), reason: '600 without a new start');
    });

    // How long each `unavailable` lasts, from when [client] connects.
    List<int> pausesOf(Echo client) {
      final watch = Stopwatch();
      final pauses = <int>[];
      client.onConnectionStateChange.listen((state) {
        if (state == EchoConnectionState.unavailable) {
          watch
            ..reset()
            ..start();
        } else if (state == EchoConnectionState.connecting && watch.isRunning) {
          pauses.add(watch.elapsedMilliseconds);
        }
      });
      return pauses;
    }

    test('a connection that lasted counts, whatever ended it', () async {
      final client = echo(
        base: const Duration(milliseconds: 100),
        max: const Duration(milliseconds: 600),
        random: const _Longest(),
      );
      final pauses = pausesOf(client);
      client.connect();
      for (final (lasts, code) in [
        (0, 4301),
        (0, 4301),
        (0, 4301),
        (900, 1001),
        (0, 4301),
      ]) {
        final before = pauses.length;
        await until(() => client.socketId != null, 'connected');
        await Future<void>.delayed(Duration(milliseconds: lasts));
        await server.drop(code);
        await until(() => pauses.length > before, 'the next try');
      }
      expect(pauses[2], greaterThanOrEqualTo(395));
      expect(pauses[4], lessThan(395), reason: '600 without a new start');
    });

    test('the time without a connection does not count as one that '
        'lasted', () async {
      final client = echo(
        base: const Duration(milliseconds: 100),
        max: const Duration(milliseconds: 600),
        random: const _Longest(),
      );
      final pauses = pausesOf(client);
      client.connect();
      await until(() => client.socketId != null, 'connected');
      server.greeting = (_) => {
        'event': 'pusher:error',
        'data': {'code': 4301, 'message': 'Rate limit exceeded'},
      };
      await server.drop(4301);
      await until(() => pauses.length == 5, 'five tries');
      for (final (i, least) in [100, 200, 400, 600, 600].indexed) {
        expect(pauses[i], greaterThanOrEqualTo(least - 5), reason: '$pauses');
      }
    });

    test('closed for it (4301), the tries grow apart', () async {
      limit(1, const Duration(seconds: 60), terminate: true);
      final client = echo(
        base: const Duration(milliseconds: 100),
        max: const Duration(milliseconds: 800),
        random: const _Longest(),
      );
      final watch = Stopwatch();
      final tries = <int>[];
      client.onConnectionStateChange.listen((state) {
        if (state == EchoConnectionState.unavailable) {
          watch
            ..reset()
            ..start();
        } else if (state == EchoConnectionState.connecting) {
          tries.add(watch.elapsedMilliseconds);
        }
      });
      client
        ..channel('a')
        ..channel('b')
        ..connect();
      await until(() => tries.length == 6, 'five tries more');
      for (final (i, least) in [0, 100, 200, 400, 800, 800].indexed) {
        expect(tries[i], greaterThanOrEqualTo(least - 5), reason: '$tries');
      }
    });
  });

  group('a server that gives every connection the same socket id', () {
    setUp(() {
      server.greeting = (_) => {
        'event': 'pusher:connection_established',
        'data': {'socket_id': '1.1', 'activity_timeout': 30},
      };
    });

    test('the channels of the next connection are authorized', () async {
      final errors = <Map<String, Object?>>[];
      final client = echo(auth: EchoAuth.endpoint(server.authEndpoint))
        ..onError.listen(errors.add);
      final channel = client.private('orders.7');
      client.connect();
      await until(() => channel.subscribed, 'subscribed');
      await client.disconnect();
      client.connect();
      await until(() => channel.subscribed || errors.isNotEmpty, 'an end');
      expect(errors, isEmpty);
      expect(server.authRequests, hasLength(2));
      expect(subscribes('private-orders.7'), 2);
    });

    test('an authorization of the one before asks the endpoint for nothing '
        'more', () async {
      final tokens = <Completer<String>>[];
      final client = echo(
        auth: EchoAuth.bearer(() {
          tokens.add(Completer());
          return tokens.last.future;
        }, endpoint: server.authEndpoint),
      )..connect();
      final channel = client.private('orders.7');
      await until(() => tokens.length == 1, 'asked');
      await server.drop();
      await until(() => tokens.length == 2, 'asked again');
      tokens[0].complete('old');
      await settle();
      expect(server.authRequests, isEmpty);
      tokens[1].complete('new');
      await until(() => channel.subscribed, 'subscribed');
      expect(server.authRequests, hasLength(1));
    });

    test('an authorization of the one before counts for nothing', () async {
      final asked = <Completer<Map<String, Object?>>>[];
      final client = echo(
        auth: EchoAuth.custom((_, _) {
          asked.add(Completer());
          return asked.last.future;
        }),
      )..connect();
      final channel = client.private('orders.7');
      await until(() => asked.length == 1, 'asked');
      await server.drop();
      await until(() => asked.length == 2, 'asked again');
      asked[0].complete({'auth': 'key:old'});
      await settle();
      expect(subscribes('private-orders.7'), 0);
      asked[1].complete({'auth': 'key:new'});
      await until(() => channel.subscribed, 'subscribed');
      expect(subscribes('private-orders.7'), 1);
    });
  });
}

/// A connection without a socket, whose server confirms every subscription.
final class _InMemory implements WebSocketChannel, WebSocketSink {
  _InMemory() {
    _say({
      'event': 'pusher:connection_established',
      'data': {'socket_id': '1.1'},
    });
  }

  final StreamController<Object?> _incoming = StreamController();

  void _say(Map<String, Object?> frame) => _incoming.add(jsonEncode(frame));

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  WebSocketSink get sink => this;

  @override
  Future<void> get ready async {}

  @override
  void add(Object? frame) {
    final Map<String, Object?> sent =
        jsonDecode(frame! as String) as Map<String, Object?>;
    if (sent['event'] == 'pusher:subscribe') {
      _say({
        'event': 'pusher_internal:subscription_succeeded',
        'channel': (sent['data']! as Map<String, Object?>)['channel'],
        'data': '{}',
      });
    }
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    unawaited(_incoming.close());
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Always the largest number: the jitter adds all it can.
final class _Longest implements Random {
  const _Longest();

  @override
  int nextInt(int max) => max - 1;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0.999;
}
