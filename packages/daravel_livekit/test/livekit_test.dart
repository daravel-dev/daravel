import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient;

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_livekit/daravel_livekit.dart';
import 'package:test/test.dart';

const _key = 'APIkey';
const _secret = 'a-secret-long-enough-for-hs256-signing';

/// The JSON payload of [jwt], unverified.
Map<String, Object?> _payload(String jwt) => jsonDecode(
  utf8.decode(base64Url.decode(base64Url.normalize(jwt.split('.')[1]))),
) as Map<String, Object?>;

void main() {
  webhookReplayTests();
  twirpRetryTests();
  tearDown(Clock.restore);

  group('tokens', () {
    test('claims as LiveKit SDKs write them', () async {
      Clock.fake(DateTime.utc(2026, 10, 27, 7, 30));
      final jwt = await const LivekitToken(
        apiKey: _key,
        apiSecret: _secret,
        identity: 'u-7',
        name: 'Ana',
        metadata: '{"flavor":"prod"}',
        ttl: Duration(hours: 2),
        video: VideoGrant(roomJoin: true, room: 'class-7a', roomAdmin: false),
      ).toJwt();
      final now =
          DateTime.utc(2026, 10, 27, 7, 30).millisecondsSinceEpoch ~/ 1000;
      expect(_payload(jwt), {
        'iat': now,
        'sub': 'u-7',
        'jti': 'u-7',
        'exp': now + 7200,
        'nbf': now,
        'iss': _key,
        'name': 'Ana',
        'metadata': '{"flavor":"prod"}',
        'video': {'roomJoin': true, 'roomAdmin': false, 'room': 'class-7a'},
      });
      final claims = await LivekitToken.verify(
        jwt,
        apiKey: _key,
        apiSecret: _secret,
      );
      expect(claims.identity, 'u-7');
      expect(claims.video?.room, 'class-7a');
      expect(claims.video?.roomAdmin, isFalse);
      expect(claims.expiresAt, DateTime.utc(2026, 10, 27, 9, 30));
    });

    test('joining needs an identity; a ttl must be positive', () {
      expect(
        () => const LivekitToken(
          apiKey: _key,
          apiSecret: _secret,
          video: VideoGrant(roomJoin: true, room: 'r'),
        ).claims,
        throwsStateError,
      );
      expect(
        () => const LivekitToken(
          apiKey: _key,
          apiSecret: _secret,
          identity: 'u',
          ttl: Duration.zero,
        ).claims,
        throwsArgumentError,
      );
    });

    test(
      'verification refuses another secret, issuer or an expired token',
      () async {
        Clock.freeze();
        final jwt = await const LivekitToken(
          apiKey: _key,
          apiSecret: _secret,
          identity: 'u',
          ttl: Duration(minutes: 5),
        ).toJwt();
        await expectLater(
          LivekitToken.verify(jwt, apiKey: _key, apiSecret: '${_secret}x'),
          throwsA(isA<JwtException>()),
        );
        await expectLater(
          LivekitToken.verify(jwt, apiKey: 'other', apiSecret: _secret),
          throwsA(isA<JwtException>()),
        );
        Clock.travel(const Duration(minutes: 10));
        await expectLater(
          LivekitToken.verify(jwt, apiKey: _key, apiSecret: _secret),
          throwsA(isA<JwtException>()),
        );
      },
    );

    test('grants merge what the other sets, and send only what is set', () {
      const base = VideoGrant(roomJoin: true, room: 'r', canPublish: true);
      final merged = base.merge(const VideoGrant(roomAdmin: true));
      expect(merged.toJson(), {
        'roomJoin': true,
        'roomAdmin': true,
        'room': 'r',
        'canPublish': true,
      });
      expect(const VideoGrant().toJson(), isEmpty);
      expect(
        const LivekitToken(
          apiKey: _key,
          apiSecret: _secret,
          identity: 'u',
        ).withGrant(const VideoGrant(roomList: true)).claims['video'],
        {'roomList': true},
      );
    });
  });

  group('webhooks', () {
    // The bodies below are dated 2026-10-27 07:30 UTC.
    setUp(() => Clock.fake(DateTime.utc(2026, 10, 27, 7, 30)));
    const receiver = LivekitWebhookReceiver(apiKey: _key, apiSecret: _secret);
    final body = utf8.encode(
      '{"event":"participant_joined","id":"EV_1","createdAt":"1793086200",'
      '"room":{"sid":"RM_1","name":"class-7a","maxParticipants":50},'
      '"participant":{"sid":"PA_1","identity":"u-7","state":"ACTIVE"}}',
    );

    Future<String> signed(List<int> body, {String secret = _secret}) =>
        LivekitToken(
          apiKey: _key,
          apiSecret: secret,
          ttl: const Duration(minutes: 5),
          sha256: base64.encode(sha256.convert(body).bytes),
        ).toJwt();

    test('a signed body becomes an event', () async {
      for (final header in [
        await signed(body),
        'Bearer ${await signed(body)}',
      ]) {
        final event = await receiver.receive(body, header);
        expect(event.event, 'participant_joined');
        expect(event.id, 'EV_1');
        expect(event.createdAt, DateTime.utc(2026, 10, 27, 7, 30));
        expect(event.room?.name, 'class-7a');
        expect(event.room?.maxParticipants, 50);
        expect(event.participant?.identity, 'u-7');
        expect(event.participant?.state, 'ACTIVE');
      }
    });

    test('an event older than maxAge, or from the future, is a replay', () async {
      // The clock is 2026-10-27 07:30 UTC; a token stays valid for minutes,
      // so a captured webhook could be sent again until it expires.
      Future<void> refused(
        int createdAt, {
        Duration? maxAge = const Duration(minutes: 5),
      }) async {
        final stale = utf8.encode(
          '{"event":"room_finished","id":"EV_9","createdAt":"$createdAt",'
          '"room":{"sid":"RM_1","name":"class-7a"}}',
        );
        final receiver = LivekitWebhookReceiver(
          apiKey: _key,
          apiSecret: _secret,
          maxAge: maxAge,
        );
        await expectLater(
          receiver.receive(stale, await signed(stale)),
          throwsA(
            isA<LivekitWebhookException>().having(
              (e) => e.status,
              'status',
              401,
            ),
          ),
        );
      }

      await refused(1793086200 - 6 * 60); // six minutes old
      await refused(1793086200 + 2 * 60); // two minutes ahead
      final fresh = utf8.encode(
        '{"event":"room_finished","id":"EV_9","createdAt":"${1793086200 - 4 * 60}",'
        '"room":{"sid":"RM_1","name":"class-7a"}}',
      );
      expect((await receiver.receive(fresh, await signed(fresh))).id, 'EV_9');
      // Without a window only the token is checked.
      final old = utf8.encode(
        '{"event":"x","id":"EV_0","createdAt":"1761550200"}',
      );
      final lenient = LivekitWebhookReceiver(
        apiKey: _key,
        apiSecret: _secret,
        maxAge: null,
      );
      expect((await lenient.receive(old, await signed(old))).id, 'EV_0');
    });

    test('an empty secret verifies nothing', () async {
      // HS256 over an empty key would accept a token signed with an empty
      // key: anyone knowing the API key (the `iss` of every client token)
      // could sign webhooks for a server whose secret is unset. That is the
      // server's misconfiguration (a 500), not LiveKit's (a 401).
      const unset = LivekitWebhookReceiver(apiKey: _key, apiSecret: '');
      // The core codec refuses an empty key too, so the forgery is signed
      // with the real secret: the receiver must refuse before it looks at
      // the token at all.
      final forged = await signed(body);
      await expectLater(
        unset.receive(body, forged),
        throwsA(isA<StateError>()),
      );
      expect(
        () => JwtCodec.hs256(''),
        throwsArgumentError,
        reason: 'no empty-key codec to be fooled with',
      );
      await expectLater(
        LivekitToken.verify(forged, apiKey: _key, apiSecret: ''),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        const LivekitToken(apiKey: _key, apiSecret: '').toJwt(),
        throwsA(isA<StateError>()),
      );
    });

    test('anything else is refused with 401', () async {
      final tampered = utf8.encode(
        utf8.decode(body).replaceFirst('u-7', 'u-8'),
      );
      for (final (data, header) in [
        (body, null),
        (body, ''),
        (tampered, await signed(body)),
        (body, await signed(body, secret: '${_secret}x')),
        (body, 'not-a-jwt'),
      ]) {
        await expectLater(
          receiver.receive(data, header),
          throwsA(
            isA<LivekitWebhookException>().having(
              (e) => e.status,
              'status',
              401,
            ),
          ),
          reason: '$header',
        );
      }
    });
  });

  group('room service', () {
    late HttpClientFactory http;
    late HttpFake fake;
    late RoomServiceClient rooms;

    setUp(() {
      http = HttpClientFactory();
      fake = http.fake({
        '*/twirp/livekit.RoomService/ListRooms': Http.response({
          'rooms': [
            {
              'sid': 'RM_1',
              'name': 'class-7a',
              'max_participants': 50,
              'creation_time': '1761550200',
              'num_participants': 3,
            },
          ],
        }),
        '*/twirp/livekit.RoomService/GetParticipant': Http.response({
          'code': 'not_found',
          'msg': 'participant does not exist',
        }, 404),
        '*': Http.response(<String, Object?>{}),
      });
      rooms = RoomServiceClient(
        'wss://lk.example.test/',
        apiKey: _key,
        apiSecret: _secret,
        http: http,
      );
    });

    Future<Map<String, Object?>> grantOf(ClientRequest request) async =>
        (await LivekitToken.verify(
              request.header('authorization')!.substring(7),
              apiKey: _key,
              apiSecret: _secret,
            )).claims['video']!
            as Map<String, Object?>;

    test('Twirp calls carry only the grant they need', () async {
      expect(rooms.url, 'https://lk.example.test');
      final listed = await rooms.listRooms(['class-7a']);
      expect(listed.single.name, 'class-7a');
      expect(listed.single.maxParticipants, 50);
      expect(listed.single.createdAt, DateTime.utc(2025, 10, 27, 7, 30));
      await rooms.createRoom('class-7a', maxParticipants: 50, metadata: '{}');
      await rooms.removeParticipant('class-7a', 'u-7');
      await rooms.sendData('class-7a', utf8.encode('hi'), topic: 'lk-chat');

      final [list, create, remove, send] = fake.recorded;
      expect(
        list.url.toString(),
        'https://lk.example.test/twirp/livekit.RoomService/ListRooms',
      );
      expect(list.data(), {
        'names': ['class-7a'],
      });
      expect(await grantOf(list), {'roomList': true});
      expect(create.data(), {
        'name': 'class-7a',
        'max_participants': 50,
        'metadata': '{}',
      });
      expect(await grantOf(create), {'roomCreate': true});
      expect(await grantOf(remove), {'roomAdmin': true, 'room': 'class-7a'});
      final sent = send.data();
      expect(sent['data'], base64.encode(utf8.encode('hi')));
      expect(sent['kind'], 0);
      expect(sent['topic'], 'lk-chat');
      expect(base64.decode(sent['nonce']! as String), hasLength(16));
    });

    test('a Twirp error is a LivekitException', () async {
      await expectLater(
        rooms.getParticipant('class-7a', 'nobody'),
        throwsA(
          isA<LivekitException>()
              .having((e) => e.status, 'status', 404)
              .having((e) => e.code, 'code', 'not_found')
              .having((e) => e.message, 'message', contains('does not exist')),
        ),
      );
    });

    test('a participant whose tracks are not a list is a LiveKit error (502) '
        'when it is answered, not a FormatException when it is read', () async {
      const bad = {'identity': 'ana', 'tracks': 'not a list'};
      final client = HttpClientFactory();
      client.fake({
        '*/ListParticipants': Http.response({
          'participants': [bad],
        }),
        '*/GetParticipant': Http.response(bad),
        '*/UpdateParticipant': Http.response(bad),
      });
      final service = RoomServiceClient(
        'https://lk.example.test',
        apiKey: _key,
        apiSecret: _secret,
        http: client,
      );
      for (final call in <Future<Object?> Function()>[
        () => service.listParticipants('class-7a'),
        () => service.getParticipant('class-7a', 'ana'),
        () => service.updateParticipant('class-7a', 'ana', name: 'Ana'),
      ]) {
        await expectLater(
          call(),
          throwsA(
            isA<LivekitException>().having((e) => e.status, 'status', 502),
          ),
        );
      }
    });

    test(
      'Twirp response fields reject wrong types without a type error',
      () async {
        for (final value in <Object?>[
          'bad',
          1,
          <Object?>[],
          <String, Object?>{},
          null,
        ]) {
          final client = HttpClientFactory();
          client.fake({
            '*/ListRooms': Http.response({'rooms': value}),
            '*/ListParticipants': Http.response({'participants': value}),
          });
          final service = RoomServiceClient(
            'https://lk.example.test',
            apiKey: _key,
            apiSecret: _secret,
            http: client,
          );
          for (final read in <Future<Object?> Function()>[
            () => service.listRooms(),
            () => service.listParticipants('class-7a'),
          ]) {
            if (value is List<Object?> || value == null) {
              expect(await read(), isEmpty, reason: '$value');
            } else {
              await expectLater(
                read(),
                throwsA(
                  isA<LivekitException>().having(
                    (error) => error is TypeError,
                    'is TypeError',
                    isFalse,
                  ),
                ),
                reason: '$value',
              );
            }
          }
        }
      },
    );

    test('Twirp error code types never become a type error', () async {
      for (final value in <Object?>[
        'not_found',
        1,
        <Object?>[],
        <String, Object?>{},
        null,
      ]) {
        final client = HttpClientFactory();
        client.fake({
          '*': Http.response({'code': value, 'msg': 'failed'}, 400),
        });
        final service = RoomServiceClient(
          'https://lk.example.test',
          apiKey: _key,
          apiSecret: _secret,
          http: client,
        );
        await expectLater(
          service.listRooms(),
          throwsA(
            isA<LivekitException>()
                .having((error) => error is TypeError, 'is TypeError', isFalse)
                .having(
                  (error) => error.code,
                  'code',
                  value is String ? value : null,
                ),
          ),
          reason: '$value',
        );
      }
    });
  });

  test('configuration from .env, with older names', () {
    final config = LivekitConfig.fromEnv(
      Env.fromMap({
        'LIVEKIT_HOST': 'http://10.0.0.5:7880',
        'LIVEKIT_API_KEY': 'k',
        'LIVEKIT_SECRET_KEY': 's',
      }),
    );
    expect(
      (config.url, config.apiKey, config.apiSecret),
      ('http://10.0.0.5:7880', 'k', 's'),
    );
    expect(config.toMap()['api_secret'], '********');
    final current = LivekitConfig.fromEnv(
      Env.fromMap({
        'LIVEKIT_URL': 'wss://lk.example.test',
        'LIVEKIT_HOST': 'http://old',
        'LIVEKIT_API_SECRET': 'new',
        'LIVEKIT_SECRET_KEY': 'old',
      }),
    );
    expect((current.url, current.apiSecret), ('wss://lk.example.test', 'new'));
  });

  test('a key without a secret fails the boot; neither only warns', () async {
    Application build(Map<String, String> env) =>
        Application.configure(basePath: '.')
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
            .withLivekit()
            .create();
    final unset = build(const {});
    await unset.boot();
    addTearDown(unset.shutdown);
    expect(LivekitConfig.check(unset.env, unset.config).map((i) => i.level), [
      ConfigIssueLevel.warning,
    ]);
    final half = build(const {'LIVEKIT_API_KEY': 'k'});
    await expectLater(
      half.boot(),
      throwsA(
        predicate(
          (Object e) => '$e'.contains('LIVEKIT_API_SECRET is empty'),
          'names the missing secret',
        ),
      ),
    );
    // Set but only whitespace, key or secret: the boot fails too.
    for (final env in const [
      {'LIVEKIT_API_KEY': '   ', 'LIVEKIT_API_SECRET': 'secret'},
      {'LIVEKIT_API_KEY': 'k', 'LIVEKIT_API_SECRET': ' \t '},
    ]) {
      await expectLater(
        build(env).boot(),
        throwsA(
          predicate(
            (Object e) => '$e'.contains('holds only whitespace'),
            'names the whitespace',
          ),
        ),
        reason: '$env',
      );
    }
  });
}

