import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Requests of a session look in its store for their cancellation; what is
/// left of that when they end.
void main() {
  Map<String, Object?> slow(Object id, int milliseconds) =>
      McpTestClient.jsonRpcRequest(id, 'tools/call', {
        'name': 'slow',
        'arguments': {'ms': milliseconds},
      });

  test('two calls of one id in a batch leave nothing behind that goes on '
      'asking the store', () async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    final store = _Counted();
    final server = testServer();
    final app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://shop.example.com',
          'DB_DATABASE': ':memory:',
          'MCP_STREAM_POLL': '20ms',
          'MCP_SESSION_STORE': 'counted',
        })
        .withCacheStore('counted', (_) => store)
        .withMcp(servers: [server])
        .withRouting(web: (router) => router.mcp('/mcp', server: server))
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final mcp = McpTestClient(TestClient(app), protocolVersion: '2025-03-26');
    await mcp.initialize();
    final before = store.reads;
    await mcp.post([slow(5, 30), slow(5, 120)]);
    final asked = store.reads;
    expect(asked, greaterThan(before + 1), reason: 'they do ask');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(store.reads, asked);
  });
}

/// A cache that counts its reads.
final class _Counted implements CacheStore {
  final MemoryStore _store = MemoryStore();
  int reads = 0;

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) {
    reads++;
    return _store.get(key);
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _store.put(key, value, ttl: ttl);

  @override
  Future<bool> forget(String key) => _store.forget(key);

  @override
  Future<int> increment(String key, [int by = 1]) => _store.increment(key, by);

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) =>
      _store.acquireLock(name, owner, ttl);

  @override
  Future<bool> releaseLock(String name, String owner) =>
      _store.releaseLock(name, owner);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
