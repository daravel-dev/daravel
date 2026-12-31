import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';
import 'cluster_races_test.dart' show RacingDriver, SqlGate;

/// The last event of a cache channel, for a client of another server than the
/// one it was sent from: the servers share it at once, and hear of the events
/// themselves with the next read of the relay.
void main() {
  late Directory dir;
  late Application app;
  final servers = <PusherServer>[];
  final broadcasters = <Broadcaster>[];
  final managers = <DatabaseManager>[];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_cache_relay_');
    app = Application.configure(basePath: dir.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': '${dir.path}/relay.sqlite',
    }).create();
    await app.boot();
    await app.run(() async {
      final schema = await freshSchema(App.make<DatabaseManager>(), const [
        'broadcast_messages',
        'broadcast_members',
        'broadcast_servers',
        'broadcast_cache',
      ]);
      await const CreateBroadcastingTables().up(schema);
    });
  });

  tearDown(() async {
    for (final server in servers) {
      await server.close();
    }
    for (final broadcaster in broadcasters) {
      await broadcaster.close();
    }
    servers.clear();
    broadcasters.clear();
    for (final manager in managers) {
      await manager.closeAll();
    }
    managers.clear();
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// The server [name], and its relay, which reads what the others send as it
  /// starts and when it is asked to: no test waits for a poll. Its statements
  /// pass [gate].
  (PusherServer, DatabaseBroadcastRelay) server(String name, [SqlGate? gate]) {
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(
            driver: 'sqlite',
            database: '${dir.path}/relay.sqlite',
          ),
        },
      ),
      drivers: {
        'sqlite': (name, connection) => RacingDriver(
          SqliteDriver.fromConfig(name, connection),
          gate ?? SqlGate(),
        ),
      },
    );
    managers.add(db);
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    final broadcaster = Broadcaster(channel);
    broadcasters.add(broadcaster);
    final state = DatabaseChannelState(db, server: name);
    final relay = DatabaseBroadcastRelay(
      db,
      state: state,
      poll: const Duration(hours: 1),
    );
    final server = PusherServer(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
      broadcaster,
      channel,
      state: state,
      relay: relay,
    );
    servers.add(server);
    return (server, relay);
  }

  /// A client of [server], connected, and the frames it gets.
  Future<(WebSocket, StreamIterator<Map<String, Object?>>)> connect(
    PusherServer server,
  ) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      await server.connect(
        await WebSocketTransformer.upgrade(request),
        Request.fake(path: '/app/key'),
        'key',
      );
    });
    final socket = await WebSocket.connect('ws://127.0.0.1:${http.port}/');
    addTearDown(socket.close);
    final frames = StreamIterator(
      socket.map((m) => jsonDecode(m as String) as Map<String, Object?>),
    );
    await frames.moveNext();
    expect(frames.current['event'], 'pusher:connection_established');
    return (socket, frames);
  }

  void subscribe(WebSocket socket, String channel) => socket.add(
    jsonEncode({
      'event': 'pusher:subscribe',
      'data': {'channel': channel},
    }),
  );

  /// What [frames] brings of the event `price`, up to `end`.
  Future<List<Object?>> prices(
    StreamIterator<Map<String, Object?>> frames,
  ) async {
    final data = <Object?>[];
    while (await frames.moveNext().timeout(const Duration(seconds: 5))) {
      switch (frames.current['event']) {
        case 'end':
          return data;
        case 'price':
          data.add(frames.current['data']);
        case 'pusher:cache_miss':
          data.add('none');
      }
    }
    return data;
  }

  // With more of them than one read takes in front, too.
  for (final others in [0, 999, 2500]) {
    test('comes once, and nothing older after it, behind $others other '
        'events', () async {
      await app.run(() async {
        final (a, _) = server('a');
        final (b, relay) = server('b');
        final (socket, frames) = await connect(b);
        await relay.caughtUp();
        // It reads nothing before it is asked.
        final messages = App.make<DatabaseManager>().table(
          'broadcast_messages',
        );
        for (var i = 0; i < others; i += 500) {
          await messages.insert([
            for (var j = i; j < others && j < i + 500; j++)
              {
                'origin': 'c',
                'channel': 'news',
                'frame': '\\n{}',
                'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              },
          ]);
        }
        await a.publish('price', ['cache-price'], '100');
        await a.publish('price', ['cache-price'], '110');
        subscribe(socket, 'cache-price');
        await frames.moveNext();
        expect(frames.current['event'], contains('subscription_succeeded'));
        final got = prices(frames);
        await relay.caughtUp();
        await a.publish('price', ['cache-price'], '120');
        await a.publish('end', ['cache-price'], '');
        await relay.caughtUp();
        expect(await got, ['100', '110', '120']);
      });
    });
  }

  test('comes also while the relay stands still, which costs all who wait one '
      'second together', () async {
    await app.run(() async {
      final (a, _) = server('a');
      final gate = SqlGate();
      final (b, relay) = server('b', gate);
      final (socket, frames) = await connect(b);
      await relay.caughtUp();
      await a.publish('price', ['cache-price'], '100');
      final held = gate.hold(
        RegExp('^select.*broadcast_messages', caseSensitive: false),
      );
      final first = relay.caughtUp();
      await held.reached;
      final waiting = {for (var i = 0; i < 5; i++) relay.caughtUp()};
      subscribe(socket, 'cache-price');
      await frames.moveNext();
      await frames.moveNext().timeout(const Duration(seconds: 5));
      await Future.wait([first, ...waiting])
          .timeout(const Duration(seconds: 5));
      held.open();
      expect(waiting, hasLength(1), reason: 'one future for all of them');
      expect(frames.current['data'], '100');
      await a.publish('end', ['cache-price'], '');
      await relay.caughtUp();
      expect(await prices(frames), ['100'], reason: 'in its place');
    });
  });

  test('who asks after that second waits anew', () async {
    await app.run(() async {
      final gate = SqlGate();
      final (b, relay) = server('b', gate);
      await connect(b);
      await relay.caughtUp();
      final held = gate.hold(
        RegExp('^select.*broadcast_messages', caseSensitive: false),
      );
      final first = relay.caughtUp();
      await held.reached;
      final second = relay.caughtUp();
      await Future.wait([first, second]).timeout(const Duration(seconds: 5));
      var through = false;
      final third = relay.caughtUp().then((_) => through = true);
      await pumpEventQueue();
      expect(through, isFalse);
      held.open();
      await third.timeout(const Duration(seconds: 5));
    });
  });

  test('comes to a client after all servers have heard of it', () async {
    await app.run(() async {
      final (a, _) = server('a');
      final (b, relay) = server('b');
      await connect(b);
      await a.publish('price', ['cache-price'], '100');
      await a.publish('price', ['cache-price'], '110');
      await relay.caughtUp();
      final (socket, frames) = await connect(b);
      subscribe(socket, 'cache-price');
      await frames.moveNext();
      // The next poll is an hour away.
      await frames.moveNext().timeout(const Duration(seconds: 5));
      expect(frames.current['data'], '110');
      await a.publish('end', ['cache-price'], '');
      await relay.caughtUp();
      expect(await prices(frames), isEmpty);
    });
  });
}