void twirpRetryTests() {
  group('Twirp retries', () {
    late HttpClientFactory http;

    RoomServiceClient client({int retries = 2}) => RoomServiceClient(
      'http://lk.example.test',
      apiKey: _key,
      apiSecret: _secret,
      http: http,
      retries: retries,
      retryDelay: Duration.zero,
    );

    setUp(() => http = HttpClientFactory());

    test('a node that is unavailable or unreachable is tried again', () async {
      var drops = 0;
      final fake = http.fake({
        '*/CreateRoom': Http.sequence([
          Http.response({'msg': 'restarting'}, 503),
          Http.response({'msg': 'bad gateway'}, 502),
          Http.response({'sid': 'RM_1', 'name': 'a'}),
        ]),
        '*/ListRooms': (ClientRequest request) {
          if (drops++ == 0) {
            throw const ConnectionException('Could not reach: reset');
          }
          return Http.response({'rooms': <Object?>[]});
        },
      });
      expect((await client().createRoom('a')).name, 'a');
      expect(await client().listRooms(), isEmpty);
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('CreateRoom')),
        hasLength(3),
      );
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('ListRooms')),
        hasLength(2),
      );
    });

    test('a call the server may have received is not sent again', () async {
      // Twirp calls are POSTs: sending one again after it may have
      // arrived can run it twice (a second data packet, a second
      // removal).
      final fake = http.fake({
        '*/CreateRoom': (ClientRequest request) =>
            throw const ConnectionException(
              'Connection reset by peer',
              method: 'POST',
              mayHaveBeenSent: true,
            ),
      });
      await expectLater(
        client().createRoom('a'),
        throwsA(isA<ConnectionException>()),
      );
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('CreateRoom')),
        hasLength(1),
      );
    });

    test('other errors, timeouts and exhausted retries are final', () async {
      final fake = http.fake({
        '*/CreateRoom': Http.response({'code': 'not_found', 'msg': 'no'}, 404),
        '*/ListRooms': Http.sequence([
          Http.response({'msg': 'down'}, 503),
          Http.response({'msg': 'down'}, 503),
          Http.response({'msg': 'down'}, 503),
          Http.response({'msg': 'down'}, 503),
        ]),
        '*/DeleteRoom': (ClientRequest request) =>
            throw const ConnectionException('timed out', isTimeout: true),
      });
      await expectLater(
        client().createRoom('a'),
        throwsA(isA<LivekitException>().having((e) => e.status, 'status', 404)),
      );
      await expectLater(
        client().listRooms(),
        throwsA(isA<LivekitException>().having((e) => e.status, 'status', 503)),
      );
      await expectLater(
        client().deleteRoom('a'),
        throwsA(isA<ConnectionException>()),
      );
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('CreateRoom')),
        hasLength(1),
        reason: '4xx is final',
      );
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('ListRooms')),
        hasLength(3),
        reason: 'retries + 1',
      );
      expect(
        fake.recorded.where((r) => r.url.path.endsWith('DeleteRoom')),
        hasLength(1),
        reason: 'a timeout may have been processed',
      );
    });

    test('the backoff doubles with jitter and is capped', () {
      final rooms = RoomServiceClient(
        'http://lk',
        apiKey: _key,
        apiSecret: _secret,
        retryDelay: const Duration(milliseconds: 200),
      );
      for (var i = 0; i < 50; i++) {
        final first = rooms.backoff(0);
        expect(first.inMilliseconds, inInclusiveRange(100, 200));
        final second = rooms.backoff(1);
        expect(second.inMilliseconds, inInclusiveRange(200, 400));
        final far = rooms.backoff(20);
        expect(far.inMilliseconds, inInclusiveRange(2500, 5000));
      }
      // Doubled this often it no longer fits an int.
      for (final attempt in [40, 62, 63, 64, 100]) {
        expect(
          rooms.backoff(attempt).inMilliseconds,
          inInclusiveRange(2500, 5000),
          reason: 'attempt $attempt',
        );
      }
    });
  });
}

