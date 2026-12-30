import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Cancellations that travel through the session store, and what two
/// requests of one session do to it at the same time.
void main() {
  late _Watched store;
  late Application app;
  late McpTestClient mcp;
  late McpServerDefinition server;
  late List<String> logged;

  Future<void> boot({String version = '2025-11-25'}) async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    store = _Watched();
    logged = [];
    server = testServer();
    app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'APP_URL': 'https://shop.example.com',
          'DB_DATABASE': ':memory:',
          'MCP_STREAM_POLL': '20ms',
          'MCP_SESSION_STORE': 'watched',
        })
        .withCacheStore('watched', (_) => store)
        .withMcp(servers: [server])
        .withRouting(web: (router) => router.mcp('/mcp', server: server))
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    app.container.instance<Logger>(Logger(handlers: [_Lines(logged)]));
    mcp = McpTestClient(TestClient(app), protocolVersion: version);
    await mcp.initialize();
  }

  Future<McpSessionStore> sessions() => app.run(
    () async => McpSessionStore(
      server,
      cache: Cache.store('watched'),
      ttl: const Duration(minutes: 5),
    ),
  );

  Map<String, Object?> slow(Object id, int milliseconds) =>
      McpTestClient.jsonRpcRequest(id, 'tools/call', {
        'name': 'slow',
        'arguments': {'ms': milliseconds},
      });

  Future<void> wait(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  test('two calls of one id in a batch leave nothing behind that goes on '
      'asking the store', () async {
    await boot(version: '2025-03-26');
    await mcp.post([slow(5, 30), slow(5, 120)]);
    final asked = store.reads;
    await wait(300);
    expect(store.reads, asked);
  });

  test('a cancellation that has been followed does not cancel the next call '
      'of that id', () async {
    await boot();
    await (await sessions()).flagCancel(mcp.sessionId!, 5, 'enough');
    expect((await mcp.post(slow(5, 3000))).status, 202);
    final again = await mcp.post(slow(5, 200));
    expect(again.status, 200, reason: 'nobody has cancelled this one');
  });

  test('a cancellation that the store does not take is logged', () async {
    await boot();
    store.refuse = '.cancelled.';
    final response = await mcp.notify('notifications/cancelled', {
      'requestId': 99,
    });
    expect(response.status, 202);
    expect(logged, [contains('cancel')]);
  });

  test('the key of a cancellation is short, however long the id', () async {
    await boot();
    final id = 'a' * 1000;
    await (await sessions()).flagCancel(mcp.sessionId!, id, 'enough');
    expect(store.keys.map((k) => k.length), everyElement(lessThan(200)));
    expect(await (await sessions()).cancelFlag(mcp.sessionId!, id), 'enough');
  });

  test('cancellations of calls that never were take a small part of the '
      'cache', () async {
    await boot();
    final queue = await sessions();
    for (var id = 0; id < 500; id++) {
      await queue.flagCancel(mcp.sessionId!, id, 'x' * 5000);
    }
    expect(
      store.keys.where((key) => key.contains('.cancelled.')).length,
      lessThanOrEqualTo(256),
    );
    expect(await queue.cancelFlag(mcp.sessionId!, 499), hasLength(1000));
    // One of another call in the same place is not this one's.
    var found = 0;
    for (var id = 500; id < 1000; id++) {
      found += await queue.cancelFlag(mcp.sessionId!, id) == null ? 0 : 1;
    }
    expect(found, 0);
  });

  test('a client says who it is in at most 64 KB', () async {
    await boot();
    for (final (size, code) in [(60000, null), (70000, -32602)]) {
      final response = await McpTestClient(TestClient(app)).post(
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-11-25',
          'clientInfo': {'name': 'x' * size, 'version': '1'},
          'capabilities': <String, Object?>{},
        }),
      );
      final body = jsonDecode(response.body) as Map<String, Object?>;
      expect((body['error'] as Map<String, Object?>?)?['code'], code);
    }
  });

  test('a change of the session is saved before the stream says so', () async {
    await boot(version: '2025-03-26');
    final hold = store.hold = Completer<void>();
    addTearDown(() => hold.isCompleted ? null : hold.complete());
    final response = await app.handle(
      Request.fake(
        method: 'POST',
        path: '/mcp',
        headers: {...mcp.headers, 'content-type': 'application/json'},
        body: jsonEncode([
          McpTestClient.jsonRpcRequest(5, 'logging/setLevel', {
            'level': 'debug',
          }),
          McpTestClient.jsonRpcRequest(6, 'tools/call', {'name': 'import'}),
        ]),
      ),
    );
    final reader = EventReader((response.body as StreamBody).stream);
    await wait(300);
    Iterable<Object?> answers() =>
        reader.events.map((e) => e.$2['id']).nonNulls;
    expect(answers(), isEmpty);
    hold.complete();
    await reader.waitFor(() => reader.done);
    expect(answers(), [5, 6]);
    expect(
      (await (await sessions()).find(mcp.sessionId!))!.logLevel,
      McpLogLevel.debug,
    );
  });

  test('of the messages that nobody reads the last 1000 are kept', () async {
    await boot();
    final queue = await sessions();
    for (var i = 0; i < 1005; i++) {
      await queue.push(mcp.sessionId!, {'n': i});
    }
    expect(store.keys.where((key) => key.contains('.ev.')), hasLength(1000));
    final kept = await queue.eventsAfter(mcp.sessionId!, 5);
    expect(kept.events, hasLength(1000));
    expect(kept.gap, isNull);
    // One that is far behind goes on with what is there, and asks for no more.
    final asked = store.reads;
    final behind = await queue.eventsAfter(mcp.sessionId!, 0);
    expect(behind.events, hasLength(1000));
    expect(store.reads - asked, 1001);
  });

  test('a session says no to a level that could not be saved, and yes to the '
      'call beside it', () async {
    await boot(version: '2025-03-26');
    store.refuse = '.session';
    final response = await app.handle(
      Request.fake(
        method: 'POST',
        path: '/mcp',
        headers: {...mcp.headers, 'content-type': 'application/json'},
        body: jsonEncode([
          McpTestClient.jsonRpcRequest(5, 'logging/setLevel', {
            'level': 'debug',
          }),
          McpTestClient.jsonRpcRequest(6, 'tools/call', {'name': 'import'}),
        ]),
      ),
    );
    final reader = EventReader((response.body as StreamBody).stream);
    await reader.waitFor(() => reader.done);
    Map<String, Object?> answer(int id) =>
        reader.events.map((e) => e.$2).singleWhere((m) => m['id'] == id);
    expect(answer(5)['error'], containsPair('code', -32603));
    expect(answer(6)['result'], isNotNull);
    expect(logged, isNotEmpty);
  });

  test('a session that is saved twice keeps the second change', () async {
    await boot();
    final queue = await sessions();
    final session = (await queue.find(mcp.sessionId!))!;
    for (final level in ['debug', 'info']) {
      await server.handleMessage(
        McpTestClient.jsonRpcRequest(5, 'logging/setLevel', {'level': level}),
        McpExchange(session: session),
      );
      await queue.save(session);
    }
    final saved = await queue.find(mcp.sessionId!);
    expect(saved!.logLevel, McpLogLevel.info);
  });

  test('a session that is saved renews the count of its messages', () async {
    await boot();
    final queue = await sessions(); // Five minutes.
    await queue.push(mcp.sessionId!, {'n': 1});
    final session = (await queue.find(mcp.sessionId!))!;
    await server.handleMessage(
      McpTestClient.jsonRpcRequest(5, 'logging/setLevel', {'level': 'debug'}),
      McpExchange(session: session),
    );
    travel(const Duration(minutes: 4));
    await queue.save(session);
    travel(const Duration(minutes: 4));
    expect(await queue.push(mcp.sessionId!, {'n': 2}), 2);
  });

  test('of two that look for a cancellation at once one gets it', () async {
    await boot();
    final queue = await sessions();
    await queue.flagCancel(mcp.sessionId!, 5, 'enough');
    final reasons = await [
      queue.cancelFlag(mcp.sessionId!, 5),
      queue.cancelFlag(mcp.sessionId!, 5),
    ].wait;
    expect(reasons.nonNulls, ['enough']);
  });

  group('a newer stream', () {
    Future<EventReader> connect({String? lastEventId}) async {
      final response = await app.handle(
        Request.fake(
          method: 'GET',
          path: '/mcp',
          headers: {
            ...mcp.headers,
            'accept': 'text/event-stream',
            'last-event-id': ?lastEventId,
          },
        ),
      );
      final reader = EventReader((response.body as StreamBody).stream);
      addTearDown(reader.cancel);
      return reader;
    }

    List<String?> numbers(EventReader reader) => [
      for (final (id, _) in reader.events) id,
    ];

    test('that begins after a message the older has not read leaves that to '
        'the older', () async {
      await boot();
      final queue = await sessions();
      final older = await connect();
      await wait(50);
      late final EventReader newer;
      final opened = Completer<void>();
      // The older one has read message 1 and asks whose turn it is.
      store.beforeGet = (key) async {
        if (key.endsWith('.stream') &&
            numbers(older).isEmpty &&
            await queue.lastEvent(mcp.sessionId!) == 1) {
          store.beforeGet = null;
          await queue.push(mcp.sessionId!, {'n': 2});
          newer = await connect();
          opened.complete();
        }
      };
      await queue.push(mcp.sessionId!, {'n': 1});
      await opened.future;
      await older.waitFor(() => older.done);
      await wait(200);
      expect(
        [numbers(older), numbers(newer)],
        [
          ['1', '2'],
          <String>[],
        ],
      );
    });

    test('that never says where it begins ends the older one all the '
        'same', () async {
      await boot();
      final queue = await sessions();
      final older = await connect();
      await wait(50);
      // Its isolate went before it had read the count.
      await queue.claimStream(mcp.sessionId!, 'gone');
      await queue.push(mcp.sessionId!, {'n': 1});
      await older.waitFor(() => older.done);
      // The client comes again and gets the message.
      final again = await connect(lastEventId: '0');
      await again.waitFor(() => again.events.isNotEmpty);
      expect(
        [numbers(older), numbers(again)],
        [
          <String>[],
          ['1'],
        ],
      );
    });

    test('does not send what the older sent while it began', () async {
      await boot();
      final queue = await sessions();
      final older = await connect();
      await wait(50);
      store.beforePut = (key) async {
        if (key.endsWith('.stream')) {
          store.beforePut = null;
          await queue.push(mcp.sessionId!, {'n': 1});
          await older.waitFor(() => older.events.isNotEmpty);
        }
      };
      final newer = await connect();
      await queue.push(mcp.sessionId!, {'n': 2});
      await older.waitFor(() => older.done);
      await newer.waitFor(() => newer.events.isNotEmpty);
      await wait(200);
      expect(
        [numbers(older), numbers(newer)],
        [
          ['1'],
          ['2'],
        ],
      );
    });
  });

  group('two requests at once', () {
    test('each keep what they changed in the session', () async {
      await boot();
      // A session whose client has not said `notifications/initialized`.
      final started = await mcp.post(
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-11-25',
        }),
      );
      final id = started.headers.first('mcp-session-id')!;
      mcp.sessionId = id;
      // Both have read the session before either writes it.
      store.hold = Completer<void>();
      final ready = mcp.notify('notifications/initialized');
      final level = mcp.request('logging/setLevel', {'level': 'debug'});
      await wait(200);
      store.hold!.complete();
      store.hold = null;
      await (ready, level).wait;
      final session = await (await sessions()).find(id);
      expect(session!.clientReady, isTrue);
      expect(session.logLevel, McpLogLevel.debug);
    });

    test('of which one ends the session: it stays ended', () async {
      await boot();
      final id = mcp.sessionId!;
      store.hold = Completer<void>();
      final level = mcp.request('logging/setLevel', {'level': 'debug'});
      await wait(200);
      expect(await (await sessions()).delete(id), isTrue);
      store.hold!.complete();
      store.hold = null;
      await level;
      expect(await (await sessions()).find(id), isNull);
    });
  });
}

