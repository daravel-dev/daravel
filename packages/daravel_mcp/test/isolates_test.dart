@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Different in every isolate (a top-level final is per isolate).
final int isolateMark = Random.secure().nextInt(1 << 30);

final class WhichIsolate extends McpServerTool {
  @override
  String get name => 'which_isolate';

  @override
  String get description => 'The isolate answering.';

  @override
  Object? handle(ValidatedData input, McpContext context) => {
    'isolate': isolateMark,
  };
}

final class NotifyMe extends McpServerTool {
  @override
  String get name => 'notify_me';

  @override
  String get description => "Queues a message for the caller's stream.";

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final number = await Mcp.notify(
      context.server,
      context.sessionId!,
      'notifications/message',
      params: {'level': 'info', 'data': 'from $isolateMark'},
    );
    return {'event': number, 'isolate': isolateMark};
  }
}

/// Top-level: sendable to the worker isolates.
Application workerApp() => buildApp(
  server: McpServerDefinition(
    name: 'workers',
    tools: [WhichIsolate(), NotifyMe()],
  ),
);

Future<int> freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

void main() {
  test('serve --isolates=4: a session started in one isolate works in '
      'every other, and stream messages cross isolates', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      workerApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 4,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await supervisor.start();
    addTearDown(supervisor.stop);
    final endpoint = Uri.parse('http://127.0.0.1:$port/mcp');

    var nextId = 1;
    Future<(HttpClientResponse, String)> post(
      Map<String, Object?> body, {
      String? session,
    }) async {
      // A fresh connection each time, so the isolates take turns.
      final client = HttpClient();
      try {
        final request = await client.postUrl(endpoint);
        request.persistentConnection = false;
        request.headers
          ..set('accept', 'application/json, text/event-stream')
          ..set('content-type', 'application/json');
        if (session != null) {
          request.headers
            ..set('mcp-session-id', session)
            ..set('mcp-protocol-version', '2025-11-25');
        }
        request.write(jsonEncode(body));
        final response = await request.close();
        return (response, await utf8.decodeStream(response));
      } finally {
        client.close();
      }
    }

    Map<String, Object?> call(String method, [Map<String, Object?>? params]) =>
        {'jsonrpc': '2.0', 'id': nextId++, 'method': method, 'params': ?params};

    final (init, _) = await post(
      call('initialize', {'protocolVersion': '2025-11-25'}),
    );
    expect(init.statusCode, 200);
    final session = init.headers.value('mcp-session-id')!;

    final seen = <int>{};
    for (var i = 0; i < 80 && seen.length < 2; i++) {
      final (response, body) = await post(
        call('tools/call', {'name': 'which_isolate'}),
        session: session,
      );
      expect(response.statusCode, 200, reason: body);
      final result = (jsonDecode(body) as Map)['result'] as Map;
      seen.add((result['structuredContent'] as Map)['isolate'] as int);
    }
    expect(
      seen.length,
      greaterThan(1),
      reason: 'the session was used from several isolates',
    );

    // A message queued in whichever isolate answers reaches the stream,
    // wherever it is held.
    final streamClient = HttpClient();
    addTearDown(() => streamClient.close(force: true));
    final get = await streamClient.getUrl(endpoint);
    get.headers
      ..set('accept', 'text/event-stream')
      ..set('mcp-session-id', session);
    final stream = await get.close();
    expect(stream.statusCode, 200);
    final text = StringBuffer();
    final subscription = stream.transform(utf8.decoder).listen(text.write);
    addTearDown(subscription.cancel);
    final sources = <Object?>{};
    for (var i = 0; i < 6; i++) {
      final (response, body) = await post(
        call('tools/call', {'name': 'notify_me'}),
        session: session,
      );
      expect(response.statusCode, 200, reason: body);
      sources.add(
        (((jsonDecode(body) as Map)['result'] as Map)['structuredContent']
            as Map)['isolate'],
      );
    }
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (RegExp('data: ').allMatches('$text').length < 6 &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final ids = [
      for (final m in RegExp(
        r'^id: (\d+)$',
        multiLine: true,
      ).allMatches('$text'))
        int.parse(m[1]!),
    ];
    expect(ids, [1, 2, 3, 4, 5, 6], reason: '$text');
    expect(sources, isNotEmpty);
  });
}
