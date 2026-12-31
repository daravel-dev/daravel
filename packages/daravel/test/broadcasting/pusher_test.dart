import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/broadcasting/secretbox.dart';
import 'package:test/test.dart';

import '../http/support/raw_ws_client.dart';
import '../http/support/websocket_counts.dart';

final class Member implements Authenticatable {
  const Member(this.id, this.name);
  final int id;
  final String name;
  @override
  Object get authIdentifier => id;
  @override
  String get authIdentifierName => 'id';
  @override
  String? get authPassword => null;
  @override
  String get authPasswordName => 'password';
  @override
  String? get rememberToken => null;
}

final class OrderShipped with ShouldBroadcast {
  OrderShipped(this.id);
  final int id;
  @override
  List<String> broadcastOn() => ['private-orders.$id'];
  @override
  Map<String, Object?> broadcastWith() => {'id': id, 'status': 'shipped'};
}

const String appId = '42';
const String appKey = 'daravel-key';
const String appSecret = 'daravel-secret';
final List<int> masterKey = List.filled(32, 0x2a);

/// base64 of 32 0x2a bytes ([masterKey]).
const String masterKeyBase64 = 'KioqKioqKioqKioqKioqKioqKioqKioqKioqKioqKio=';

void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  late Application app;
  late ServerEngine engine;

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'REVERB_APP_ID': appId,
          'REVERB_APP_KEY': appKey,
          'REVERB_APP_SECRET': appSecret,
          'REVERB_ENCRYPTION_MASTER_KEY_BASE64': masterKeyBase64,
          'REVERB_MAX_BUFFERED_BYTES': '65536',
          'REVERB_APP_MAX_CHANNELS_PER_CONNECTION': '3',
        })
        .withAuth((auth) {
          auth.register(
            'token',
            ClosureGuard<Member>(
              name: 'token',
              resolver: (request) => switch (request.bearerToken()) {
                'user-1' => const Member(1, 'Teo'),
                'user-2' => const Member(2, 'Ana'),
                _ => null,
              },
            ),
          );
        })
        .withBroadcasting(
          channels: (channels) {
            channels
              ..channel('orders.{id}', (user, p) => p['id'] == '7')
              ..channel(
                'info.{kind}',
                (user, p) => switch (p['kind']) {
                  'set' => {7, 9},
                  'lazy' => [1, 2, 3].where((id) => id > 1),
                  'values' => {
                    'roles': {'admin'},
                    'since': DateTime.utc(2026, 12, 31, 7, 30),
                    'level': LogLevel.info,
                  },
                  'own' => {'tags': _Tags(), 'level': _Level.high},
                  'broken' => {'tags': _Broken()},
                  'object' => {'user': Object()},
                  _ => const Duration(seconds: 1),
                },
              )
              ..channel(
                'cache-chat.{room}',
                (user, p) => {'name': (user as Member).name},
              )
              ..channel(
                'chat.{room}',
                (user, p) => {'name': (user as Member).name},
              );
          },
        )
        .withRouting(
          api: (r) {
            r.post('/ship/{id}', (request) async {
              await Event.dispatch(OrderShipped(request.param<int>('id')));
              return Response.noContent();
            });
            // What toOthers() keeps of the request's X-Socket-ID.
            r.post('/others', (request) async {
              final event = OrderShipped(1)..toOthers();
              return Response.json({'socket': event.broadcastSocket});
            });
          },
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 5),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
  });

  tearDown(() async {
    await engine.stop();
    await app.shutdown();
  });

  Future<_Client> connect([String key = appKey]) =>
      _Client.connect('ws://127.0.0.1:${engine.port}/app/$key?protocol=7');

  /// Laravel's `/broadcasting/auth`, as Echo calls it.
  Future<(int, Map<String, Object?>)> authorize(
    String socketId,
    String channel, {
    String? token,
  }) async {
    final client = HttpClient();
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/broadcasting/auth'),
    );
    request.headers
      ..contentType = ContentType('application', 'x-www-form-urlencoded')
      ..set('accept', 'application/json');
    if (token != null) {
      request.headers.set('authorization', 'Bearer $token');
    }
    request.write('socket_id=$socketId&channel_name=$channel');
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    client.close();
    return (response.statusCode, jsonDecode(body) as Map<String, Object?>);
  }

  /// A signed API call, as pusher-php-server makes it.
  Future<(int, String)> api(
    String method,
    String path,
    Object? body, {
    String secret = appSecret,
    Map<String, String> query = const {},
  }) async {
    final text = body == null ? '' : jsonEncode(body);
    final signed = PusherSignature.signRequest(
      key: appKey,
      secret: secret,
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
        port: engine.port,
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

  Future<void> trigger(
    String name,
    List<String> channels,
    Object data, {
    String? socketId,
  }) async {
    final (status, body) = await api('POST', '/apps/$appId/events', {
      'name': name,
      'data': jsonEncode(data),
      'channels': channels,
      'socket_id': ?socketId,
    });
    expect(status, 200, reason: body);
  }

  test(
    'connection_established, ping and errors as Reverb sends them',
    () async {
      final client = await connect();
      expect(client.socketId, matches(RegExp(r'^\d+\.\d+$')));
      expect(client.activityTimeout, 30);

      client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect(await client.next(), {'event': 'pusher:pong'});

      client.socket.add('not json');
      expect(await client.next(), {
        'event': 'pusher:error',
        'data': jsonEncode({'code': 4200, 'message': 'Invalid message format'}),
      });
      await client.close();

      final wrong = await connect('nope');
      expect(wrong.established['event'], 'pusher:error');
      expect(jsonDecode(wrong.established['data']! as String), {
        'code': 4001,
        'message': 'Application does not exist',
      });
      await wrong.close();
    },
  );

  test('a public channel receives events from the HTTP API', () async {
    final client = await connect();
    await client.subscribe('news');
    await trigger('App\\Events\\Published', ['news'], {'title': 'Hello'});
    final frame = await client.next();
    expect(frame['event'], r'App\Events\Published');
    expect(frame['channel'], 'news');
    expect(jsonDecode(frame['data']! as String), {'title': 'Hello'});
    await client.close();
  });

  test('the HTTP API refuses bad signatures, unknown apps and old requests', () async {
    final event = {
      'name': 'x',
      'data': '{}',
      'channels': ['news'],
    };
    expect(
      (await api('POST', '/apps/$appId/events', event, secret: 'wrong')).$1,
      401,
    );
    expect((await api('POST', '/apps/7/events', event)).$1, 404);
    final old = {
      'auth_timestamp':
          '${DateTime.now().subtract(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000}',
    };
    // The signature covers the old timestamp, so only the age refuses it.
    final (status, _) = await api(
      'POST',
      '/apps/$appId/events',
      event,
      query: old,
    );
    expect(status, 200, reason: 'signRequest sets a fresh timestamp');
    expect(
      PusherSignature.verifyRequest(
        secret: appSecret,
        method: 'POST',
        path: '/apps/$appId/events',
        query: {
          ...PusherSignature.signRequest(
            key: appKey,
            secret: appSecret,
            method: 'POST',
            path: '/apps/$appId/events',
          ),
          ...old,
        },
        body: '',
      ),
      isFalse,
    );
    expect((await api('POST', '/apps/$appId/events', {'name': 'x'})).$1, 422);
  });

  test('the HTTP API refuses channels that are no names, and none at '
      'all', () async {
    final client = await connect();
    await client.subscribe('null');
    await client.subscribe('news');
    for (final channels in [
      [null, 42, 'news'],
      ['news', <String>[]],
      <String>[],
    ]) {
      final (status, body) = await api('POST', '/apps/$appId/events', {
        'name': 'x',
        'data': '{}',
        'channels': channels,
      });
      expect(status, 422, reason: '$channels: $body');
    }
    await trigger('end', ['news'], const <String, Object?>{});
    expect((await client.next())['event'], 'end', reason: 'nothing was sent');
    await client.close();
  });

  test(
    '/broadcasting/auth signs private channels the callback allows',
    () async {
      final client = await connect();
      final (status, body) = await authorize(
        client.socketId,
        'private-orders.7',
        token: 'user-1',
      );
      expect(status, 200);
      expect(body['auth'], startsWith('$appKey:'));
      expect(
        PusherSignature.verifyChannel(
          secret: appSecret,
          socketId: client.socketId,
          channel: 'private-orders.7',
          auth: body['auth'] as String?,
        ),
        isTrue,
      );
      expect(
        (await authorize(
          client.socketId,
          'private-orders.8',
          token: 'user-1',
        )).$1,
        403,
      );
      expect((await authorize(client.socketId, 'private-orders.7')).$1, 401);
      expect(
        (await authorize(
          client.socketId,
          'private-unknown',
          token: 'user-1',
        )).$1,
        403,
      );

      await client.subscribe('private-orders.7', auth: body['auth']! as String);
      await client.close();
    },
  );

  test('user_info is what a response would write, a set as the list that '
      'PHP has for it', () async {
    Future<Object?> info(String kind) async {
      final (status, body) = await authorize(
        '1.1',
        'presence-info.$kind',
        token: 'user-1',
      );
      expect(status, 200, reason: kind);
      final data = jsonDecode(body['channel_data']! as String) as Map;
      return data['user_info'];
    }

    expect(await info('own'), {
      'tags': ['public'],
      'level': 3,
    }, reason: 'what an object says itself goes first');
    expect(await info('set'), [7, 9]);
    expect(await info('lazy'), [2, 3]);
    expect(await info('values'), {
      'roles': ['admin'],
      'since': '2026-12-31T07:30:00.000000Z',
      'level': 'info',
    });
  });

  test('user_info that has no JSON is a 500 whose log names the channel and '
      'what a callback may return', () async {
    final logs = await app.run(() async {
      final spy = Log.spy();
      final statuses = [
        for (final kind in ['object', 'duration', 'broken'])
          (await app.handle(
            Request.fake(
              method: 'POST',
              path: '/broadcasting/auth',
              headers: const {
                'authorization': 'Bearer user-1',
                'content-type': 'application/json',
                'accept': 'application/json',
              },
              body: '{"socket_id":"1.1","channel_name":"presence-info.$kind"}',
            ),
          )).status,
      ];
      expect(statuses, [500, 500, 500]);
      return spy;
    });
    final errors = [
      for (final record in logs.matching(LogLevel.error)) '${record.error}',
    ];
    expect(errors, [
      allOf(
        contains('[presence-info.object]'),
        contains('gave a value of type Object'),
        contains('a map of strings, numbers'),
      ),
      allOf(contains('[presence-info.duration]'), contains('Duration')),
      // Its toJson() is at fault, not its lack.
      allOf(contains('[presence-info.broken]'), contains('_Broken')),
    ]);
  });

  // Pusher: at most 164 characters, prefixes included, of `A-Z a-z 0-9`

  // and `_ - = @ , . ;`. A longer name never reaches the channel patterns,
  // whose matching time grows with it.
  test('/broadcasting/auth refuses a name Pusher does not allow', () async {
    final client = await connect();
    Future<int> status(String channel) async =>
        (await authorize(client.socketId, channel, token: 'user-1')).$1;
    const prefix = 'private-chat.';
    expect(status('$prefix${'r' * (164 - prefix.length)}'), completion(200));
    expect(
      await status('$prefix${'r' * (165 - prefix.length)}'),
      403,
      reason: '165 characters',
    );
    expect(await status('${prefix}r%23oom'), 403, reason: '# is reserved');
    expect(
      await status('$prefix${'r' * 100000}'),
      403,
      reason: 'answered at once, not matched',
    );
    await client.close();
  });

  test('a private channel needs a valid signature', () async {
    final client = await connect();
    client.send({
      'event': 'pusher:subscribe',
      'data': {'channel': 'private-orders.7', 'auth': '$appKey:forged'},
    });
    final frame = await client.next();
    expect(frame['event'], 'pusher:error');
    expect(jsonDecode(frame['data']! as String), {
      'code': 4009,
      'message': 'Connection is unauthorized',
    });
    final told = await client.next();
    expect(told['event'], 'pusher:subscription_error');
    expect(told['channel'], 'private-orders.7');
    await client.close();
  });

  test('presence channels: members, member_added and member_removed', () async {
    final teo = await connect();
    final (_, teoAuth) = await authorize(
      teo.socketId,
      'presence-chat.1',
      token: 'user-1',
    );
    final joined = await teo.subscribe(
      'presence-chat.1',
      auth: teoAuth['auth']! as String,
      channelData: teoAuth['channel_data']! as String,
    );
    expect(jsonDecode(teoAuth['channel_data']! as String), {
      'user_id': '1',
      'user_info': {'name': 'Teo'},
    });
    expect(jsonDecode(joined['data']! as String), {
      'presence': {
        'count': 1,
        'ids': ['1'],
        'hash': {
          '1': {'name': 'Teo'},
        },
      },
    });

    final ana = await connect();
    final (_, anaAuth) = await authorize(
      ana.socketId,
      'presence-chat.1',
      token: 'user-2',
    );
    final anaJoined = await ana.subscribe(
      'presence-chat.1',
      auth: anaAuth['auth']! as String,
      channelData: anaAuth['channel_data']! as String,
    );
    expect(
      (jsonDecode(anaJoined['data']! as String) as Map)['presence'],
      containsPair('ids', ['1', '2']),
    );
    final added = await teo.next();
    expect(added['event'], 'pusher_internal:member_added');
    expect(jsonDecode(added['data']! as String), {
      'user_id': '2',
      'user_info': {'name': 'Ana'},
    });

    // Teo in a second tab: one member, so nobody hears member_added.
    final teo2 = await connect();
    final (_, teo2Auth) = await authorize(
      teo2.socketId,
      'presence-chat.1',
      token: 'user-1',
    );
    await teo2.subscribe(
      'presence-chat.1',
      auth: teo2Auth['auth']! as String,
      channelData: teo2Auth['channel_data']! as String,
    );
    await teo2.close();

    await ana.close();
    final removed = await teo.next();
    expect(removed['event'], 'pusher_internal:member_removed');
    expect(jsonDecode(removed['data']! as String), {'user_id': '2'});
    await teo.close();
  });

  test('a member without user_info has an empty one in the list', () async {
    final client = await connect();
    const data = '{"user_id":"9"}';
    final joined = await client.subscribe(
      'presence-chat.1',
      auth: PusherSignature.authorizeChannel(
        key: appKey,
        secret: appSecret,
        socketId: client.socketId,
        channel: 'presence-chat.1',
        channelData: data,
      )['auth']!,
      channelData: data,
    );
    // As Reverb: Echo's here() reads the fields of each.
    expect((jsonDecode(joined['data']! as String) as Map)['presence'], {
      'count': 1,
      'ids': ['9'],
      'hash': {'9': <String, Object?>{}},
    });
    await client.close();
  });

  test('member events another server sent late are not repeated', () async {
    // Across servers a member event can arrive after the subscription's
    // snapshot already holds its change (it travelled through the relay);
    // the client must not hear that a member it has joined, or left.
    final teo = await connect();
    final (_, teoAuth) = await authorize(
      teo.socketId,
      'presence-chat.1',
      token: 'user-1',
    );
    await teo.subscribe(
      'presence-chat.1',
      auth: teoAuth['auth']! as String,
      channelData: teoAuth['channel_data']! as String,
    );
    final broadcaster = app.container.make<Broadcaster>();
    void relayed(String event, String userId) => broadcaster.deliverLocally(
      'presence-chat.1',
      '\n${jsonEncode({
        'event': 'pusher_internal:$event',
        'data': jsonEncode({
          'user_id': userId,
          'user_info': {'name': userId},
        }),
        'channel': 'presence-chat.1',
      })}',
    );

    relayed('member_added', '1'); // in the snapshot already
    relayed('member_removed', '9'); // never a member
    relayed('member_added', '3'); // new: heard
    relayed('member_added', '3'); // the same again
    relayed('member_removed', '3'); // heard
    relayed('member_removed', '3'); // the same again
    final added = await teo.next();
    expect(added['event'], 'pusher_internal:member_added');
    expect((jsonDecode(added['data']! as String) as Map)['user_id'], '3');
    final removed = await teo.next();
    expect(removed['event'], 'pusher_internal:member_removed');
    expect((jsonDecode(removed['data']! as String) as Map)['user_id'], '3');
    // Nothing else came in between: the next frame is the sentinel.
    relayed('member_added', '4');
    final sentinel = await teo.next();
    expect((jsonDecode(sentinel['data']! as String) as Map)['user_id'], '4');
    await teo.close();
  });

  test('a client on a presence channel is not told that it left', () async {
    // The user's other connection left as this one joined, and its
    // member_removed arrives after the list that holds the user again.
    final teo = await connect();
    final (_, teoAuth) = await authorize(
      teo.socketId,
      'presence-chat.1',
      token: 'user-1',
    );
    await teo.subscribe(
      'presence-chat.1',
      auth: teoAuth['auth']! as String,
      channelData: teoAuth['channel_data']! as String,
    );
    final broadcaster = app.container.make<Broadcaster>();
    void late(String event, String userId) => broadcaster.deliverLocally(
      'presence-chat.1',
      '\n${jsonEncode({
        'event': 'pusher_internal:$event',
        'data': jsonEncode({'user_id': userId}),
        'channel': 'presence-chat.1',
      })}',
    );

    late('member_removed', '1');
    late('member_added', '4');
    final next = await teo.next();
    expect(next['event'], 'pusher_internal:member_added');
    expect((jsonDecode(next['data']! as String) as Map)['user_id'], '4');
    await teo.close();
  });

  test('one publish on a presence channel is read once, however many '
      'connections get it, and each still hears what is new to it', () async {
    const room = 'presence-chat.1';
    final clients = <_Client>[];
    for (var i = 0; i < 6; i++) {
      final client = await connect();
      final (_, auth) = await authorize(
        client.socketId,
        room,
        token: i == 0 ? 'user-1' : 'user-2',
      );
      await client.subscribe(
        room,
        auth: auth['auth']! as String,
        channelData: auth['channel_data']! as String,
      );
      clients.add(client);
    }
    // The first heard Ana join; the others joined after that.
    expect(
      (await clients.first.next())['event'],
      'pusher_internal:member_added',
    );

    final server = app.container.make<BroadcastManager>().server!;
    final before = server.framesDecoded;
    for (var i = 0; i < 5; i++) {
      await server.publish(
        'order.shipped',
        [room],
        {'id': i},
        exceptSocket: clients.last.socketId,
      );
    }
    for (final client in clients.take(5)) {
      for (var i = 0; i < 5; i++) {
        final frame = await client.next();
        expect(frame['event'], 'order.shipped');
        expect(jsonDecode(frame['data']! as String), {'id': i});
      }
    }
    expect(server.framesDecoded - before, 5);

    // Two publishes at once, one of them of another channel, and a member
    // event: to each the right frame, in order.
    await clients.first.subscribe('news');
    final broadcaster = app.container.make<Broadcaster>();
    final relayed = server.framesDecoded;
    broadcaster
      ..deliverLocally(
        room,
        '\n${jsonEncode({
          'channel': room,
          'data': jsonEncode({'user_id': '3'}),
          // Not first: another server may write the keys in any order.
          'event': 'pusher_internal:member_added',
        })}',
      )
      ..deliverLocally(
        'news',
        '\n${jsonEncode({'event': 'headline', 'channel': 'news'})}',
      )
      ..deliverLocally(
        room,
        '\n${jsonEncode({
          'event': 'pusher_internal:member_added',
          'data': jsonEncode({'user_id': '3'}),
          'channel': room,
        })}',
      )
      ..deliverLocally(
        room,
        '\n${jsonEncode({'event': 'last', 'channel': room})}',
      );
    for (final client in clients) {
      final events = [
        for (var i = 0; i < (client == clients.first ? 3 : 2); i++)
          (await client.next())['event'],
      ];
      expect(events.where((event) => event != 'headline'), [
        'pusher_internal:member_added',
        'last',
      ], reason: 'the sender of the publishes above included');
      expect(events.contains('headline'), client == clients.first);
    }
    expect(server.framesDecoded - relayed, 3, reason: 'by a relay too');
    for (final client in clients) {
      await client.close();
    }
  });

  test('client events reach the others on private channels only', () async {
    Future<_Client> join() async {
      final client = await connect();
      final (_, body) = await authorize(
        client.socketId,
        'private-orders.7',
        token: 'user-1',
      );
      await client.subscribe('private-orders.7', auth: body['auth']! as String);
      await client.subscribe('news');
      return client;
    }

    final a = await join();
    final b = await join();
    a
      ..send({
        'event': 'client-typing',
        'channel': 'news',
        'data': {'who': 'a'},
      })
      ..send({
        'event': 'client-typing',
        'channel': 'private-orders.7',
        'data': {'who': 'a'},
      });
    final whisper = await b.next();
    expect(whisper, {
      'event': 'client-typing',
      'channel': 'private-orders.7',
      'data': {'who': 'a'},
    });
    // Not back to the sender, and nothing on the public channel.
    a.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect(await a.next(), {'event': 'pusher:pong'});
    await a.close();
    await b.close();
  });

  test('a client event on a presence channel says who sent it', () async {
    Future<_Client> join(String token) async {
      final client = await connect();
      final (_, body) = await authorize(
        client.socketId,
        'presence-chat.1',
        token: token,
      );
      await client.subscribe(
        'presence-chat.1',
        auth: body['auth']! as String,
        channelData: body['channel_data']! as String,
      );
      return client;
    }

    final teo = await join('user-1');
    final ana = await join('user-2');
    expect((await teo.next())['event'], 'pusher_internal:member_added');
    ana.send({
      'event': 'client-typing',
      'channel': 'presence-chat.1',
      'data': {'typing': true},
      // Not the sender's to say.
      'user_id': '1',
    });
    expect(await teo.next(), {
      'event': 'client-typing',
      'channel': 'presence-chat.1',
      'data': {'typing': true},
      'user_id': '2',
    });
    await teo.close();
    await ana.close();
  });

  test('a client event on a channel that was not joined is a 4009', () async {
    final client = await connect();
    client.send({
      'event': 'client-typing',
      'channel': 'private-orders.7',
      'data': {'who': 'a'},
    });
    expect(await client.next(), {
      'event': 'pusher:error',
      'data': jsonEncode({
        'code': 4009,
        'message': 'The client is not a member of the specified channel.',
      }),
    });
    // The connection stays.
    client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect(await client.next(), {'event': 'pusher:pong'});
    await client.close();
  });

  test('events and batch_events answer the info they are asked for', () async {
    final client = await connect();
    await client.subscribe('news');
    final (_, auth) = await authorize(
      client.socketId,
      'presence-chat.1',
      token: 'user-2',
    );
    await client.subscribe(
      'presence-chat.1',
      auth: auth['auth']! as String,
      channelData: auth['channel_data']! as String,
    );
    Future<Object?> post(String path, Object body, [int answer = 200]) async {
      final (status, text) = await api('POST', '/apps/$appId/$path', body);
      expect(status, answer, reason: text);
      return jsonDecode(text);
    }

    final event = {'name': 'published', 'data': '{}'};
    final news = {...event, 'channel': 'news'};
    expect(
      await post('events', {
        ...event,
        'channels': ['news', 'presence-chat.1', 'empty'],
        'info': 'user_count,subscription_count',
      }),
      {
        'channels': {
          'news': {'subscription_count': 1},
          'presence-chat.1': {'user_count': 1, 'subscription_count': 1},
          'empty': {'subscription_count': 0},
        },
      },
    );
    expect(await post('events', news), <String, Object?>{});
    expect(
      await post('batch_events', {
        'batch': [
          {...news, 'info': 'subscription_count'},
          news,
          {...event, 'channel': 'presence-chat.1', 'info': 'user_count'},
        ],
      }),
      {
        'batch': [
          {'subscription_count': 1},
          <String, Object?>{},
          {'user_count': 1},
        ],
      },
    );
    expect(
      await post('batch_events', {
        'batch': [news],
      }),
      {'batch': <String, Object?>{}},
    );
    await post('events', {...news, 'info': 1}, 422);
    await post('batch_events', {
      'batch': [
        {...news, 'info': true},
      ],
    }, 422);
    await client.close();
  });

  test('the list of channels has their subscription_count', () async {
    final a = await connect();
    final b = await connect();
    await a.subscribe('news');
    await b.subscribe('news');
    await b.subscribe('sport');
    Future<Object?> channels(String info) async => jsonDecode(
      (await api(
        'GET',
        '/apps/$appId/channels',
        null,
        query: {'info': info},
      )).$2,
    );
    expect(await channels('subscription_count,user_count'), {
      'channels': {
        'news': {'subscription_count': 2},
        'sport': {'subscription_count': 1},
      },
    });
    await a.close();
    await b.close();
  });

  test('GET /connections counts the subscribed connections', () async {
    Future<(int, String)> connections() =>
        api('GET', '/apps/$appId/connections', null);
    final a = await connect();
    final b = await connect();
    expect(await connections(), (200, '{"connections":0}'));
    await a.subscribe('news');
    await a.subscribe('sport');
    await b.subscribe('news');
    expect(await connections(), (200, '{"connections":2}'));
    await b.close();
    expect(await connections(), (200, '{"connections":1}'));
    expect(
      (await api('GET', '/apps/$appId/connections', null, secret: 'wrong')).$1,
      401,
    );
    await a.close();
  });

  test('terminate_connections closes the connections of a user', () async {
    Future<_Client> join(String token, String channel) async {
      final client = await connect();
      final (_, body) = await authorize(client.socketId, channel, token: token);
      await client.subscribe(
        channel,
        auth: body['auth']! as String,
        channelData: body['channel_data']! as String,
      );
      return client;
    }

    final teo = await join('user-1', 'presence-chat.1');
    final again = await join('user-1', 'presence-chat.2');
    final ana = await join('user-2', 'presence-chat.3');
    Future<(int, String)> terminate(String user, {String? secret}) => api(
      'POST',
      '/apps/$appId/users/$user/terminate_connections',
      null,
      secret: secret ?? appSecret,
    );
    expect((await terminate('1', secret: 'wrong')).$1, 401);
    expect(await terminate('1'), (200, '{}'));
    await teo.reading.asFuture<void>().timeout(const Duration(seconds: 5));
    await again.reading.asFuture<void>().timeout(const Duration(seconds: 5));
    // As Reverb: a plain close, after which a client connects again and has
    // to be authorized again.
    expect(teo.socket.closeCode, WebSocketStatus.noStatusReceived);
    ana.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect(await ana.next(), {'event': 'pusher:pong'});
    await ana.close();
  });

  test('socket_id leaves the sender out (toOthers)', () async {
    final a = await connect();
    final b = await connect();
    await a.subscribe('news');
    await b.subscribe('news');
    await trigger('x', ['news'], {'n': 1}, socketId: a.socketId);
    expect((await b.next())['event'], 'x');
    a.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect(await a.next(), {'event': 'pusher:pong'});
    await a.close();
    await b.close();
  });

  test('toOthers() keeps an X-Socket-ID that is a socket id, and drops '
      'any other, so the event goes to everyone', () async {
    Future<Object?> kept(String? header) async {
      final http = HttpClient();
      final request = await http.postUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/api/others'),
      );
      if (header != null) {
        request.headers.set('x-socket-id', header);
      }
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      http.close();
      return (jsonDecode(body) as Map)['socket'];
    }

    expect(await kept('123.456'), '123.456');
    for (final header in [null, 'undefined', '', '1.2.3', 'abc', '1 .2']) {
      expect(await kept(header), isNull, reason: header);
    }
  });

  test('ShouldBroadcast events are broadcast when dispatched', () async {
    final client = await connect();
    final (_, body) = await authorize(
      client.socketId,
      'private-orders.7',
      token: 'user-1',
    );
    await client.subscribe('private-orders.7', auth: body['auth']! as String);
    final http = HttpClient();
    final response = await (await http.postUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/api/ship/7'),
    )).close();
    await response.drain<void>();
    http.close();
    final frame = await client.next();
    expect(frame['event'], r'App\Events\OrderShipped');
    expect(jsonDecode(frame['data']! as String), {
      'id': 7,
      'status': 'shipped',
    });
    await client.close();
  });

  test(
    'cache channels: cache_miss, then the last event for new subscribers',
    () async {
      final first = await connect();
      await first.subscribe('cache-prices');
      expect(await first.next(), {
        'event': 'pusher:cache_miss',
        'channel': 'cache-prices',
      });
      await trigger(
        'price.updated',
        ['cache-prices'],
        {'sku': 'A1', 'price': 12},
      );
      await trigger(
        'price.updated',
        ['cache-prices'],
        {'sku': 'A1', 'price': 13},
      );
      expect((await first.next())['event'], 'price.updated');
      expect((await first.next())['event'], 'price.updated');

      // A later subscriber gets the last event right after subscribing, even
      // when nobody else is listening any more (as Pusher, not Reverb).
      await first.close();
      final later = await connect();
      await later.subscribe('cache-prices');
      final cached = await later.next();
      expect(cached['event'], 'price.updated');
      expect(cached['channel'], 'cache-prices');
      expect(jsonDecode(cached['data']! as String), {'sku': 'A1', 'price': 13});
      await later.close();

      // Kept for 30 minutes.
      Clock.freeze();
      addTearDown(Clock.restore);
      Clock.travel(const Duration(minutes: 31));
      final expired = await connect();
      await expired.subscribe('cache-prices');
      expect((await expired.next())['event'], 'pusher:cache_miss');
      await expired.close();
    },
  );

  test('presence cache channels keep events, not member changes', () async {
    final teo = await connect();
    final (_, auth) = await authorize(
      teo.socketId,
      'presence-cache-chat.1',
      token: 'user-1',
    );
    await teo.subscribe(
      'presence-cache-chat.1',
      auth: auth['auth']! as String,
      channelData: auth['channel_data']! as String,
    );
    expect((await teo.next())['event'], 'pusher:cache_miss');
    final ana = await connect();
    final (_, anaAuth) = await authorize(
      ana.socketId,
      'presence-cache-chat.1',
      token: 'user-2',
    );
    await ana.subscribe(
      'presence-cache-chat.1',
      auth: anaAuth['auth']! as String,
      channelData: anaAuth['channel_data']! as String,
    );
    // member_added is not cached, so Ana still gets cache_miss.
    expect((await ana.next())['event'], 'pusher:cache_miss');
    expect((await teo.next())['event'], 'pusher_internal:member_added');
    await teo.close();
    await ana.close();
  });

  test(
    'end-to-end encrypted channels: shared_secret, ciphertext, no whispers',
    () async {
      final client = await connect();
      final (status, body) = await authorize(
        client.socketId,
        'private-encrypted-orders.7',
        token: 'user-1',
      );
      expect(status, 200);
      final secret = base64.decode(body['shared_secret']! as String);
      expect(
        secret,
        PusherEncryption.sharedSecret('private-encrypted-orders.7', masterKey),
      );
      await client.subscribe(
        'private-encrypted-orders.7',
        auth: body['auth']! as String,
      );
      await client.subscribe('news');

      await app.container.make<BroadcastManager>().send(
        r'App\Events\Shipped',
        ['private-encrypted-orders.7', 'news'],
        {'id': 7},
      );
      final frames = [await client.next(), await client.next()];
      final encrypted = frames.firstWhere(
        (f) => f['channel'] == 'private-encrypted-orders.7',
      );
      final plain = frames.firstWhere((f) => f['channel'] == 'news');
      expect(jsonDecode(plain['data']! as String), {'id': 7});
      final box =
          jsonDecode(encrypted['data']! as String) as Map<String, Object?>;
      expect(box.keys, unorderedEquals(['nonce', 'ciphertext']));
      expect(
        utf8.decode(
          Secretbox.open(
            base64.decode(box['ciphertext']! as String),
            base64.decode(box['nonce']! as String),
            secret,
          )!,
        ),
        '{"id":7}',
      );

      // Client events are not relayed on encrypted channels.
      final other = await connect();
      final (_, otherAuth) = await authorize(
        other.socketId,
        'private-encrypted-orders.7',
        token: 'user-2',
      );
      await other.subscribe(
        'private-encrypted-orders.7',
        auth: otherAuth['auth']! as String,
      );
      client.send({
        'event': 'client-typing',
        'channel': 'private-encrypted-orders.7',
        'data': <String, Object?>{},
      });
      other.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect(await other.next(), {'event': 'pusher:pong'});
      await client.close();
      await other.close();
    },
  );

  test('the encryption master key must be 32 bytes of base64', () {
    expect(
      () => BroadcastConfig.fromEnv(
        Env.fromMap({
          'REVERB_ENCRYPTION_MASTER_KEY_BASE64': base64.encode([1, 2]),
        }),
      ),
      throwsA(isA<ConfigException>()),
    );
    expect(
      () => BroadcastConfig.fromEnv(
        Env.fromMap(const {'REVERB_ENCRYPTION_MASTER_KEY_BASE64': '***'}),
      ),
      throwsA(isA<ConfigException>()),
    );
  });

  test('the HTTP API reports channels and presence users', () async {
    final client = await connect();
    await client.subscribe('news');
    final (_, auth) = await authorize(
      client.socketId,
      'presence-chat.1',
      token: 'user-2',
    );
    await client.subscribe(
      'presence-chat.1',
      auth: auth['auth']! as String,
      channelData: auth['channel_data']! as String,
    );
    final (_, channels) = await api(
      'GET',
      '/apps/$appId/channels',
      null,
      query: const {'info': 'user_count'},
    );
    expect(jsonDecode(channels), {
      'channels': {
        'news': <String, Object?>{},
        'presence-chat.1': {'user_count': 1},
      },
    });
    final (_, channel) = await api(
      'GET',
      '/apps/$appId/channels/news',
      null,
      query: const {'info': 'subscription_count'},
    );
    expect(jsonDecode(channel), {'occupied': true, 'subscription_count': 1});
    final (_, users) = await api(
      'GET',
      '/apps/$appId/channels/presence-chat.1/users',
      null,
    );
    expect(jsonDecode(users), {
      'users': [
        {'id': '2'},
      ],
    });
    await client.close();
  });

  test('a client too slow to read is closed with 4100 and leaves its '
      'channels (#150)', () async {
    final client = await connect();
    await client.subscribe('news');
    client.reading.pause();
    final slow = app.container.make<SlowClients>();
    final manager = app.container.make<BroadcastManager>();
    final data = {'text': 'z' * 16384};
    for (var i = 0; i < 20000 && slow.count(SlowClients.webSocket) == 0; i++) {
      await manager.send('flood', ['news'], data);
      await Future<void>.delayed(Duration.zero);
    }
    expect(slow.count(SlowClients.webSocket), 1);
    client.reading.resume();
    await client.socket.done.timeout(const Duration(seconds: 10));
    expect(client.socket.closeCode, PusherServer.slowClientCode);
    final channels = app.container.make<CoordinatorChannel>();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    Future<bool> occupied() async =>
        ((await channels.call('channels', 'channel', {'channel': 'news'}))!
                as Map)['occupied']!
            as bool;
    while (await occupied() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await occupied(), isFalse);
  });

  test('channel names follow Pusher\'s rules; the connection stays open '
      '(#152)', () async {
    final client = await connect();
    for (final name in ['bad name', 'a#b', 'x' * 165, 'ok/no']) {
      client.send({
        'event': 'pusher:subscribe',
        'data': {'channel': name},
      });
      final frame = await client.next();
      expect(frame['event'], 'pusher:error');
      expect(jsonDecode(frame['data']! as String), {
        'code': 4300,
        'message': 'Invalid channel name',
      });
      final told = await client.next();
      expect(told['event'], 'pusher:subscription_error');
      expect(told['channel'], name);
    }
    await client.subscribe('App.Models.User-1_=@,.;${'y' * 140}');
    client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect(await client.next(), {'event': 'pusher:pong'});
    await client.close();
  });

  test('one connection subscribes to at most '
      'REVERB_APP_MAX_CHANNELS_PER_CONNECTION channels (#152)', () async {
    final client = await connect();
    for (final name in ['a', 'b', 'c']) {
      await client.subscribe(name);
    }
    await client.subscribe('a'); // again: not a new channel
    client.send({
      'event': 'pusher:subscribe',
      'data': {'channel': 'd'},
    });
    final refused = await client.next();
    expect(jsonDecode(refused['data']! as String), {
      'code': 4300,
      'message': 'Too many channels on this connection (at most 3)',
    });
    final told = await client.next();
    expect(told['event'], 'pusher:subscription_error');
    expect(told['channel'], 'd');
    client.send({
      'event': 'pusher:unsubscribe',
      'data': {'channel': 'a'},
    });
    await client.subscribe('d');
    await client.close();
  });

  test('client events past 10 a second are dropped with 4301 (#152)', () async {
    Clock.freeze();
    addTearDown(Clock.restore);
    Future<_Client> join() async {
      final client = await connect();
      final (_, body) = await authorize(
        client.socketId,
        'private-orders.7',
        token: 'user-1',
      );
      await client.subscribe('private-orders.7', auth: body['auth']! as String);
      return client;
    }

    final a = await join();
    final b = await join();
    void whisper(int n) => a.send({
      'event': 'client-typing',
      'channel': 'private-orders.7',
      'data': {'n': n},
    });
    for (var n = 1; n <= 11; n++) {
      whisper(n);
    }
    final error = await a.next();
    expect(error['event'], 'pusher:error');
    expect(jsonDecode(error['data']! as String), {
      'code': 4301,
      'message': 'Rate limit exceeded',
    });
    for (var n = 1; n <= 10; n++) {
      expect((await b.next())['data'], {'n': n});
    }
    // The next second: allowed again, and nothing else reached b.
    Clock.travel(const Duration(seconds: 1));
    whisper(12);
    expect((await b.next())['data'], {'n': 12});
    await a.close();
    await b.close();
  });

  test('a message above max_message_size closes the connection with 1009, '
      'as Reverb does', () async {
    final client = await connect();
    // 10 000 bytes is the default limit.
    client.socket.add(jsonEncode({'event': 'client-big', 'data': 'x' * 12000}));
    await client.socket.done.timeout(const Duration(seconds: 5));
    expect(client.socket.closeCode, 1009);
  }, tags: 'security');

  for (final length in const [0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFF5]) {
    test('a continuation frame of length 0x${length.toRadixString(16)} after '
        '100 bytes is closed with 1009 at once', () async {
      final client = await RawWsClient.connect(
        engine.port!,
        '/app/$appKey?protocol=7',
      );
      client
        ..send(0x1, List<int>.filled(100, 0x20), fin: false)
        ..socket.add(RawWsClient.header(0x0, length, fin: false))
        ..socket.add(List<int>.filled(4096, 0x20));
      final watch = Stopwatch()..start();
      expect(await client.closeFrame(), 1009);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    }, tags: 'security');
  }

  test('a subscribe whose auth or channel_data is not a string: refused '
      'with pusher:error 4200, and the connection stays', () async {
    final client = await connect();
    for (final data in <Map<String, Object?>>[
      {'channel': 'private-orders.7', 'auth': 123},
      {'channel': 'presence-chat.1', 'auth': 'k:s', 'channel_data': {}},
    ]) {
      client.send({'event': 'pusher:subscribe', 'data': data});
      final error = await client.next();
      expect(error['event'], 'pusher:error', reason: '$data');
      expect(
        jsonDecode(error['data']! as String),
        containsPair('code', 4200),
        reason: '$data',
      );
      expect((await client.next())['event'], 'pusher:subscription_error');
    }
    client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
    expect((await client.next())['event'], 'pusher:pong');
    await client.close();
  }, tags: 'security');

  test(
    'the HTTP API: a socket_id that is not a socket id is a 422, not a 500',
    () async {
      for (final socketId in <Object>[5, 'abc', '1.2.3', '1\n2', ' 1.2']) {
        final (single, _) = await api('POST', '/apps/$appId/events', {
          'name': 'e',
          'channel': 'news',
          'data': '{}',
          'socket_id': socketId,
        });
        expect(single, 422, reason: '$socketId');
        final (batch, _) = await api('POST', '/apps/$appId/batch_events', {
          'batch': [
            {
              'name': 'e',
              'channel': 'news',
              'data': '{}',
              'socket_id': socketId,
            },
          ],
        });
        expect(batch, 422, reason: '$socketId');
      }
      final (ok, _) = await api('POST', '/apps/$appId/events', {
        'name': 'e',
        'channel': 'news',
        'data': '{}',
        'socket_id': '123.456',
      });
      expect(ok, 200);
    },
    tags: 'security',
  );

  test(
    'a client event whose data JSON cannot write back (1e999, or nested '
    'over 32 levels) is refused with 4200, and the connection stays',
    () async {
      final client = await connect();
      final (_, body) = await authorize(
        client.socketId,
        'private-orders.7',
        token: 'user-1',
      );
      await client.subscribe('private-orders.7', auth: body['auth']! as String);
      for (final data in [
        '{"n":1e999}',
        '[-1e999]',
        '${'[' * 40}1${']' * 40}',
      ]) {
        client.socket.add(
          '{"event":"client-typing","channel":"private-orders.7","data":$data}',
        );
        final error = await client.next();
        expect(error['event'], 'pusher:error', reason: data);
        expect(
          jsonDecode(error['data']! as String),
          containsPair('code', 4200),
          reason: data,
        );
      }
      client.send({'event': 'pusher:ping', 'data': <String, Object?>{}});
      expect(await client.next(), {'event': 'pusher:pong'});
      await client.close();
    },
    tags: 'security',
  );
}

