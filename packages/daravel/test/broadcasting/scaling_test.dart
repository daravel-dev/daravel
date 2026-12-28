import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';
import '../http/support/websocket_counts.dart';
import '../support/temp_directory.dart';

const appId = 'app1';
const appKey = 'key1';
const appSecret = 'secret1';

/// Two servers (`REVERB_SCALING_ENABLED`): two applications with their own
/// coordinators, as two machines have, sharing only a database. A client
/// on one sees what happens on the other. On SQLite (one file) the servers
/// poll; on PostgreSQL (`DARAVEL_TEST_PG`) `NOTIFY` wakes them.
void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  group('sqlite file', scalingTests);
  group('an application of a provider', () => scalingTests(provider: true));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () => scalingTests(databaseUrl: url), tags: 'integration');
  }
}

/// What a server that dies leaves in the shared state, and how the others
/// find it: one for each scaling driver.
abstract interface class DyingServers {
  /// The channel state of a server [name], which shares that of [relay] and
  /// has said it is alive.
  Future<ChannelState> start(BroadcastRelay relay, String name);

  /// The server [name] has been silent for longer than is waited for.
  Future<void> silence(BroadcastRelay relay, String name);

  /// Two minutes of the heartbeats of [relay]'s server.
  Future<void> twoMinutes(BroadcastRelay relay);
}

/// [DyingServers] in the database.
final class DatabaseDyingServers implements DyingServers {
  const DatabaseDyingServers();

  @override
  Future<ChannelState> start(BroadcastRelay relay, String name) async {
    final own = (relay as DatabaseBroadcastRelay).state;
    final state = DatabaseChannelState(own.db, server: name);
    await state.beat();
    return state;
  }

  @override
  Future<void> silence(BroadcastRelay relay, String name) =>
      (relay as DatabaseBroadcastRelay).db
          .table('broadcast_servers')
          // And which life of it this is.
          .where('server', 'like', '$name#%')
          .update({'seen_at': 1});

  @override
  Future<void> twoMinutes(BroadcastRelay relay) async {
    final state = (relay as DatabaseBroadcastRelay).state;
    for (var i = 0; i < 12; i++) {
      await state.beat();
    }
    await state.prune();
  }
}

