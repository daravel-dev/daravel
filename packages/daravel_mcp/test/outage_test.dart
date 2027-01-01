import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

/// The cache that holds the sessions is gone: the client is told to try
/// again (503). A 404 says that its session has ended, and it starts a new
/// one, which loses what the old one was subscribed to.
void main() {
  late _Flaky store;
  late Application app;
  late McpTestClient mcp;
  Object? authError;

  Future<void> boot({bool auth = true}) async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    authError = null;
    store = _Flaky();
    final server = testServer();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://shop.example.com',
          'DB_DATABASE': ':memory:',
          'MCP_STREAM_POLL': '10ms',
          'MCP_SESSION_STORE': 'flaky',
        })
        .withLogLevel(LogLevel.emergency)
        .withCacheStore('flaky', (_) => store)
        .withMcp(servers: [server])
        .withAuth((manager) {
          if (auth) {
            manager.register(
              'token',
              ClosureGuard<Member>(
                name: 'token',
                resolver: (request) => switch (authError) {
                  final error? => throw error,
                  null when request.bearerToken() == 'member' => Member(1),
                  null => null,
                },
              ),
            );
          }
        })
        .withRouting(web: (router) => router.mcp('/mcp', server: server))
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    mcp = McpTestClient(TestClient(app).withToken('member'));
  }

  Future<int> status(String method) async => (await app.handle(
    Request.fake(
      method: method,
      path: '/mcp',
      headers: {...mcp.headers, 'authorization': 'Bearer member'},
    ),
  )).status;

  test('a store that cannot be read: 503 for a session, which is there '
      'again afterwards', () async {
    await boot();
    await mcp.initialize();
    store.down = true;
    expect((await mcp.ping()).status, 503);
    expect(await status('GET'), 503);
    expect(await status('DELETE'), 503);
    final fresh = McpTestClient(TestClient(app));
    expect((await fresh.request('initialize', _initialize)).status, 503);
    expect(fresh.sessionId, isNull);

    store.down = false;
    (await mcp.ping()).assertSuccessful();
  });

  test('a store that takes no writes still knows a session', () async {
    await boot();
    await mcp.initialize();
    store.readOnly = true;
    (await mcp.ping()).assertSuccessful();
    expect(await status('GET'), 503);
  });

  test('a session that cannot be saved fails the call that changed it, not '
      'the calls beside it in the batch, which have run', () async {
    await boot();
    mcp.protocolVersion = '2025-03-26';
    await mcp.initialize();
    store.readOnly = true;
    final level = McpTestClient.jsonRpcRequest(1, 'logging/setLevel', {
      'level': 'error',
    });
    final batch = await mcp.post([
      level,
      McpTestClient.jsonRpcRequest(2, 'tools/call', {
        'name': 'add',
        'arguments': {'a': 2, 'b': 3},
      }),
    ]);
    expect(batch.status, 200);
    final [failed, done] = batch.json! as List<Object?>;
    expect(failed, {
      'jsonrpc': '2.0',
      'id': 1,
      'error': {'code': -32603, 'message': 'Internal error'},
    });
    expect(done, containsPair('id', 2));
    expect(jsonEncode(done), contains('Sum: 5'));

    // Nothing else has run: the client may send all of it again.
    expect((await mcp.post(level)).status, 503);
    expect((await mcp.post([level])).status, 503);

    // An error that the save has nothing to do with stays what it is.
    final wrong = McpTestClient.jsonRpcRequest(3, 'logging/setLevel', {
      'level': 'bogus',
    });
    for (final others in [
      [McpTestClient.jsonRpcRequest(4, 'ping')],
      const <Object?>[],
    ]) {
      final mixed = await mcp.post([level, wrong, ...others]);
      expect(mixed.status, 200);
      final [first, second, ...] = mixed.json! as List<Object?>;
      expect(first, containsPair('error', containsPair('code', -32603)));
      expect(second, containsPair('error', containsPair('code', -32602)));
    }
  });

  test('nor is a batch sent again whose other call has run and was '
      'cancelled', () async {
    await boot();
    mcp.protocolVersion = '2025-03-26';
    await mcp.initialize();
    store.readOnly = true;
    final answer = mcp.post([
      McpTestClient.jsonRpcRequest(1, 'logging/setLevel', {'level': 'error'}),
      McpTestClient.jsonRpcRequest(2, 'tools/call', {
        'name': 'slow',
        'arguments': <String, Object?>{},
      }),
    ]);
    await slowStarted.future;
    await mcp.notify('notifications/cancelled', {'requestId': 2});
    final batch = await answer;
    expect(batch.status, 200);
    expect(batch.json, [allOf(containsPair('id', 1), contains('error'))]);
  });

  test('nor one with a notification, which has been taken', () async {
    await boot();
    mcp.protocolVersion = '2025-03-26';
    await mcp.initialize();
    store.readOnly = true;
    final batch = await mcp.post([
      McpTestClient.jsonRpcRequest(1, 'logging/setLevel', {'level': 'error'}),
      {
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 7},
      },
    ]);
    expect(batch.status, 200);
    expect(batch.json, [allOf(containsPair('id', 1), contains('error'))]);
  });

  test('a damaged session has ended: 404, on which the client starts a new '
      'one, not a 503 for as long as the entry lies there', () async {
    await boot();
    await mcp.initialize();
    store.damaged = true;
    expect((await mcp.ping()).status, 404);
  });

  test('a message queued before the outage is not skipped by it', () async {
    await boot();
    await mcp.initialize();
    final sessions = McpSessionStore(
      testServer(),
      cache: CacheRepository(store),
      ttl: const Duration(minutes: 5),
    );
    await sessions.push(mcp.sessionId!, {'method': 'one'});
    store.down = true;
    await expectLater(
      sessions.eventsAfter(mcp.sessionId!, 0, skipGaps: true),
      throwsA(isA<ServiceUnavailableHttpException>()),
    );
    await expectLater(
      sessions.lastEvent(mcp.sessionId!),
      throwsA(isA<ServiceUnavailableHttpException>()),
    );
  });

  test(
    'a user who cannot be told is not a guest: 503 rather than 403, and '
    'no session that belongs to nobody',
    tags: 'security',
    () async {
      await boot();
      await mcp.initialize();
      final sessions = store.keys;
      authError = ServiceUnavailableHttpException();
      expect((await mcp.ping()).status, 503);
      final other = McpTestClient(TestClient(app));
      expect((await other.request('initialize', _initialize)).status, 503);
      expect(store.keys, sessions);

      authError = null;
      (await mcp.ping()).assertSuccessful();
    },
  );

  test('an application without a guard has sessions of guests', () async {
    await boot(auth: false);
    await mcp.initialize();
    (await mcp.ping()).assertSuccessful();
  });
}

