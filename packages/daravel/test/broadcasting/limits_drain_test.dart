import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/in_time.dart';
import '../http/support/websocket_counts.dart';

const String appKey = 'daravel-key';

void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  Application? app;
  ServerEngine? engine;

  Future<void> boot(Map<String, String> env) async {
    app =
        Application.configure(
              basePath: Directory.systemTemp.createTempSync('daravel_r1_').path,
            )
            .withEnv({
              'APP_ENV': 'testing',
              'DB_DATABASE': ':memory:',
              'REVERB_APP_ID': '42',
              'REVERB_APP_KEY': appKey,
              'REVERB_APP_SECRET': 'daravel-secret',
              ...env,
            })
            .withBroadcasting()
            .withRouting(
              api: (r) {
                r
                  ..get(
                    '/stream',
                    (request) => Response.sse(
                      Stream<Object?>.periodic(
                        const Duration(seconds: 1),
                        (n) => n,
                      ),
                      heartbeat: null,
                    ),
                  )
                  ..post('/send', (request) async {
                    final rollback = request.query['rollback'] == '1';
                    try {
                      await DB.transaction(() async {
                        await Broadcast.send('news', ['news'], {'n': 1});
                        if (rollback) {
                          throw StateError('rolled back');
                        }
                      });
                    } on StateError {
                      // The transaction rolled back.
                    }
                    return Response.noContent();
                  });
              },
            )
            .create();
    await app!.boot();
    engine = ServerEngine(
      app!,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 5),
      ),
      kernel: app!.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine!.start();
  }

  Future<void> shutDown() async {
    Clock.restore();
    await engine?.stop();
    await app?.shutdown();
    engine = null;
    app = null;
  }

  tearDown(shutDown);

  Future<_Client> connect() =>
      _Client.connect('ws://127.0.0.1:${engine!.port}/app/$appKey?protocol=7');

  Future<String> metrics() => app!.run(() => App.make<AppMetrics>().render());

  group('connection quota (REVERB_APP_MAX_CONNECTIONS)', () {
    test('a connection past it gets 4004 before connection_established, '
        'and a closed one frees its place', () async {
      await boot({'REVERB_APP_MAX_CONNECTIONS': '2'});
      final a = await connect();
      final b = await connect();
      final refused = await _Client.open(
        'ws://127.0.0.1:${engine!.port}/app/$appKey?protocol=7',
      );
      final first = await refused.next();
      expect(first['event'], 'pusher:error');
      expect(jsonDecode(first['data']! as String), {
        'code': 4004,
        'message': 'Application is over connection quota',
      });
      await refused.done;
      expect(await metrics(), contains('reason="connection_quota"} 1'));

      await a.close();
      final c = await connect();
      expect(c.established['event'], 'pusher:connection_established');
      await b.close();
      await c.close();
    });

    test('no quota by default', () async {
      await boot({});
      final clients = [for (var i = 0; i < 5; i++) await connect()];
      for (final client in clients) {
        await client.close();
      }
    });
  });

  group('rate limiting (REVERB_APP_RATE_LIMITING_*)', () {
    test('every message counts, ping included; past the limit 4301 until '
        'the window ends', () async {
      await boot({
        'REVERB_APP_RATE_LIMITING_ENABLED': 'true',
        'REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS': '3',
        'REVERB_APP_RATE_LIMIT_DECAY_SECONDS': '60',
      });
      Clock.freeze();
      final client = await connect();
      for (var i = 0; i < 3; i++) {
        client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
        expect((await client.next())['event'], 'pusher:pong');
      }
      client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      final refused = await client.next();
      expect(refused['event'], 'pusher:error');
      expect(jsonDecode(refused['data']! as String), {
        'code': 4301,
        'message': 'Rate limit exceeded',
      });
      expect(client.socket.closeCode, isNull, reason: 'not terminated');
      final text = await metrics();
      expect(
        text,
        contains('reverb_rejected_total{app="42",reason="rate_limit"} 1'),
      );
      expect(text, contains('reverb_rate_limited_total{app="42"} 1'));

      Clock.travel(const Duration(seconds: 61));
      client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect((await client.next())['event'], 'pusher:pong');
      await client.close();
    });

    test('REVERB_APP_RATE_LIMIT_TERMINATE closes the connection', () async {
      await boot({
        'REVERB_APP_RATE_LIMITING_ENABLED': 'true',
        'REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS': '1',
        'REVERB_APP_RATE_LIMIT_TERMINATE': 'true',
      });
      final client = await connect();
      client
        ..send({'event': 'pusher:ping', 'data': <String, Object?>{}})
        ..send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect((await client.next())['event'], 'pusher:pong');
      final refused = await client.next();
      final error =
          jsonDecode(refused['data']! as String) as Map<String, Object?>;
      expect(error['code'], 4301);
      await client.done;
      expect(client.socket.closeCode, 4301);
    });

    test('off by default', () async {
      await boot({});
      final client = await connect();
      for (var i = 0; i < 100; i++) {
        client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      }
      for (var i = 0; i < 100; i++) {
        expect((await client.next())['event'], 'pusher:pong');
      }
      await client.close();
    });
  });

  group('presence members (REVERB_APP_MAX_PRESENCE_MEMBERS)', () {
    Future<Map<String, Object?>> join(
      _Client client,
      String user, {
      String? info,
    }) {
      final data = jsonEncode({
        'user_id': user,
        'user_info': {'name': info ?? 'u$user'},
      });
      client.send({
        'event': 'pusher:subscribe',
        'data': {
          'channel': 'presence-room',
          ...PusherSignature.authorizeChannel(
            key: appKey,
            secret: 'daravel-secret',
            socketId: client.socketId,
            channel: 'presence-room',
            channelData: data,
          ),
        },
      });
      return client.next();
    }

    test('a new member past it gets 4300, the connection stays open and '
        'nobody hears of it; another connection of a member joins, and a '
        'member leaving makes room', () async {
      await boot({'REVERB_APP_MAX_PRESENCE_MEMBERS': '2'});
      final one = await connect();
      final two = await connect();
      final three = await connect();
      final oneAgain = await connect();
      const joined = 'pusher_internal:subscription_succeeded';
      expect((await join(one, '1'))['event'], joined);
      expect((await join(two, '2'))['event'], joined);
      expect((await one.next())['event'], 'pusher_internal:member_added');

      final refused = await join(three, '3');
      expect(refused['event'], 'pusher:error');
      expect(jsonDecode(refused['data']! as String), {
        'code': 4300,
        'message': 'Presence channel is full (at most 2 members)',
      });
      expect((await three.next())['event'], 'pusher:subscription_error');
      three.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect((await three.next())['event'], 'pusher:pong');
      expect(await metrics(), contains('reason="presence_limit"} 1'));

      expect((await join(oneAgain, '1'))['event'], joined);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(one.pending, isEmpty, reason: 'no member_added for 3 or 1');

      // Refused, three is not on the channel: it hears nothing of it.
      await two.close();
      expect((await one.next())['event'], 'pusher_internal:member_removed');
      expect(three.pending, isEmpty);
      expect((await join(three, '3'))['event'], joined);
      for (final client in [one, three, oneAgain]) {
        await client.close();
      }
    });

    test(
      'no limit by default, as Reverb: the configured cap applies',
      () async {
        expect(BroadcastConfig.fromEnv(Env.fromMap({})).maxPresenceMembers, 0);
        expect(
          BroadcastConfig.fromEnv(
            Env.fromMap({'REVERB_APP_MAX_PRESENCE_MEMBERS': '100'}),
          ).maxPresenceMembers,
          100,
        );
        await boot({});
        final clients = [for (var i = 0; i < 3; i++) await connect()];
        for (final (i, client) in clients.indexed) {
          expect(
            (await join(client, '$i'))['event'],
            'pusher_internal:subscription_succeeded',
          );
        }
        for (final client in clients) {
          await client.close();
        }
      },
    );

    test("Pusher's user_id and user_info limits, when set: past them 4300 "
        'and the connection stays open', () async {
      await boot({
        'REVERB_APP_MAX_PRESENCE_USER_ID_LENGTH': '128',
        'REVERB_APP_MAX_PRESENCE_USER_INFO_BYTES': '1024',
      });
      final client = await connect();
      const joined = 'pusher_internal:subscription_succeeded';
      final long = await join(client, 'u' * 129);
      expect(long['event'], 'pusher:error');
      expect(jsonDecode(long['data']! as String), {
        'code': 4300,
        'message': 'Presence user_id is too long (at most 128 characters)',
      });
      expect((await client.next())['event'], 'pusher:subscription_error');
      // {"name":"..."} of 1025 bytes.
      final large = await join(client, '1', info: 'x' * (1025 - 11));
      expect(jsonDecode(large['data']! as String), {
        'code': 4300,
        'message': 'Presence user_info is too large (at most 1024 bytes)',
      });
      expect((await client.next())['event'], 'pusher:subscription_error');
      client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect((await client.next())['event'], 'pusher:pong');
      expect(await metrics(), contains('reason="presence_user"} 2'));
      expect(
        (await join(client, 'u' * 128, info: 'x' * (1024 - 11)))['event'],
        joined,
      );
      await client.close();
    });

    test('no user_id or user_info limit by default', () async {
      await boot({});
      final client = await connect();
      expect(
        (await join(client, 'u' * 300, info: 'x' * 4000))['event'],
        'pusher_internal:subscription_succeeded',
      );
      await client.close();
    });
  });

  group('drain', () {
    test(
      'Pusher connections close spread over REVERB_DRAIN_SPREAD',
      () => expectInTime(() async {
        await shutDown();
        await boot({'REVERB_DRAIN_SPREAD': '2s'});
        final clients = [for (var i = 0; i < 200; i++) await connect()];
        final watch = Stopwatch()..start();
        final closedAt = <Duration>[];
        final all = Future.wait([
          for (final client in clients)
            client.done.then((_) => closedAt.add(watch.elapsed)),
        ]);
        // The moments the server chooses, too: a busy machine runs late timers
        // together, and the closes the clients see bunch up.
        final delays = <Duration>[];
        await runZoned(
          () => engine!.stop(),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, delay, run) {
              delays.add(delay);
              return parent.createTimer(zone, delay, run);
            },
          ),
        );
        await all.timeout(const Duration(seconds: 20));
        expect(clients.map((c) => c.socket.closeCode).toSet(), {
          WebSocketStatus.goingAway,
        });
        // The shutdown has a few timers of its own. Those of 1 ms are the
        // turns in which it takes in who still waits: more of them the more
        // often the machine is late with one.
        const turn = Duration(milliseconds: 1);
        const spread = Duration(seconds: 2);
        final closes = [
          for (final delay in delays)
            if (delay > turn && delay < spread) delay,
        ];
        expect(closes, hasLength(inInclusiveRange(190, 220)));
        // Random moments all over the two seconds: some of 200 in each eighth.
        expect(
          {for (final delay in closes) delay.inMilliseconds ~/ 250},
          {0, 1, 2, 3, 4, 5, 6, 7},
        );
        engine = null;
        closedAt.sort();
        final seen = closedAt.last - closedAt.first;
        const least = Duration(milliseconds: 1500);
        return seen < least
            ? (by: least - seen, what: 'the closes came within $seen')
            : late(closedAt.last, const Duration(seconds: 5), 'the last close');
      }),
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'server-sent events get a random retry: of 1 to 5 s before the end',
      () async {
        await boot({});
        final client = HttpClient();
        addTearDown(client.close);
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${engine!.port}/api/stream'),
        );
        final response = await request.close();
        final body = StringBuffer();
        final read = response
            .transform(utf8.decoder)
            .listen(body.write)
            .asFuture<void>();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await engine!.stop();
        engine = null;
        await read.timeout(const Duration(seconds: 10));
        final retry = RegExp(r'retry: (\d+)\n').firstMatch('$body');
        expect(retry, isNotNull, reason: '$body');
        expect(int.parse(retry!.group(1)!), inInclusiveRange(1000, 5000));
        expect(
          '$body'.indexOf('retry:'),
          lessThan('$body'.indexOf('</stream>')),
        );
      },
    );
  });

  group('BROADCAST_AFTER_COMMIT', () {
    Future<void> post(String query) async {
      final client = HttpClient();
      try {
        final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:${engine!.port}/api/send?$query'),
        );
        await (await request.close()).drain<void>();
      } finally {
        client.close();
      }
    }

    test('a broadcast in a transaction waits for the commit and is dropped '
        'on rollback', () async {
      await boot({});
      final client = await connect();
      await client.subscribe('news');
      await post('rollback=1');
      await post('rollback=0');
      final frame = await client.next();
      expect(frame['event'], 'news');
      expect(client.pending, isEmpty, reason: 'the rolled back one never came');
      await client.close();
    });

    test('false sends at once, rollback or not', () async {
      await boot({'BROADCAST_AFTER_COMMIT': 'false'});
      final client = await connect();
      await client.subscribe('news');
      await post('rollback=1');
      expect((await client.next())['event'], 'news');
      await client.close();
    });

    test('Channels names carry the Pusher prefixes', () {
      expect(Channels.private('orders.1'), 'private-orders.1');
      expect(Channels.presence('chat.2'), 'presence-chat.2');
      expect(Channels.encrypted('vault'), 'private-encrypted-vault');
    });
  });
}

