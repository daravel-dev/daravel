import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

/// What a request gets whose client has no key the server knows, and whether
/// its handler ran. A client answers `409 SESSION_KEY_REQUIRED` with a
/// handshake and the same request again, so work done before that 409 is
/// done twice.
void main() {
  final key = base64.encode(List<int>.generate(32, (i) => i));
  const required =
      '{"status":409,"message":"Sesi enkripsi tidak tersedia atau telah '
      'kedaluwarsa.","data":null,"type":"SESSION_KEY_REQUIRED"}';

  late _Store store;
  late Application app;
  late int runs;
  late String session;
  late ({List<int> rx, List<int> tx}) keys;

  bool named(Request request) =>
      !Teobiefy.routeIs(request, const ['clear', 'clear.*']);

  Future<void> boot({
    Map<String, String> env = const {},
    bool Function(Request request)? encryptResponse = _unset,
    List<Middleware> global = const [],
    Future<void> Function()? hold,
  }) async {
    runs = 0;
    store = _Store();
    Response work(Request request) {
      runs++;
      request.attributes['ran'] = true;
      return Teobiefy.api(200, 'ok', {'run': runs});
    }

    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:$key',
          'CACHE_STORE': 'own',
          'OPENSSL_KEY': key,
          'TEOBIEFY_ENCRYPTION_KEY': key,
          'TEOBIEFY_SIGNING_KEY': key,
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withCacheStore('own', (_) => store)
        .withTeobiefy(
          encryptResponse: identical(encryptResponse, _unset)
              ? named
              : encryptResponse,
        )
        .withTeobiefyAesCbc()
        .withTeobiefyProfiles()
        .withMiddleware((middleware) => middleware.use(global))
        .withRouting(
          apiPrefix: '',
          api: (r) {
            if (global.whereType<_KeyExchange>().isNotEmpty) {
              r.post('/before', work).middleware(const ['teobiefy']);
              return;
            }
            if (global.isNotEmpty) {
              r.any('/global', work).name('global');
              r.any('/global/clear', work).name('clear');
              return;
            }
            r.group(middleware: const ['teobiefy'], (r) {
              r.any('/sealed', work).name('sealed');
              r.any('/clear', work).name('clear');
              r.post('/once', work).idempotent(store: 'process');
              r
                  .post('/held', (request) async {
                    await hold?.call();
                    return work(request);
                  })
                  .idempotent(store: 'own');
              // Nothing to seal, which only the answer shows.
              r.any('/empty', (request) {
                work(request);
                return Response.noContent();
              });
              r.post('/flagged', (request) {
                request.attributes[Teobiefy.handshakeAttribute] = true;
                return work(request);
              });
            });
            r.any('/aes', work).middleware(const ['teobiefy.aes:decrypt']);
            for (final profile in TeobiefyProfile.values) {
              r.any('/profile/${profile.label}', work).middleware([
                'teobiefy.profile:${profile.label},plain',
              ]);
              r.any('/both/${profile.label}', work).middleware([
                'teobiefy.profile:${profile.label}',
              ]);
            }
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    addTearDown(Clock.restore);
  }

  Future<void> handshake() async {
    final client = await X25519().newKeyPair();
    final made = await app.run(
      () async => Teobiefy.service.sessions.establish(
        base64.encode((await client.extractPublicKey()).bytes),
      ),
    );
    session = made.sessionId;
    keys = await TeobiefyCrypto.clientSessionKeys(
      client,
      base64.decode(made.serverPublicKey),
    );
  }

  Future<Object> sealed() async {
    final nonce = TeobiefyCrypto.nonce();
    return {
      'data_enc': base64.encode(
        await TeobiefyCrypto.seal(
          utf8.encode(jsonEncode({'name': 'Ana'})),
          keys.tx,
          nonce,
        ),
      ),
      'nonce': base64.encode(nonce),
    };
  }

  /// The status, `sealed` or `clear` for an answer with data, and `ran` when
  /// the handler did.
  Future<String> outcome(
    String method,
    String path, {
    String? id,
    Object? body,
  }) async {
    runs = 0;
    final response = await app.handle(
      Request.fake(
        method: method,
        path: path,
        headers: {
          TeobiefySessions.header: ?id,
          if (body != null) 'content-type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final text = await response.bodyText();
    if (response.status == 409) {
      expect(text, required, reason: 'the 409 the clients know');
      expect(response.headers.first('content-type'), contains('json'));
    }
    expect(runs, lessThan(2));
    return [
      response.status,
      if (response.status == 200)
        text.contains('data_enc') || text.contains('data_comp')
            ? 'sealed'
            : 'clear',
      if (runs == 1) 'ran',
    ].join(' ');
  }

  /// [outcome] for each session a client can come with.
  Future<Map<String, String>> outcomes(
    String method,
    String path, {
    Future<Object?> Function()? body,
  }) async {
    await handshake();
    Future<String> one(String? id) async =>
        outcome(method, path, id: id, body: await body?.call());
    final result = {
      'valid': await one(session),
      'absent': await one(null),
      'empty': await one(''),
      'malformed': await one('nope'),
      'unknown': await one('a' * 64),
    };
    store.down = true;
    result['down'] = await one(session);
    result['down, absent'] = await one(null);
    store.down = false;
    Clock.travelTo(Clock.now().add(const Duration(seconds: 1801)));
    result['expired'] = await one(session);
    Clock.restore();
    return result;
  }

  /// The rows of a table: one outcome with a key, one without, one for a
  /// cache that is down. [absent] is for a client that sends no session id,
  /// where that is another: it may not know the handshake.
  Map<String, String> row(
    String valid,
    String keyless, {
    String down = '503',
    String? absent,
  }) => {
    'valid': valid,
    'absent': absent ?? keyless,
    'empty': absent ?? keyless,
    'malformed': keyless,
    'unknown': keyless,
    'down': down,
    'down, absent': absent ?? keyless,
    'expired': keyless,
  };

  const writes = ['POST', 'PUT', 'PATCH', 'DELETE'];
  const reads = ['GET', 'OPTIONS'];

  for (final env in const [
    <String, String>{},
    {'LIBSODIUM_PAYLOAD_V2_ENABLED': 'true'},
    {'LIBSODIUM_STRICT_PAYLOAD': 'true'},
  ]) {
    group('teobiefy ${env.keys.join()}', () {
      setUp(() => boot(env: env));

      test('a write without a body whose answer is sealed', () async {
        for (final method in writes) {
          expect(
            await outcomes(method, '/sealed'),
            row('200 sealed ran', '409', absent: '409 ran'),
            reason: method,
          );
        }
      });

      test('a write whose body is no JSON object with fields', () async {
        final strict = env.containsKey('LIBSODIUM_STRICT_PAYLOAD');
        for (final body in [<String, Object?>{}, <Object?>[], '', 'text', 1]) {
          expect(
            await outcomes('POST', '/sealed', body: () async => body),
            strict && (body == 'text' || body == 1)
                ? row('406', '409')
                : row('200 sealed ran', '409', absent: '409 ran'),
            reason: '$body',
          );
        }
      });

      test('a write with a clear or a sealed body', () async {
        for (final path in ['/sealed', '/clear', '/empty']) {
          final answer = switch (path) {
            '/sealed' => '200 sealed ran',
            '/clear' => '200 clear ran',
            _ => '204 ran',
          };
          final strict = env.containsKey('LIBSODIUM_STRICT_PAYLOAD');
          expect(
            await outcomes('POST', path, body: () async => {'a': 1}),
            row(strict ? '406' : answer, '409'),
            reason: path,
          );
          expect(
            await outcomes('POST', path, body: sealed),
            row(answer, '409'),
            reason: path,
          );
        }
      });

      test('a write on a route that answers in clear', () async {
        for (final method in writes) {
          expect(
            await outcomes(method, '/clear'),
            row('200 clear ran', '200 clear ran'),
            reason: method,
          );
        }
      });

      test('a write whose answer has nothing to seal', () async {
        for (final method in writes) {
          expect(
            await outcomes(method, '/empty'),
            row('204 ran', '409', absent: '204 ran'),
            reason: method,
          );
        }
      });

      test('a read', () async {
        for (final method in reads) {
          expect(
            await outcomes(method, '/sealed'),
            row('200 sealed ran', '409 ran'),
            reason: method,
          );
          expect(
            await outcomes(method, '/clear'),
            row('200 clear ran', '200 clear ran'),
            reason: method,
          );
          expect(
            await outcomes(method, '/empty'),
            row('204 ran', '204 ran'),
            reason: method,
          );
        }
      });
    });
  }

  test('HEAD is a read: its handler runs', () async {
    await boot();
    for (final (path, status) in const [
      ('/sealed', 409),
      ('/clear', 200),
      ('/empty', 204),
    ]) {
      runs = 0;
      final response = await app.handle(
        Request.fake(method: 'HEAD', path: path),
      );
      expect((response.status, runs), (status, 1), reason: path);
    }
  });

  test('without encryptResponse every route seals', () async {
    await boot(encryptResponse: null);
    expect(
      await outcomes('DELETE', '/clear'),
      row('200 sealed ran', '409', absent: '409 ran'),
    );
  });

  test('the legacy key is the key of a client without a session id', () async {
    await boot(
      env: {
        'LIBSODIUM_LEGACY_KEY_ENABLED': 'true',
        'LIBSODIUM_LEGACY_KEY': key,
      },
    );
    expect(
      await outcomes('POST', '/sealed'),
      row('200 sealed ran', '409', absent: '200 sealed ran'),
    );
  });

  test('a handler that says itself that the client has no key yet', () async {
    await boot();
    expect(
      await outcomes('POST', '/flagged'),
      row('200 clear ran', '409', absent: '200 clear ran'),
    );
  });

  test('as global middleware', () async {
    await boot(global: [TeobiefyMiddleware(encryptResponse: named)]);
    expect(await outcomes('POST', '/global'), row('200 sealed ran', '409 ran'));
    expect(
      await outcomes('POST', '/global/clear'),
      row('200 clear ran', '200 clear ran'),
    );
  });

  group(
    'encryptResponse, asked before a write with an ended session runs,',
    () {
      test('is asked once for each request', () async {
        var asked = 0;
        await boot(
          encryptResponse: (_) {
            asked++;
            return true;
          },
        );
        await handshake();
        expect(await outcome('POST', '/sealed', id: session), '200 sealed ran');
        expect(asked, 1);
        expect(await outcome('POST', '/sealed', id: 'a' * 64), '409');
        expect(asked, 2);
        expect(await outcome('POST', '/sealed'), '409 ran');
        expect(asked, 3);
      });

      test('may need what only the handler sets: the answer decides, as '
          'before', () async {
        await boot(
          encryptResponse: (request) => request.attributes['ran']! as bool,
        );
        expect(
          await outcomes('POST', '/sealed'),
          row('200 sealed ran', '409 ran'),
        );
      });

      test('is asked again when it said no: the write runs, and the 409 comes '
          'after it', () async {
        await boot(
          encryptResponse: (request) => request.attributes['ran'] == true,
        );
        expect(
          await outcomes('POST', '/sealed'),
          row('200 sealed ran', '409 ran'),
        );
      });

      test('refuses when it says yes only for what the handler has not set '
          'yet', () async {
        await boot(
          encryptResponse: (request) => request.attributes['ran'] != true,
        );
        expect(
          await outcomes('POST', '/sealed'),
          row('200 clear ran', '409', absent: '200 clear ran'),
        );
      });

      test(
        'does not matter once a middleware said there is no key yet',
        () async {
          await boot(global: const [_KeyExchange()]);
          expect(
            await outcomes('POST', '/before'),
            row('200 clear ran', '200 clear ran'),
          );
        },
      );
    },
  );

  test(
    'a client that shakes hands on the 409 has its work done once',
    () async {
      await boot();
      expect(await outcome('DELETE', '/sealed', id: 'a' * 64), '409');
      await handshake();
      expect(await outcome('DELETE', '/sealed', id: session), '200 sealed ran');
    },
  );

  test('the 409 for an expired session is not kept as the answer of an '
      'idempotency key', () async {
    await boot();
    Future<Response> send(String id) => app.handle(
      Request.fake(
        method: 'POST',
        path: '/once',
        headers: {'idempotency-key': 'key-1', TeobiefySessions.header: id},
      ),
    );
    for (var i = 0; i < 2; i++) {
      final refused = await send('a' * 64);
      expect(await refused.bodyText(), required);
      expect(runs, 0);
    }
    await handshake();
    final first = await send(session);
    expect(first.status, 200);
    expect(first.headers['idempotency-replayed'], isNull);
    expect((await send(session)).headers['idempotency-replayed'], 'true');

    // Expired again: the 409 first, then what the key was answered.
    expect(await (await send('b' * 64)).bodyText(), required);
    await handshake();
    final again = await send(session);
    expect(await again.bodyText(), contains('data_enc'));
    expect(again.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
  });

  test('a client can tell the three 409 apart', () async {
    final entered = Completer<void>();
    final free = Completer<void>();
    await boot(
      hold: () {
        entered.complete();
        return free.future;
      },
    );
    await handshake();
    Future<Map<String, Object?>> send(String id) async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/held',
          headers: {'idempotency-key': 'key-1', TeobiefySessions.header: id},
        ),
      );
      final body = jsonDecode(await response.bodyText()) as Map;
      return {
        'status': response.status,
        'type': body['type'],
        'retry-after': response.headers['retry-after'],
        'replayed': response.headers['idempotency-replayed'],
      };
    }

    final first = send(session);
    await entered.future;
    // Shake hands and send it again.
    expect(await send('a' * 64), {
      'status': 409,
      'type': 'SESSION_KEY_REQUIRED',
      'retry-after': null,
      'replayed': null,
    });
    // Wait, and send it again.
    expect(await send(session), {
      'status': 409,
      'type': null,
      'retry-after': '1',
      'replayed': null,
    });
    free.complete();
    expect((await first)['status'], 200);
    store.damage('idempotency:');
    // Do not send it again.
    expect(await send(session), {
      'status': 409,
      'type': null,
      'retry-after': null,
      'replayed': 'true',
    });
    expect(runs, 1);
  });

  test('a first write without a session id runs before its 409, and once with '
      'idempotent()', () async {
    await boot();
    Future<Response> send(String? id) => app.handle(
      Request.fake(
        method: 'POST',
        path: '/once',
        headers: {'idempotency-key': 'key-1', TeobiefySessions.header: ?id},
      ),
    );
    expect((await send(null)).status, 409);
    expect(runs, 1);
    await handshake();
    final again = await send(session);
    expect(again.status, 200);
    expect(await again.bodyText(), contains('data_enc'));
    expect(runs, 1);
  });

  group('the static keys know no session', () {
    setUp(boot);

    test('teobiefy.aes', () async {
      for (final method in [...writes, ...reads]) {
        expect(
          await outcomes(method, '/aes'),
          row('200 sealed ran', '200 sealed ran', down: '200 sealed ran'),
          reason: method,
        );
      }
    });

    for (final profile in TeobiefyProfile.values) {
      test('teobiefy.profile:${profile.label}', () async {
        final answer = profile == TeobiefyProfile.plain
            ? '200 clear ran'
            : '200 sealed ran';
        for (final method in [...writes, ...reads]) {
          expect(
            await outcomes(method, '/profile/${profile.label}'),
            row(answer, answer, down: answer),
            reason: method,
          );
          // Without its fields a body does not open, before the handler.
          final both = profile == TeobiefyProfile.plain ? answer : '406';
          expect(
            await outcomes(method, '/both/${profile.label}'),
            row(both, both, down: both),
            reason: method,
          );
        }
      });
    }
  });
}

bool _unset(Request request) => true;

/// Says before the handler that the client has no key yet.
final class _KeyExchange implements Middleware {
  const _KeyExchange();

  @override
  Future<Response> handle(Request request, Next next) {
    request.attributes[Teobiefy.handshakeAttribute] = true;
    return next(request);
  }
}

/// A cache that can be lost.
final class _Store implements StrictReadCacheStore, LockRefreshingCacheStore {
  final MemoryStore _store = MemoryStore();
  bool down = false;
  String? _damaged;

  /// From now on nobody can read what the keys with [name] in them hold.
  void damage(String name) => _damaged = name;

  T _ask<T>(T Function() call) => down ? throw const _Gone() : call();

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async => down ? null : _store.get(key);

  @override
  Future<Object?> getStrict(String key) async => _ask(() async {
    final value = await _store.get(key);
    return value != null && _damaged != null && key.contains(_damaged!)
        ? '{'
        : value;
  });

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _store.acquireLock(name, owner, ttl);

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) =>
      _store.refreshLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _store.releaseLock(name, owner);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async =>
      _ask(() => _store.put(key, value, ttl: ttl));

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async =>
      _ask(() => _store.add(key, value, ttl: ttl));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Gone implements CacheUnreachableException {
  const _Gone();
}