const _initialize = {
  'protocolVersion': '2025-11-25',
  'capabilities': <String, Object?>{},
  'clientInfo': {'name': 'test', 'version': '1'},
};

final class _Gone implements CacheUnreachableException {
  const _Gone();
}

/// A cache whose reads take an outage for a miss, as Redis's do.
final class _Flaky implements StrictReadCacheStore {
  final MemoryStore _store = MemoryStore();
  final Set<String> _written = {};
  bool down = false;
  bool readOnly = false;
  bool damaged = false;

  Set<String> get keys => {..._written};

  Future<T> _write<T>(Future<T> Function() write) async =>
      down || readOnly ? throw const _Gone() : await write();

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async => down ? null : _store.get(key);

  @override
  Future<Object?> getStrict(String key) async => down
      ? throw const _Gone()
      : damaged
      ? throw const DamagedCacheEntryException('/cache/ab/abc.json')
      : _store.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _write(() async {
        _written.add(key);
        await _store.put(key, value, ttl: ttl);
      });

  @override
  Future<bool> forget(String key) => _write(() async => _store.forget(key));

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _write(() => _store.acquireLock(name, owner, ttl));

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _write(() => _store.releaseLock(name, owner));

  @override
  Future<int> increment(String key, [int by = 1]) =>
      _write(() async => _store.increment(key, by));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
