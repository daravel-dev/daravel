import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// The last event of a cache channel, for a client of another server than the
/// one it was sent from: the servers share it at once, and hear of the events
/// themselves with the next read of the relay.
void main() {
  late Directory dir;
  late Application app;
  final servers = <PusherServer>[];
  final broadcasters = <Broadcaster>[];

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
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// The server [name], which reads what the others send every [poll].
  PusherServer server(String name, Duration poll) {
    final db = App.make<DatabaseManager>();
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    final broadcaster = Broadcaster(channel);
    broadcasters.add(broadcaster);
    final state = DatabaseChannelState(db, server: name);
    final server = PusherServer(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
      broadcaster,
      channel,
      state: state,
      relay: DatabaseBroadcastRelay(db, state: state, poll: poll),
    );
    servers.add(server);
    return server;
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

  test('comes once, and nothing older after it', () async {
    await app.run(() async {
      final a = server('a', const Duration(milliseconds: 20));
      final b = server('b', const Duration(milliseconds: 700));
      final (socket, frames) = await connect(b);
      // Between two reads of its relay.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await a.publish('price', ['cache-price'], '100');
      await a.publish('price', ['cache-price'], '110');
      subscribe(socket, 'cache-price');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await a.publish('price', ['cache-price'], '120');
      await a.publish('end', ['cache-price'], '');
      expect(await prices(frames), ['100', '110', '120']);
    });
  });

  test('comes to a client after all servers have heard of it', () async {
    await app.run(() async {
      final a = server('a', const Duration(milliseconds: 20));
      final b = server('b', const Duration(milliseconds: 20));
      final (_, _) = await connect(b);
      await a.publish('price', ['cache-price'], '100');
      await a.publish('price', ['cache-price'], '110');
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      final (socket, frames) = await connect(b);
      final watch = Stopwatch()..start();
      subscribe(socket, 'cache-price');
      await frames.moveNext();
      await frames.moveNext();
      expect(frames.current['data'], '110');
      expect(watch.elapsedMilliseconds, lessThan(600), reason: 'not a poll');
      await a.publish('end', ['cache-price'], '');
      expect(await prices(frames), isEmpty);
    });
  });
}
