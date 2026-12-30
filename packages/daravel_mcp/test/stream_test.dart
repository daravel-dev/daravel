import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Application app;
  late McpServerDefinition server;

  setUp(() async {
    server = testServer();
    app = buildApp(server: server);
    await app.boot();
  });

  tearDown(() => app.shutdown());

  Future<void> push(String sessionId, String text) => app.run(
    () => Mcp.notify(
      server,
      sessionId,
      'notifications/message',
      params: {'level': 'info', 'data': text},
    ),
  );

  Future<Response> open(String sessionId, {String? lastEventId}) => app.handle(
    Request.fake(
      method: 'GET',
      path: '/mcp',
      headers: {
        'accept': 'text/event-stream',
        'mcp-session-id': sessionId,
        'last-event-id': ?lastEventId,
      },
    ),
  );

  test('GET streams queued messages with ids, and replays after '
      'Last-Event-ID', () async {
    final mcp = McpTestClient(
      TestClient(app, transport: TestTransport.inProcess),
    );
    await mcp.initialize();
    final id = mcp.sessionId!;

    final response = await open(id);
    expect(response.status, 200);
    expect(response.headers.first('content-type'), 'text/event-stream');
    final reader = EventReader((response.body as StreamBody).stream);
    await push(id, 'one');
    await push(id, 'two');
    await reader.waitFor(() => reader.events.length == 2);
    expect(reader.events.map((e) => e.$1), ['1', '2']);
    expect(reader.events.first.$2, {
      'jsonrpc': '2.0',
      'method': 'notifications/message',
      'params': {'level': 'info', 'data': 'one'},
    });
    await reader.cancel();

    // Missed while disconnected, replayed on reconnection.
    await push(id, 'three');
    final again = await open(id, lastEventId: '1');
    final replay = EventReader((again.body as StreamBody).stream);
    await replay.waitFor(() => replay.events.length == 2);
    expect(replay.events.map((e) => e.$1), ['2', '3']);
    await replay.cancel();
  });

  test('a newer stream of the session ends the older one', () async {
    final mcp = McpTestClient(
      TestClient(app, transport: TestTransport.inProcess),
    );
    await mcp.initialize();
    final first = EventReader(
      ((await open(mcp.sessionId!)).body as StreamBody).stream,
    );
    final second = EventReader(
      ((await open(mcp.sessionId!)).body as StreamBody).stream,
    );
    await first.waitFor(() => first.done);
    await push(mcp.sessionId!, 'only once');
    await second.waitFor(() => second.events.length == 1);
    expect(first.events, isEmpty);
    await second.cancel();
  });

  group('a session in use', () {
    late Application app;
    late McpTestClient mcp;

    Future<void> boot(Map<String, String> env) async {
      app = buildApp(server: server, env: env);
      await app.boot();
      addTearDown(app.shutdown);
      mcp = McpTestClient(TestClient(app, transport: TestTransport.inProcess));
      await mcp.initialize();
    }

    Future<void> push(String text) => app.run(
      () => Mcp.notify(
        server,
        mcp.sessionId!,
        'notifications/x',
        params: {'text': text},
      ),
    );

    Future<EventReader> connect([String? lastEventId]) async {
      final response = await app.handle(
        Request.fake(
          method: 'GET',
          path: mcp.path,
          headers: {
            'accept': 'text/event-stream',
            'mcp-session-id': mcp.sessionId!,
            'last-event-id': ?lastEventId,
          },
        ),
      );
      final reader = EventReader((response.body as StreamBody).stream);
      addTearDown(reader.cancel);
      return reader;
    }

    // `<id> <text>` of each message.
    List<String> sent(EventReader reader) => [
      for (final (id, message) in reader.events)
        '$id ${(message['params']! as Map)['text']}',
    ];

    Future<void> wait(int milliseconds) =>
        Future<void>.delayed(Duration(milliseconds: milliseconds));

    // 2h (MCP_SESSION_TTL) is the lifetime of an idle session.
    Future<void> hoursOfUse() async {
      for (var i = 0; i < 3; i++) {
        travel(const Duration(minutes: 90));
        (await mcp.ping()).assertSuccessful();
      }
    }

    test('keeps its stream past MCP_SESSION_TTL', () async {
      await boot(const {});
      final reader = await connect();
      await push('one');
      await reader.waitFor(() => reader.events.length == 1);
      await hoursOfUse();
      await wait(300);
      expect(reader.done, isFalse, reason: 'the session is still there');
      await push('two');
      await reader.waitFor(() => reader.events.length == 2);
      expect(sent(reader), ['1 one', '2 two']);
    });

    test('goes on counting its messages while no stream is open', () async {
      await boot(const {});
      await push('one');
      await push('two');
      await hoursOfUse();
      await push('three');
      final reader = await connect('2');
      await reader.waitFor(() => reader.events.isNotEmpty);
      expect(sent(reader), ['3 three']);
    });

    test('whose count the store has lost sends what comes after it, whatever '
        'Last-Event-ID says', () async {
      await boot(const {});
      await push('one');
      final reader = await connect('7');
      await push('two');
      await reader.waitFor(() => reader.events.length == 2);
      expect(sent(reader), ['1 one', '2 two']);
    });

    test('of an endpoint with a sessionTtl of its own keeps its messages as '
        'long, when Mcp.notify is told', () async {
      app = buildApp(
        server: server,
        routes: (router, server) => router.mcp(
          '/mcp/long',
          server: server,
          sessionTtl: const Duration(hours: 24),
        ),
      );
      await app.boot();
      addTearDown(app.shutdown);
      mcp = McpTestClient(
        TestClient(app, transport: TestTransport.inProcess),
        path: '/mcp/long',
      );
      await mcp.initialize();
      await app.run(
        () => Mcp.notify(
          server,
          mcp.sessionId!,
          'notifications/x',
          params: {'text': 'one'},
          sessionTtl: const Duration(hours: 24),
        ),
      );
      travel(const Duration(hours: 3));
      final reader = await connect('0');
      await reader.waitFor(() => reader.events.isNotEmpty);
      expect(sent(reader), ['1 one']);
    });

    for (final replay in [0, 2]) {
      test('MCP_STREAM_REPLAY=$replay is for a client that reconnects, and '
          'takes nothing from an open stream', () async {
        await boot({'MCP_STREAM_REPLAY': '$replay'});
        final live = await connect();
        await [for (var i = 1; i <= 5; i++) push('$i')].wait;
        await live.waitFor(() => live.events.length == 5);
        await live.cancel();
        final again = await connect('1');
        await wait(300);
        expect(sent(again).map((e) => e.split(' ').first), [
          if (replay == 2) ...['4', '5'],
        ]);
      });
    }

    test('sends a message on one stream when a newer one takes over: on the '
        'older what came before it, on the newer the rest', () async {
      await boot(const {'MCP_STREAM_POLL': '300ms'});
      final older = await connect();
      // Past its first look, the one at which it asks whose stream it is.
      await wait(100);
      await push('before');
      final newer = await connect();
      await push('after');
      await older.waitFor(() => older.done);
      await newer.waitFor(() => newer.events.isNotEmpty);
      await wait(700);
      expect(sent(older), ['1 before']);
      expect(sent(newer), ['2 after']);
    });
  });

  for (final version in ['2025-11-25', '2026-07-28']) {
    test('a call of $version that streams is answered, also when its result or '
        'its log message has no JSON', () async {
      final app = buildApp(
        server: McpServerDefinition(
          name: 'odd',
          tools: [
            McpServerTool.from(
              name: 'result',
              description: 'Streams, then returns what has no JSON.',
              handle: (input, context) async {
                context.progress(1);
                await Future<void>.delayed(const Duration(milliseconds: 50));
                throw McpError(-32050, 'odd', data: double.nan);
              },
            ),
            McpServerTool.from(
              name: 'log',
              description: 'Streams, then reports what has no JSON.',
              handle: (input, context) async {
                context.progress(1);
                await Future<void>.delayed(const Duration(milliseconds: 50));
                context.progress(2, total: double.nan);
                return 'done';
              },
            ),
          ],
        ),
      );
      await app.boot();
      addTearDown(app.shutdown);
      final mcp = McpTestClient(TestClient(app), protocolVersion: version);
      await mcp.initialize();
      final result = await mcp.callTool('result', const {}, 'p');
      expect(result.streamed, isTrue);
      result.assertError(McpErrorCode.internalError);
      final log = await mcp.callTool('log', const {}, 'p');
      expect(log.streamed, isTrue);
      log.assertToolFailed();
    });
  }

  test('ending the session ends its stream', () async {
    final mcp = McpTestClient(
      TestClient(app, transport: TestTransport.inProcess),
    );
    await mcp.initialize();
    final reader = EventReader(
      ((await open(mcp.sessionId!)).body as StreamBody).stream,
    );
    (await mcp.terminate()).assertNoContent();
    await reader.waitFor(() => reader.done);
  });

  test('GET refusals: Accept 406, no session 400, unknown 404', () async {
    final http = TestClient(app);
    final mcp = McpTestClient(http);
    await mcp.initialize();
    final notAccepted = await http.get(
      '/mcp',
      headers: {'accept': 'application/json', 'mcp-session-id': mcp.sessionId!},
    );
    expect(notAccepted.status, 406);
    expect(
      (await http.get('/mcp', headers: {'accept': 'text/event-stream'})).status,
      400,
    );
    final unknown = await http.get(
      '/mcp',
      headers: {'accept': 'text/event-stream', 'mcp-session-id': 'B' * 43},
    );
    expect(unknown.status, 404);
  });

  test('over a socket: events are flushed as they come, and the '
      'stream ends when the server drains', () async {
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final base = Uri.parse('http://127.0.0.1:${engine.port}/mcp');

    final init = await client.postUrl(base);
    init.headers
      ..set('accept', 'application/json, text/event-stream')
      ..set('content-type', 'application/json');
    init.write(
      jsonEncode(
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-11-25',
        }),
      ),
    );
    final initialized = await init.close();
    expect(initialized.statusCode, 200);
    final id = initialized.headers.value('mcp-session-id')!;
    await initialized.drain<void>();

    final get = await client.getUrl(base);
    get.headers
      ..set('accept', 'text/event-stream')
      ..set('mcp-session-id', id)
      ..set('mcp-protocol-version', '2025-11-25');
    final stream = await get.close();
    expect(stream.statusCode, 200);
    expect(stream.headers.contentType?.mimeType, 'text/event-stream');
    final reader = EventReader(stream);
    await push(id, 'live');
    await reader.waitFor(() => reader.events.length == 1);
    expect(reader.done, isFalse, reason: 'still open: the event was flushed');

    await engine.stop();
    await reader.waitFor(() => reader.done);
    expect(reader.text, contains('retry: '), reason: 'drain asks to reconnect');
  });
}