void webhookReplayTests() {
  var failing = false;
  Future<void>? waiting;

  /// Completed, once, when a handler has its event: its delivery holds it.
  Completer<void>? entered;
  late String payload;
  late Map<String, String> signed;

  /// An application whose `/hook` takes webhooks, and what sends it the same
  /// signed one.
  Future<(Application, Future<Response> Function())> receiving([
    Map<String, String> env = const {},
  ]) async {
    waiting = null;
    entered = null;
    Clock.fake(DateTime.utc(2026, 10, 27, 7, 30));
    final app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'LIVEKIT_API_KEY': _key,
          'LIVEKIT_API_SECRET': _secret,
          ...env,
        })
        .withLivekit()
        .withMigrations(const [CreateCacheTable()])
        .withRouting(
          apiPrefix: '',
          api: (router) => router.post('/hook', (request) async {
            final event = await Livekit.webhook(request);
            final inside = entered;
            entered = null;
            inside?.complete();
            await waiting;
            if (failing) {
              throw StateError('The database is down.');
            }
            return {'id': event.id};
          }),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final body = utf8.encode(
      '{"event":"room_finished","id":"EV_42","createdAt":"1793086200",'
      '"room":{"sid":"RM_1","name":"class-7a"}}',
    );
    final token = await LivekitToken(
      apiKey: _key,
      apiSecret: _secret,
      ttl: const Duration(minutes: 5),
      sha256: base64.encode(sha256.convert(body).bytes),
    ).toJwt();
    payload = utf8.decode(body);
    signed = {
      'authorization': 'Bearer $token',
      'content-type': 'application/json',
    };
    Future<Response> deliver() => app.handle(
      Request.fake(
        method: 'POST',
        path: '/hook',
        body: payload,
        headers: signed,
      ),
    );
    return (app, deliver);
  }

  test('Livekit.webhook refuses an event id it already received', () async {
    final (_, deliver) = await receiving();
    final first = await deliver();
    expect(first.status, 200);
    expect(await first.bodyText(), '{"id":"EV_42"}');
    // The same signed body again, inside the window: a replay.
    final again = await deliver();
    expect(again.status, 401);
    expect(await again.bodyText(), contains('already received'));
  });

  test('an event whose handler failed is taken when LiveKit sends it again '
      '(through a socket, with ids in the database)', () async {
    // LiveKit sends one again that it got a 5xx for, with the same id.
    failing = true;
    final (app, deliver) = await receiving({'CACHE_STORE': 'database'});
    await app.run(() => App.make<Migrator>().run());
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await engine.stop();
    });
    Future<int> post() async {
      final request = await client.post('127.0.0.1', engine.port!, '/hook');
      signed.forEach(request.headers.set);
      request.write(payload);
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    expect(await post(), 500);
    failing = false;
    expect(await post(), 200);
    expect(await post(), 401, reason: 'taken now: a replay');
    expect((await deliver()).status, 401);
  });

  test('an event whose handler failed is taken again (test client)', () async {
    failing = true;
    final (_, deliver) = await receiving();
    expect((await deliver()).status, 500);
    failing = false;
    expect((await deliver()).status, 200);
    expect((await deliver()).status, 401, reason: 'taken now: a replay');
  });

  test('a blank LiveKit setting leaves its other name and its default', () {
    LivekitConfig read(Map<String, String> env) =>
        LivekitConfig.fromEnv(Env.fromMap(env));
    final older = read(const {
      'LIVEKIT_URL': '',
      'LIVEKIT_HOST': 'https://livekit.example.com',
      'LIVEKIT_API_SECRET': '',
      'LIVEKIT_SECRET_KEY': 'older',
    });
    expect(older.url, 'https://livekit.example.com');
    expect(older.apiSecret, 'older');
    expect(read(const {'LIVEKIT_URL': ''}).url, 'http://127.0.0.1:7880');
    // Only whitespace is a mistake that the boot tells of.
    expect(read(const {'LIVEKIT_API_SECRET': '  '}).apiSecret, '  ');
  });

  test('a handler that fails late does not give back what another delivery '
      'holds', () async {
    final (app, deliver) = await receiving();
    final late = Completer<void>();
    waiting = late.future;
    var inside = entered = Completer<void>();
    final first = deliver();
    await inside.future;
    // Its entry is gone (evicted, or its time ran out), and the event comes
    // again and is taken.
    await app.run(() async {
      await Cache.store().flush();
      final store = Cache.store().store;
      if (store is LockFlushingCacheStore) {
        await store.flushLocks();
      }
    });
    final held = Completer<void>();
    waiting = held.future;
    inside = entered = Completer<void>();
    final second = deliver();
    await inside.future;
    failing = true;
    late.complete();
    expect((await first).status, 500);
    failing = false;
    waiting = null;
    expect((await deliver()).status, 503, reason: 'the second still holds it');
    held.complete();
    expect((await second).status, 200);
    expect((await deliver()).status, 401, reason: 'taken by the second');
  });

  test('another isolate refuses it too with CACHE_STORE=memory, a store each '
      'isolate has for itself', () async {
    final (app, deliver) = await receiving({'CACHE_STORE': 'memory'});
    expect((await deliver()).status, 200);
    // The `memory` store of an isolate that has not received it.
    await app.run(() => Cache.store('memory').flush());
    final again = await deliver();
    expect(again.status, 401);
    expect(await again.bodyText(), contains('already received'));
  });

  test('an event that failed while the database was away is taken again, '
      'after a wait that LiveKit is told', () async {
    final (app, deliver) = await receiving({'CACHE_STORE': 'database'});
    await app.run(() => App.make<Migrator>().run());
    Future<void> rename(String from, String to) =>
        app.run(() => DB.statement('ALTER TABLE $from RENAME TO $to'));

    final gone = Completer<void>();
    waiting = gone.future;
    failing = true;
    final inside = entered = Completer<void>();
    final first = deliver();
    await inside.future;
    // The handler fails since the database is away, and so does giving the
    // event back.
    await rename('cache', 'cache_away');
    await rename('cache_locks', 'cache_locks_away');
    gone.complete();
    expect((await first).status, 500);
    await rename('cache_away', 'cache');
    await rename('cache_locks_away', 'cache_locks');

    waiting = null;
    failing = false;
    final soon = await deliver();
    expect(soon.status, 503, reason: 'LiveKit gives up at a 4xx');
    expect(soon.headers['retry-after'], '30');
    Clock.travel(const Duration(seconds: 31));
    expect((await deliver()).status, 200);
    expect((await deliver()).status, 401, reason: 'taken now: a replay');
  });

  test('an event that is being worked on is not a replay yet', () async {
    final (_, deliver) = await receiving();
    final done = Completer<void>();
    waiting = done.future;
    final inside = entered = Completer<void>();
    final first = deliver();
    await inside.future;
    // LiveKit waits 10 seconds for an answer, and sends it again then.
    expect((await deliver()).status, 503);
    done.complete();
    expect((await first).status, 200);
    expect((await deliver()).status, 401);
  });

  test(
    'a taken event is refused for as long as it would be accepted',
    () async {
      final (_, deliver) = await receiving();
      expect((await deliver()).status, 200);
      Clock.travel(const Duration(minutes: 4));
      final again = await deliver();
      expect(again.status, 401);
      expect(await again.bodyText(), contains('already received'));
    },
  );
}