/// Also run on MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart
/// ([configure] registers its driver), and through Redis by
/// daravel_redis/test/scaling_test.dart ([env] picks the driver). With
/// [provider] the application comes from `withBroadcasting(apps:)` alone,
/// without `REVERB_APP_*`.
void scalingTests({
  String? databaseUrl,
  ApplicationBuilder Function(ApplicationBuilder builder)? configure,
  Map<String, String> env = const {},
  bool provider = false,
  DyingServers dying = const DatabaseDyingServers(),
}) {
  late Directory dir;
  final servers = <(Application, ServerEngine)>[];

  Future<ServerEngine> server(
    String id, [
    Map<String, String> more = const {},
  ]) async {
    final builder = Application.configure(basePath: dir.path);
    final app = (configure?.call(builder) ?? builder)
        .withEnv({
          'APP_ENV': 'testing',
          if (databaseUrl == null)
            'DB_DATABASE': '${dir.path}/shared.sqlite'
          else
            'DB_URL': databaseUrl,
          if (!provider) ...{
            'REVERB_APP_ID': appId,
            'REVERB_APP_KEY': appKey,
            'REVERB_APP_SECRET': appSecret,
          },
          'REVERB_SCALING_ENABLED': 'true',
          'REVERB_SCALING_POLL': '20ms',
          'REVERB_SERVER_ID': id,
          ...env,
          ...more,
        })
        .withBroadcasting(
          apps: provider
              ? ListAppProvider([
                  BroadcastApp(id: appId, key: appKey, secret: appSecret),
                ])
              : null,
        )
        .create();
    await app.boot();
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 15),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    servers.add((app, engine));
    return engine;
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_scaling_');
    final first = await server('a');
    // Only these tables: other suites share the test database.
    await servers.first.$1.run(() async {
      final schema = await freshSchema(App.make<DatabaseManager>(), const [
        'broadcast_messages',
        'broadcast_members',
        'broadcast_servers',
        'broadcast_cache',
      ]);
      await const CreateBroadcastingTables().up(schema);
    });
    expect(first.port, isPositive);
    await server('b');
  });

  tearDown(() async {
    for (final (app, engine) in servers.reversed) {
      await engine.stop();
      await app.shutdown();
    }
    servers.clear();
    await deleteTempDirectory(dir);
  });

  Future<_Client> connect(int index) => _Client.connect(
    'ws://127.0.0.1:${servers[index].$2.port}/app/$appKey?protocol=7',
  );

  Future<(int, String)> api(
    int index,
    String method,
    String path, [
    Object? body,
    Map<String, String> query = const {},
  ]) async {
    final text = body == null ? '' : jsonEncode(body);
    final signed = PusherSignature.signRequest(
      key: appKey,
      secret: appSecret,
      method: method,
      path: path,
      body: text,
      query: query,
    );
    final client = HttpClient();
    final request = await client.openUrl(
      method,
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: servers[index].$2.port,
        path: path,
        queryParameters: signed,
      ),
    );
    if (text.isNotEmpty) {
      request.headers.contentType = ContentType.json;
      request.write(text);
    }
    final response = await request.close();
    final result = await response.transform(utf8.decoder).join();
    client.close();
    return (response.statusCode, result);
  }

  Future<Map<String, Object?>> joinPresence(
    _Client client,
    String channel,
    int userId,
    String name,
  ) {
    final data = jsonEncode({
      'user_id': userId,
      'user_info': {'name': name},
    });
    return client.subscribe(
      channel,
      auth: PusherSignature.authorizeChannel(
        key: appKey,
        secret: appSecret,
        socketId: client.socketId,
        channel: channel,
        channelData: data,
      )['auth'],
      channelData: data,
    );
  }

  test('an event published on one server reaches clients of the other, '
      'once, and not the sender\'s socket', () async {
    final onA = await connect(0);
    final onB = await connect(1);
    await onA.subscribe('news');
    await onB.subscribe('news');

    final (status, body) = await api(0, 'POST', '/apps/$appId/events', {
      'name': 'published',
      'data': '{"title":"hi"}',
      'channels': ['news'],
      'socket_id': onA.socketId,
    });
    expect(status, 200, reason: body);
    final received = await onB.next();
    expect(received['event'], 'published');
    expect(received['channel'], 'news');
    // toOthers: the sender's socket on server A gets nothing, and B no copy.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(onA.pending, isEmpty);
    expect(onB.pending, isEmpty);
    await onA.close();
    await onB.close();
  });

  test('the relay started by the first connection keeps relaying after that '
      'connection (its request) has ended', () async {
    // Starts server a's relay, in the zone of this connection's request.
    final first = await connect(0);
    await first.close();
    // The request is over; the relay must still read the other servers.
    await Future<void>.delayed(const Duration(seconds: 2));
    final later = await connect(0);
    await later.subscribe('news');
    final (status, body) = await api(1, 'POST', '/apps/$appId/events', {
      'name': 'published',
      'data': '{"title":"late"}',
      'channels': ['news'],
    });
    expect(status, 200, reason: body);
    final received = await later.next().timeout(const Duration(seconds: 5));
    expect(received['event'], 'published');
    await later.close();
  });

  test('presence members, member_added and member_removed across servers, '
      'and the channels API of either server', () async {
    final teo = await connect(0);
    final ana = await connect(1);

    final first = await joinPresence(teo, 'presence-room', 1, 'Teo');
    expect(_presence(first)['count'], 1);

    final second = await joinPresence(ana, 'presence-room', 2, 'Ana');
    expect(_presence(second)['count'], 2);
    expect(_presence(second)['hash'], {
      '1': {'name': 'Teo'},
      '2': {'name': 'Ana'},
    });

    final added = await teo.next();
    expect(added['event'], 'pusher_internal:member_added');
    expect(jsonDecode(added['data']! as String), {
      'user_id': '2',
      'user_info': {'name': 'Ana'},
    });

    final (status, body) = await api(
      0,
      'GET',
      '/apps/$appId/channels/presence-room',
      null,
      {'info': 'user_count,subscription_count'},
    );
    expect(status, 200);
    expect(jsonDecode(body), {
      'occupied': true,
      'subscription_count': 2,
      'user_count': 2,
    });
    for (final index in [0, 1]) {
      expect(await api(index, 'GET', '/apps/$appId/connections'), (
        200,
        '{"connections":2}',
      ));
    }

    await ana.close();
    final removed = await teo.next();
    expect(removed['event'], 'pusher_internal:member_removed');
    expect(jsonDecode(removed['data']! as String), {'user_id': '2'});
    await teo.close();
  });

  test('terminate_connections on one server closes the connections of the '
      'user on the other', () async {
    final teo = await connect(0);
    final ana = await connect(1);
    await joinPresence(teo, 'presence-room', 1, 'Teo');
    await joinPresence(ana, 'presence-room', 2, 'Ana');
    expect((await teo.next())['event'], 'pusher_internal:member_added');
    expect(await api(0, 'POST', '/apps/$appId/users/2/terminate_connections'), (
      200,
      '{}',
    ));
    final removed = await teo.next();
    expect(removed['event'], 'pusher_internal:member_removed');
    expect(jsonDecode(removed['data']! as String), {'user_id': '2'});
    expect(ana.socket.closeCode, WebSocketStatus.noStatusReceived);
    await teo.close();
  });

  test('a server that stops leaves with its presence members: the clients '
      'of the others are told, and the shared list is right', () async {
    final watcher = await connect(0);
    await joinPresence(watcher, 'presence-room', 0, 'watcher');
    for (var i = 1; i <= 8; i++) {
      await joinPresence(await connect(1), 'presence-room', i, 'm$i');
      expect((await watcher.next())['event'], 'pusher_internal:member_added');
    }

    // The sockets close at random moments of REVERB_DRAIN_SPREAD (2 s), the
    // clients of the shared state only after the last of them.
    final (app, engine) = servers.removeLast();
    await engine.stop();
    await app.shutdown();

    final left = <Object?>{};
    for (var i = 1; i <= 8; i++) {
      final frame = await watcher.next();
      expect(frame['event'], 'pusher_internal:member_removed');
      left.add((jsonDecode(frame['data']! as String) as Map)['user_id']);
    }
    expect(left, {for (var i = 1; i <= 8; i++) '$i'});
    final (status, body) = await api(
      0,
      'GET',
      '/apps/$appId/channels/presence-room/users',
    );
    expect(status, 200, reason: body);
    expect(jsonDecode(body), {
      'users': [
        {'id': '0'},
      ],
    });
    await watcher.close();
  });

  BroadcastRelay relayOf(int index) =>
      servers[index].$1.container.make<BroadcastManager>().server!.relay!;

  // Where the servers keep it (PusherServer.topicOf).
  final room = provider ? '$appId:presence-room' : 'presence-room';

  // Tells nobody.
  Future<void> ghost(
    ChannelState state,
    String socket,
    String user, {
    String? channel,
  }) => state.call('join', {
    'channel': channel ?? room,
    'socket': socket,
    'user_id': user,
    'user_info': {'name': user},
    'max_members': 100,
  });

  Future<(String, Object?)> memberEvent(_Client client) async {
    final frame = await client.next();
    expect(frame['channel'], 'presence-room');
    return (
      '${frame['event']}'.replaceFirst('pusher_internal:', ''),
      (jsonDecode(frame['data']! as String) as Map)['user_id'],
    );
  }

  for (final comesBack in [false, true]) {
    test(
      'the members of a server that was killed leave, and the clients of '
      'the others are told${comesBack ? ', when it comes back' : ''}',
      () async {
        final first = await connect(0); // starts the relays
        final second = await connect(1);
        final killed = await dying.start(relayOf(0), 'killed');
        await ghost(killed, '7.1', '7');
        await ghost(killed, '7.2', '7'); // two tabs, one member
        await ghost(killed, '5.1', '5');
        expect(
          _presence(
            await joinPresence(first, 'presence-room', 0, 'zero'),
          )['ids'],
          unorderedEquals(['7', '5', '0']),
        );
        // User 5 has a connection on a server that lives.
        await joinPresence(second, 'presence-room', 5, 'five');

        if (comesBack) {
          await dying.start(relayOf(1), 'killed');
        } else {
          await dying.silence(relayOf(0), 'killed');
          // Every server looks, at the same time.
          await Future.wait([
            dying.twoMinutes(relayOf(0)),
            dying.twoMinutes(relayOf(1)),
          ]);
        }

        expect(await memberEvent(first), ('member_removed', '7'));
        expect(await memberEvent(second), ('member_removed', '7'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect([...first.pending, ...second.pending], isEmpty);
        final (_, body) = await api(
          1,
          'GET',
          '/apps/$appId/channels/presence-room/users',
        );
        expect(((jsonDecode(body) as Map)['users'] as List).length, 2);
        await first.close();
        await second.close();
      },
    );
  }

  test('clients are told of who joined and left while the messages of it '
      'were lost', () async {
    await server('often', {'REVERB_SCALING_RECONCILE': '300ms'});
    final watcher = await connect(2);
    final other = await dying.start(relayOf(2), 'other');
    await joinPresence(watcher, 'presence-room', 0, 'zero');
    await ghost(other, '7.1', '7');
    expect(await watcher.next(), {
      'event': 'pusher_internal:member_added',
      'data': jsonEncode({
        'user_id': '7',
        'user_info': {'name': '7'},
      }),
      'channel': 'presence-room',
    });
    await other.call('leave', {'channel': room, 'socket': '7.1'});
    expect(await memberEvent(watcher), ('member_removed', '7'));

    // One whose server is silent is left alone until somebody takes that
    // server for dead.
    await ghost(other, '7.2', '7');
    expect(await memberEvent(watcher), ('member_added', '7'));
    await dying.silence(relayOf(2), 'other');
    final late = await connect(2);
    expect(
      _presence(await joinPresence(late, 'presence-room', 1, 'one'))['ids'],
      unorderedEquals(['0', '1']),
    );
    expect(await memberEvent(watcher), ('member_added', '1'));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect([...watcher.pending, ...late.pending], isEmpty);
    await dying.twoMinutes(relayOf(2));
    expect(await memberEvent(watcher), ('member_removed', '7'));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect([...watcher.pending, ...late.pending], isEmpty);
    await watcher.close();
    await late.close();
  });

  test('the members of several channels are read at once, those of silent '
      'servers apart', () async {
    final reader = await dying.start(relayOf(0), 'reader');
    final other = await dying.start(relayOf(0), 'other');
    const busy = 'presence-busy';
    await ghost(reader, '1.1', '1', channel: busy);
    await ghost(other, '1.2', '1', channel: busy);
    await ghost(other, '7.1', '7', channel: busy);
    Future<Object?> read() => reader.call('members', {
      'channels': [busy, 'presence-empty'],
    });
    const nobody = {'members': <String, Object?>{}, 'silent': <String>[]};
    expect(await read(), {
      busy: {
        'members': {
          '1': {'name': '1'},
          '7': {'name': '7'},
        },
        'silent': <String>[],
      },
      'presence-empty': nobody,
    });
    await dying.silence(relayOf(0), 'other');
    expect(await read(), {
      busy: {
        'members': {
          '1': {'name': '1'},
        },
        'silent': ['7'],
      },
      'presence-empty': nobody,
    });
  });

  test('a server that was silent itself waits for the others before it '
      'takes them for dead', () async {
    final client = await connect(0);
    final other = await dying.start(relayOf(0), 'other');
    await ghost(other, '7.1', '7');
    await joinPresence(client, 'presence-room', 0, 'zero');
    // The database, or Redis, was away for every server: this one is the
    // first to be back.
    await dying.silence(relayOf(0), 'other');
    final back = await dying.start(relayOf(0), 'back');
    if (back is DatabaseChannelState) {
      await back.prune();
    }
    await back.call('users', {'channel': room});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(client.pending, isEmpty);
    await client.close();
  });

  test('a user whose first two connections come at once, on two servers, '
      'joins: the others are told', () async {
    final watcher = await connect(0);
    await joinPresence(watcher, 'presence-room', 0, 'watcher');
    final missed = <int>[];
    for (var user = 1; user <= 15; user++) {
      // Both servers may tell of a user (`Presence.OnceRaw` of the models),
      // and what comes through the relay may come after the user has left.
      Future<(String, Object?)> event() async {
        while (true) {
          final event = await memberEvent(watcher);
          if (event.$1 == 'member_removed' || event.$2 == '$user') {
            return event;
          }
        }
      }

      final tabs = [await connect(0), await connect(1)];
      await Future.wait([
        for (final tab in tabs)
          joinPresence(tab, 'presence-room', user, 'user $user'),
      ]);
      try {
        expect(await event(), ('member_added', '$user'));
      } on TimeoutException {
        missed.add(user);
        break;
      }
      await Future.wait([for (final tab in tabs) tab.close()]);
      expect(await event(), ('member_removed', '$user'));
    }
    expect(missed, isEmpty, reason: 'joins nobody heard of');
    await watcher.close();
  });

  test('a cache channel\'s last event reaches a late subscriber of the '
      'other server', () async {
    final (status, _) = await api(0, 'POST', '/apps/$appId/events', {
      'name': 'price',
      'data': '{"price":13}',
      'channel': 'cache-prices',
    });
    expect(status, 200);
    final late = await connect(1);
    await late.subscribe('cache-prices');
    final cached = await late.next();
    expect(cached['event'], 'price');
    await late.close();
  });

  final redis = env['REVERB_SCALING_DRIVER'] == 'redis';

  Future<T> onServer<T>(int index, Future<T> Function(DatabaseManager db) fn) =>
      servers[index].$1.run(() => fn(App.make<DatabaseManager>()));

  test('the group runs on the database it names', () async {
    final config = servers[0].$1.config.section<DatabaseConfig>();
    final driver = config.connections[config.defaultConnection]!.driver;
    final runtime = await onServer(
      0,
      (db) async => (await db.connection()).runtimeType.toString(),
    );
    if (databaseUrl == null) {
      expect((driver, runtime), ('sqlite', 'SqliteDriver'));
    } else {
      // DB_URL gives the default connection (named sqlite) its driver.
      expect(driver, isNot('sqlite'));
      expect(runtime, isNot('SqliteDriver'));
      expect(databaseUrl, startsWith(driver == 'pgsql' ? 'postgres' : driver));
    }
  });

  test('the relay a connection starts reads with no request scope after '
      'that connection ended (Review #149)', () async {
    final scopes = <Scope?>[];
    final stop = await onServer(
      0,
      (db) async => db.listen((event) {
        if (event.sql.contains('broadcast_messages')) {
          scopes.add(Container.currentOrNull?.currentScope);
        }
      }),
    );
    addTearDown(stop);
    final first = await connect(0); // starts server a's relay
    await first.close();
    scopes.clear();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (scopes.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(scopes, isNotEmpty, reason: 'the relay reads');
    expect(scopes, everyElement(isNull), reason: 'not the request\'s scope');
  }, skip: redis ? 'database relay' : false);

  Future<int> memberRows() => onServer(
    0,
    (db) async => (await db.table('broadcast_members').get()).length,
  );

  Future<void> eventually(Future<bool> Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!await condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await condition(), isTrue);
  }

  test('subscribing twice to a channel leaves one member row, and none '
      'after close (#153)', () async {
    final client = await connect(0);
    final first = await joinPresence(client, 'presence-dup', 1, 'Teo');
    final again = await joinPresence(client, 'presence-dup', 1, 'Teo');
    expect(_presence(first)['count'], 1);
    expect(_presence(again)['count'], 1);
    expect(await memberRows(), 1);
    await client.close();
    await eventually(() async => await memberRows() == 0);
    final (_, body) = await api(
      1,
      'GET',
      '/apps/$appId/channels/presence-dup',
      null,
      {'info': 'user_count'},
    );
    expect(jsonDecode(body), {'occupied': false, 'user_count': 0});
  }, skip: redis ? 'database rows' : false);

  test('a worker forgets the members its previous life left (#153)', () async {
    // What a crashed worker of the same name left: its rows count while
    // the process beats, so the respawned worker deletes them.
    final worker = Isolate.current.debugName;
    final instance = worker == null ? 'a' : 'a/$worker';
    await onServer(0, (db) async {
      await db.table('broadcast_members').insert(<String, Object?>{
        'server': instance,
        'socket': '9.9',
        'channel': 'presence-ghost',
        'user_id': '9',
        'user_info': null,
        'created_at': 0,
      });
      await db
          .table('broadcast_servers')
          .upsert(
            <String, Object?>{
              'server': instance,
              'seen_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            },
            const ['server'],
          );
    });
    expect(await memberRows(), 1);
    // The first client starts the relay, whose first beat forgets them.
    final client = await connect(0);
    expect(await memberRows(), 0);
    final (_, body) = await api(
      1,
      'GET',
      '/apps/$appId/channels/presence-ghost',
      null,
      {'info': 'user_count'},
    );
    expect(jsonDecode(body), {'occupied': false, 'user_count': 0});
    await client.close();
  }, skip: redis ? 'database rows' : false);

  test('the members of a server that was killed leave, however many they '
      'are', () async {
    final client = await connect(0); // starts the relay
    await dying.start(relayOf(0), 'killed');
    // More than one statement can write: PostgreSQL takes 65 535 bindings.
    const users = 17000;
    await onServer(0, (db) async {
      for (var from = 0; from < users; from += 1000) {
        await db.table('broadcast_members').insert([
          for (var user = from; user < from + 1000; user++)
            {
              'server': 'killed',
              'socket': '7.$user',
              'channel': room,
              'user_id': '$user',
              'created_at': 1,
            },
        ]);
      }
    });
    await dying.silence(relayOf(0), 'killed');
    await dying.twoMinutes(relayOf(0));
    await onServer(0, (db) async {
      expect(await db.table('broadcast_members').count(), 0);
      expect(
        await db.table('broadcast_messages').where('origin', '').count(),
        users,
      );
    });
    await client.close();
  }, skip: redis ? 'database rows' : false);

  test('a client that goes away while its subscription waits for a lock in '
      'the database is let go at once, and is no member afterwards', () async {
    final watcher = await connect(1);
    await joinPresence(watcher, 'presence-room', 0, 'watcher');
    final stats = servers[0].$1.container.make<ReverbStats>();
    final client = await connect(0);
    expect(stats.connections, 1);
    final (locked, unlock) = (Completer<void>(), Completer<void>());
    final holding = onServer(
      1,
      (db) => db.transaction(() async {
        if (databaseUrl!.startsWith('postgres')) {
          await db.statement(
            'LOCK TABLE broadcast_members IN ACCESS EXCLUSIVE MODE',
          );
        } else {
          await db.table('broadcast_members').lockForUpdate().get();
        }
        locked.complete();
        await unlock.future;
      }),
    );
    await locked.future;
    final failed = expectLater(
      joinPresence(client, 'presence-room', 1, 'gone'),
      throwsA(isA<TimeoutException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await client.close();
    await eventually(() async => stats.connections == 0);
    unlock.complete();
    await holding;
    expect((await watcher.next())['event'], 'pusher_internal:member_added');
    expect((await watcher.next())['event'], 'pusher_internal:member_removed');
    expect(await memberRows(), 1);
    await failed;
    await watcher.close();
    // SQLite waits for its lock without giving up the isolate.
  }, skip: redis || databaseUrl == null ? 'a lock of the database' : false);

  test('an event sent in a transaction that commits after many others is not '
      'lost', () async {
    final client = await connect(1);
    await client.subscribe('news');
    final (sent, commit) = (Completer<void>(), Completer<void>());
    final slow = onServer(
      0,
      (db) => db.transaction(() async {
        await App.make<BroadcastManager>().send(
          'slow',
          ['news'],
          const {'n': 0},
          afterCommit: false,
        );
        sent.complete();
        await commit.future;
      }),
    );
    await sent.future;
    // They take the ids after it, and commit before it.
    const others = 100;
    for (var i = 0; i < others; i++) {
      await relayOf(0).send('news', '\n{"event":"fast","data":$i}');
    }
    for (var i = 0; i < others; i++) {
      expect((await client.next())['data'], i);
    }
    commit.complete();
    await slow;
    expect((await client.next())['event'], 'slow');
    // Once, and what comes after it too.
    await relayOf(0).send('news', '\n{"event":"last","data":0}');
    expect((await client.next())['event'], 'last');
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(client.pending, isEmpty);
    await client.close();
  }, skip: redis || databaseUrl == null ? 'transactions at once' : false);

  test('an idle relay reads less and less often, and close() waits for '
      'its loop (#153)', () async {
    final client = await connect(0); // starts server a's relay
    var reads = 0;
    await onServer(0, (db) async {
      db.listen((event) {
        if (event.sql.contains('broadcast_messages')) {
          reads++;
        }
      });
    });
    // At REVERB_SCALING_POLL=20ms an idle relay read about 75 times in
    // 1.5 s; backing off to one read a second it reads a handful.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(reads, lessThan(15));
    await client.close();
    final relay = servers[0].$1.container
        .make<BroadcastManager>()
        .server!
        .relay!;
    await relay.close();
    final after = reads;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(reads, after, reason: 'nothing reads after close()');
  }, skip: redis ? 'database relay' : false);
}

Map<String, Object?> _presence(Map<String, Object?> succeeded) =>
    (jsonDecode(succeeded['data']! as String)
            as Map<String, Object?>)['presence']!
        as Map<String, Object?>;

final class _Client {
  _Client(this.socket) {
    socket.listen((message) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(frame);
      } else {
        pending.add(frame);
      }
    });
  }

  static Future<_Client> connect(String url) async {
    final client = _Client(await WebSocket.connect(url));
    client.established = await client.next();
    return client;
  }

  final WebSocket socket;
  final List<Map<String, Object?>> pending = [];
  final List<Completer<Map<String, Object?>>> _waiting = [];
  late final Map<String, Object?> established;

  String get socketId =>
      (jsonDecode(established['data']! as String)
              as Map<String, Object?>)['socket_id']!
          as String;

  Future<Map<String, Object?>> next() {
    if (pending.isNotEmpty) {
      return Future.value(pending.removeAt(0));
    }
    final waiting = Completer<Map<String, Object?>>();
    _waiting.add(waiting);
    return waiting.future.timeout(const Duration(seconds: 5));
  }

  void send(Map<String, Object?> frame) => socket.add(jsonEncode(frame));

  Future<Map<String, Object?>> subscribe(
    String channel, {
    String? auth,
    String? channelData,
  }) async {
    send({
      'event': 'pusher:subscribe',
      'data': {'channel': channel, 'auth': ?auth, 'channel_data': ?channelData},
    });
    final frame = await next();
    expect(frame['event'], 'pusher_internal:subscription_succeeded');
    return frame;
  }

  Future<void> close() async {
    await socket.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
