import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:test/test.dart';

import 'support.dart';

/// What one session may keep in the store that all of them share.
void main() {
  final id = McpSessionStore.newId();
  late _Keys store;
  late McpSessionStore sessions;

  setUp(() {
    store = _Keys();
    sessions = McpSessionStore(
      testServer(),
      cache: CacheRepository(store),
      ttl: const Duration(hours: 2),
    );
  });

  test('cancellations of calls that never were have 256 places', () async {
    for (var request = 0; request < 1000; request++) {
      await sessions.flagCancel(id, request, 'x' * 5000);
    }
    expect(store.keys.length, lessThanOrEqualTo(256));
    expect(await sessions.cancelFlag(id, 999), hasLength(1000));

    // One of another call in the same place is not this one's.
    for (var request = 1000; request < 2000; request++) {
      expect(await sessions.cancelFlag(id, request), isNull);
    }
    expect(await sessions.cancelFlag(id, '999'), isNull);
  });

  // 1.36.1 reads any text under `cancel.<id>` as the cancellation of `<id>`.
  test('a cancellation is no other request\'s for a server of 1.36.1 on the '
      'same store', () async {
    for (var request = 0; request < 300; request++) {
      await sessions.flagCancel(id, request, null);
    }
    expect(store.keys.where((key) => key.contains('.cancel.')), isEmpty);
  });

  test('of the messages that nobody reads the last 1000 are kept', () async {
    for (var n = 1; n <= 1005; n++) {
      await sessions.push(id, {'n': n});
    }
    expect(store.keys.where((key) => key.contains('.ev.')), hasLength(1000));
    final kept = await sessions.eventsAfter(id, 1000);
    expect(
      [for (final (n, _) in kept.events) n],
      [1001, 1002, 1003, 1004, 1005],
    );
  });

  test('a client says who it is in at most 64 KB', () async {
    for (final (name, code) in [
      ('x' * 60000, null),
      ('x' * 70000, -32602),
      ('名' * 30000, -32602),
    ]) {
      final server = testServer();
      final app = buildApp(server: server);
      await app.boot();
      addTearDown(app.shutdown);
      final exchange = McpExchange(session: McpSession.fresh(server));
      final answers = await server.handleMessage(
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-11-25',
          'clientInfo': {'name': name, 'version': '1'},
          'capabilities': <String, Object?>{},
        }),
        exchange,
      );
      expect((answers.single['error'] as Map<String, Object?>?)?['code'], code);
    }
  });
}

/// A cache that tells the names of what it holds.
final class _Keys implements CacheStore {
  final MemoryStore _store = MemoryStore();
  final Set<String> keys = {};

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) => _store.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) {
    keys.add(key);
    return _store.put(key, value, ttl: ttl);
  }

  @override
  Future<bool> forget(String key) {
    keys.remove(key);
    return _store.forget(key);
  }

  @override
  Future<int> increment(String key, [int by = 1]) => _store.increment(key, by);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
