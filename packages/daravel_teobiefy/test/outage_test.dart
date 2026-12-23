import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_teobiefy/daravel_teobiefy.dart';
import 'package:test/test.dart';

/// The cache that holds the session keys is gone: a client is told to try
/// again (503). Told 409 it would throw away keys that are still good and
/// handshake, which fails too; told 406, that its body is broken.
void main() {
  late _Flaky store;
  late Application app;
  late int hits;

  Future<Response> send(
    String method,
    String path, {
    String? session,
    Object? body,
  }) => app.handle(
    Request.fake(
      method: method,
      path: '/api$path',
      headers: {
        'content-type': 'application/json',
        TeobiefySessions.header: ?session,
      },
      body: body == null ? null : jsonEncode(body),
    ),
  );

  late String session;
  late ({List<int> rx, List<int> tx}) keys;

  Future<Map<String, Object?>> sealed() async {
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

  setUp(() async {
    hits = 0;
    store = _Flaky();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_KEY': 'base64:${base64.encode(List<int>.filled(32, 7))}',
          'CACHE_STORE': 'flaky',
        })
        .withLogLevel(LogLevel.emergency)
        .withCacheStore('flaky', (_) => store)
        .withTeobiefy()
        .withRouting(
          api: (router) {
            router.post('/session-key', Teobiefy.handshake);
            router.group(middleware: const ['teobiefy'], (r) {
              r
                ..get('/me', (_) {
                  hits++;
                  return Teobiefy.api(200, 'ok', {'id': 1});
                })
                ..get('/none', (_) => Response.json({'status': 'ok'}))
                ..post('/me', (_) {
                  hits++;
                  return Teobiefy.api(200, 'ok', {'id': 1});
                });
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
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
  });

  test('a cache that cannot be read: 503 for a request with a session, and '
      'the session works again afterwards', () async {
    expect((await send('GET', '/me', session: session)).status, 200);
    store.down = true;
    expect((await send('GET', '/me', session: session)).status, 503);
    final body = await sealed();
    final refused = await send('POST', '/me', session: session, body: body);
    expect(refused.status, 503);
    expect(hits, 1, reason: 'the first request only');
    expect(
      (await send(
        'POST',
        '/session-key',
        body: {'client_public_key': base64.encode(List.filled(32, 9))},
      )).status,
      503,
    );

    store.down = false;
    expect((await send('GET', '/me', session: session)).status, 200);
    // The refused body was not spent.
    final again = await send('POST', '/me', session: session, body: body);
    expect(again.status, 200);
    expect(hits, 3);
  });

  test('the 503 comes before the handler, also for a request without a body: '
      'the client sends it again', () async {
    store.down = true;
    for (final method in ['GET', 'POST']) {
      final refused = await send(method, '/me', session: session);
      expect(refused.status, 503, reason: method);
      expect(hits, 0, reason: method);
    }
    store.down = false;
    for (final method in ['GET', 'POST']) {
      hits = store.reads = 0;
      final answer = await send(method, '/me', session: session);
      expect(answer.status, 200);
      expect(await answer.bodyText(), contains('data_enc'));
      expect(hits, 1);
      expect(store.reads, 1, reason: 'one look-up for both ways');
    }
  });

  test('a request without a session id does not ask the cache', () async {
    store
      ..reads = 0
      ..writes = 0;
    expect((await send('GET', '/none')).status, 200);
    expect((await send('GET', '/me')).status, 409);
    expect((store.reads, store.writes), (0, 0));
  });

  test('a cache that takes no writes: an answer is still encrypted, and a '
      'body whose nonce cannot be kept is a 503, not a 406', () async {
    store.readOnly = true;
    expect((await send('GET', '/me', session: session)).status, 200);
    final body = await sealed();
    final refused = await send('POST', '/me', session: session, body: body);
    expect(refused.status, 503);
    expect(hits, 1, reason: 'the GET only');
  });

  test('without a session, or with one that is not there, it is a 409 as '
      'before', () async {
    expect((await send('GET', '/me', session: 'a' * 64)).status, 409);
    store.down = true;
    expect((await send('GET', '/me')).status, 409);
  });

  test('a session whose entry is damaged is a 409, on which the client '
      'shakes hands again, not a 503 for as long as the entry lies '
      'there', () async {
    store.damaged = true;
    expect((await send('GET', '/me', session: session)).status, 409);
  });

  test('a profile whose replay nonce cannot be kept is a 503', () async {
    final profiles = TeobiefyProfiles(
      const TeobiefyProfilesConfig(replayProtection: true),
      encryption: TeobiefyKeyRing(legacyKey: base64.encode(List.filled(32, 7))),
      signing: TeobiefyKeyRing(legacyKey: base64.encode(List.filled(32, 8))),
      replayStore: CacheRepository(store),
    );
    final body = await profiles.transformResponse({
      'data': {'a': 1},
    }, TeobiefyProfile.encrypted);
    store.down = true;
    await expectLater(
      profiles.decodeRequest(body, TeobiefyProfile.encrypted),
      throwsA(isA<ServiceUnavailableHttpException>()),
    );
  });
}

final class _Gone implements CacheUnreachableException {
  const _Gone();
}

/// A cache whose reads take an outage for a miss, as Redis's do.
final class _Flaky implements StrictReadCacheStore {
  final MemoryStore _store = MemoryStore();
  bool down = false;
  bool readOnly = false;
  bool damaged = false;
  int reads = 0;
  int writes = 0;

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
    reads++;
    return down ? null : _store.get(key);
  }

  @override
  Future<Object?> getStrict(String key) async {
    reads++;
    if (damaged) {
      throw const DamagedCacheEntryException('/cache/ab/abc.json');
    }
    return down ? throw const _Gone() : _store.get(key);
  }

  Future<T> _write<T>(Future<T> Function() write) async {
    writes++;
    return down || readOnly ? throw const _Gone() : await write();
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _write(() async => _store.put(key, value, ttl: ttl));

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) =>
      _write(() async => _store.add(key, value, ttl: ttl));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