/// A Pusher client speaking protocol 7, as pusher-js does.
final class _Client {
  _Client(this.socket) {
    reading = socket.listen((message) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(frame);
      } else {
        _frames.add(frame);
      }
    });
  }

  static Future<_Client> connect(String url) async {
    final client = _Client(await WebSocket.connect(url));
    client.established = await client.next();
    return client;
  }

  late final StreamSubscription<Object?> reading;
  final WebSocket socket;
  final List<Map<String, Object?>> _frames = [];
  final List<Completer<Map<String, Object?>>> _waiting = [];
  late final Map<String, Object?> established;

  Map<String, Object?> get _connection =>
      jsonDecode(established['data']! as String) as Map<String, Object?>;
  String get socketId => _connection['socket_id']! as String;
  int get activityTimeout => _connection['activity_timeout']! as int;

  Future<Map<String, Object?>> next() {
    if (_frames.isNotEmpty) {
      return Future.value(_frames.removeAt(0));
    }
    final waiting = Completer<Map<String, Object?>>();
    _waiting.add(waiting);
    return waiting.future.timeout(const Duration(seconds: 5));
  }

  void send(Map<String, Object?> frame) => socket.add(jsonEncode(frame));

  /// Subscribes and returns `pusher_internal:subscription_succeeded`.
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
    expect(frame['channel'], channel);
    return frame;
  }

  Future<void> close() async {
    await socket.close();
    // Let the server see the close (member_removed, unsubscribes).
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await reading.cancel();
  }
}

/// Tags of which only some are for others to see.
final class _Tags extends Iterable<String> {
  @override
  Iterator<String> get iterator => const ['public', 'private'].iterator;

  Object toJson() => const ['public'];
}

enum _Level {
  high;

  int toJson() => 3;
}

/// A list whose toJson() calls a method that is not there.
final class _Broken extends Iterable<String> {
  @override
  Iterator<String> get iterator => const ['private'].iterator;

  // ignore: avoid_dynamic_calls
  Object? toJson() => (this as dynamic).missing();
}