/// A Pusher client speaking protocol 7, as pusher-js does.
final class _Client {
  _Client(this.socket) {
    socket.listen(
      (message) {
        final frame = jsonDecode(message as String) as Map<String, Object?>;
        if (_waiting.isNotEmpty) {
          _waiting.removeAt(0).complete(frame);
        } else {
          pending.add(frame);
        }
      },
      onDone: () {
        if (!_done.isCompleted) {
          _done.complete();
        }
      },
    );
  }

  /// Connected, without reading `connection_established`.
  static Future<_Client> open(String url) async =>
      _Client(await WebSocket.connect(url));

  static Future<_Client> connect(String url) async {
    final client = await open(url);
    client.established = await client.next();
    return client;
  }

  final WebSocket socket;
  final List<Map<String, Object?>> pending = [];
  final List<Completer<Map<String, Object?>>> _waiting = [];
  final Completer<void> _done = Completer<void>();
  late final Map<String, Object?> established;

  String get socketId =>
      (jsonDecode(established['data']! as String) as Map)['socket_id']!
          as String;

  /// Completes when the server closed the connection.
  Future<void> get done => _done.future.timeout(const Duration(seconds: 10));

  Future<Map<String, Object?>> next() {
    if (pending.isNotEmpty) {
      return Future.value(pending.removeAt(0));
    }
    final waiting = Completer<Map<String, Object?>>();
    _waiting.add(waiting);
    return waiting.future.timeout(const Duration(seconds: 5));
  }

  void send(Map<String, Object?> frame) => socket.add(jsonEncode(frame));

  Future<void> subscribe(String channel) async {
    send({
      'event': 'pusher:subscribe',
      'data': {'channel': channel},
    });
    final frame = await next();
    expect(frame['event'], 'pusher_internal:subscription_succeeded');
  }

  Future<void> close() async {
    await socket.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