final class _Lines implements LogHandler {
  _Lines(this.lines);

  final List<String> lines;

  @override
  void handle(LogRecord record) => lines.add(record.message);

  @override
  Future<void> close() async {}
}

/// A cache that counts its reads, holds back the writing of a session while
/// [hold] is set, and refuses the keys with [refuse] in them.
final class _Watched implements ReplacingCacheStore, TouchableCacheStore {
  final MemoryStore _store = MemoryStore();
  final Set<String> keys = {};
  int reads = 0;
  Completer<void>? hold;
  Future<void> Function(String key)? beforeGet;
  Future<void> Function(String key)? beforePut;
  String? refuse;

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> get(String key) async {
    reads++;
    await beforeGet?.call(key);
    return _store.get(key);
  }

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) async {
    await beforePut?.call(key);
    if (refuse case final part? when key.contains(part)) {
      throw StateError('no room');
    }
    if (key.endsWith('.session')) {
      await hold?.future;
    }
    keys.add(key);
    await _store.put(key, value, ttl: ttl);
  }

  @override
  Future<bool> replace(String key, Object? value, {Duration? ttl}) async {
    if (refuse case final part? when key.contains(part)) {
      throw StateError('no room');
    }
    if (key.endsWith('.session')) {
      await hold?.future;
    }
    return _store.replace(key, value, ttl: ttl);
  }

  @override
  Future<bool> touch(String key, Duration ttl) => _store.touch(key, ttl);

  @override
  Future<bool> forget(String key) {
    keys.remove(key);
    return _store.forget(key);
  }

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
