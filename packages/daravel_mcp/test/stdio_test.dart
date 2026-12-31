import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:test/test.dart';

import 'support.dart';

/// A stdio session: lines in, lines out.
final class StdioHarness {
  StdioHarness(
    Application app,
    McpServerDefinition server, {
    Member? user,
    int? maxLineBytes = 4096,
    int maxConcurrency = 16,
    FutureOr<Authenticatable?> Function()? actingAs,
  }) {
    _sink.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) {
        lines.add(line);
        _changed.add(null);
      },
    );
    done = app.run(
      () => McpStdioRunner(
        server,
        maxLineBytes: maxLineBytes,
        maxConcurrency: maxConcurrency,
        actingAs: actingAs ?? (user == null ? null : () => user),
      ).serve(_input.stream, IOSink(_sink)),
    );
  }

  final StreamController<List<int>> _sink = StreamController<List<int>>();
  final StreamController<List<int>> _input = StreamController<List<int>>();
  final StreamController<void> _changed = StreamController<void>.broadcast();
  final List<String> lines = <String>[];
  late final Future<void> done;

  List<Object?> get messages => [for (final l in lines) jsonDecode(l)];

  void send(Object? message) =>
      _input.add(utf8.encode('${jsonEncode(message)}\n'));

  void raw(String text) => _input.add(utf8.encode(text));

  Future<Map<String, Object?>> response(Object? id) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      for (final message in messages) {
        if (message is Map<String, Object?> && message['id'] == id) {
          return message;
        }
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('No response $id; got $lines');
      }
      await _changed.stream.first.timeout(
        const Duration(milliseconds: 100),
        onTimeout: () {},
      );
    }
  }

  Future<void> close() async {
    await _input.close();
    await done;
    await _sink.close();
  }
}

/// An error that cannot even be told.
final class _Unspeakable implements Exception {
  @override
  String toString() => throw _Unspeakable();
}

Map<String, Object?> request(
  Object id,
  String method, [
  Map<String, Object?>? params,
]) => {'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params};

void main() {
  late Application app;
  late McpServerDefinition server;

  setUp(() async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    server = testServer();
    app = buildApp(server: server);
    await app.boot();
  });

  tearDown(() => app.shutdown());

  test('initialize, list and call over newline-delimited JSON', () async {
    final stdio = StdioHarness(app, server);
    stdio.send(request(1, 'tools/list'));
    expect((await stdio.response(1))['error'], containsPair('code', -32600));
    stdio.send(request(2, 'initialize', {'protocolVersion': '2025-06-18'}));
    final init = await stdio.response(2);
    expect((init['result']! as Map)['protocolVersion'], '2025-06-18');
    stdio
      ..send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
      ..send(
        request(3, 'tools/call', {
          'name': 'add',
          'arguments': {'a': 20, 'b': 22},
        }),
      );
    final call = await stdio.response(3);
    expect(jsonEncode(call), contains('Sum: 42'));
    await stdio.close();
    expect(stdio.lines, hasLength(3), reason: 'no line for the notification');
  });

  test('the limits are those of the endpoint', () async {
    final small = buildApp(
      server: server,
      env: const {
        'MCP_MAX_BODY': '2000',
        'MCP_MAX_BATCH': '2',
        'MCP_MAX_JSON_DEPTH': '8',
      },
    );
    await small.boot();
    addTearDown(small.shutdown);
    final stdio = StdioHarness(small, server, maxLineBytes: null)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-03-26'}));
    await stdio.response(1);
    Future<Map<String, Object?>> refusal() async {
      stdio.lines.clear();
      return (await stdio.response(null))['error']! as Map<String, Object?>;
    }

    stdio.send([for (var i = 2; i < 5; i++) request(i, 'ping')]);
    var error = await refusal();
    expect(error['code'], -32600);
    expect(error['message'], 'A batch holds 1 to 2 messages.');
    stdio.raw('${'[' * 9}${']' * 9}\n');
    error = await refusal();
    expect(error['code'], -32600);
    expect(error['message'], 'The JSON nests deeper than 8 levels.');
    stdio.send(request(5, 'ping', {'x': 'y' * 2000}));
    error = await refusal();
    expect(error['code'], -32700);
    expect(error['message'], contains('longer than 2000 bytes'));
    stdio.lines.clear();
    stdio.send([request(6, 'ping'), request(7, 'ping')]);
    while (stdio.lines.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(stdio.messages.single, hasLength(2));
    await stdio.close();
  });

  test('progress notifications are written before the response', () async {
    final stdio = StdioHarness(app, server)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
    await stdio.response(1);
    stdio.send(
      request(2, 'tools/call', {
        'name': 'import',
        'arguments': {'steps': 2},
        '_meta': {'progressToken': 7},
      }),
    );
    await stdio.response(2);
    final methods = [
      for (final m in stdio.messages)
        (m! as Map)['method'] ?? 'response ${(m as Map)['id']}',
    ];
    expect(methods, [
      'response 1',
      'notifications/message',
      'notifications/progress',
      'notifications/progress',
      'response 2',
    ]);
    await stdio.close();
  });

  test('each message has its own scope; actingAs authenticates it', () async {
    final stdio = StdioHarness(app, server, user: Member(5))
      ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}))
      ..send(request(2, 'tools/call', {'name': 'whoami'}));
    final who = await stdio.response(2);
    final data = (who['result']! as Map)['structuredContent'] as Map;
    expect(data['user'], 5);
    expect(data['session'], isFalse);
    expect(data['request'], isFalse, reason: 'no HTTP request on stdio');
    await stdio.close();
  });

  test('a cancelled request gets no response; others go on', () async {
    final stdio = StdioHarness(app, server)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}))
      ..send(request('slow-1', 'tools/call', {'name': 'slow'}));
    await slowStarted.future;
    stdio
      ..send(request(3, 'ping'))
      ..send({
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 'slow-1'},
      });
    await stdio.response(3);
    expect(await slowFinished.future, isTrue);
    await stdio.close();
    expect(stdio.messages.where((m) => (m! as Map)['id'] == 'slow-1'), isEmpty);
  });

  Map<String, Object?> cancel(Object id) => {
    'jsonrpc': '2.0',
    'method': 'notifications/cancelled',
    'params': {'requestId': id},
  };

  test('a cancellation waits for no call: it reaches the one that runs and '
      'the one behind it', () async {
    final stdio = StdioHarness(app, server, maxConcurrency: 1)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
    await stdio.response(1);
    stdio
      ..send(request(2, 'tools/call', {'name': 'slow'}))
      ..send(request(3, 'tools/call', {'name': 'import'}))
      ..send(request(4, 'ping'))
      ..send(request(5, 'ping'));
    await slowStarted.future;
    stdio
      ..send(cancel(3))
      ..send(cancel(2));
    expect(await slowFinished.future, isTrue, reason: 'cancelled in time');
    await stdio.response(5);
    await stdio.close();
    expect(
      [for (final message in stdio.messages) (message! as Map)['id']],
      [1, 4, 5],
    );
  });

  test('a call whose user is still looked up can be cancelled', () async {
    final user = Completer<Member>();
    var first = true;
    final stdio = StdioHarness(
      app,
      server,
      actingAs: () {
        final asked = first ? null : user.future;
        first = false;
        return asked;
      },
    )..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
    await stdio.response(1);
    stdio
      ..send(request(2, 'tools/call', {'name': 'slow'}))
      ..send(cancel(2));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    user.complete(Member(1));
    await stdio.close();
    expect(slowStarted.isCompleted, isFalse);
    expect(stdio.lines, hasLength(1));
  });

  test('what is cancelled while it waits takes no room', () async {
    var users = 0;
    final stdio = StdioHarness(
      app,
      server,
      maxConcurrency: 1,
      actingAs: () {
        users++;
        return null;
      },
    )..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
    await stdio.response(1);
    stdio.send(request(2, 'tools/call', {'name': 'slow'}));
    await slowStarted.future;
    for (final id in [3, 4]) {
      stdio
        ..send(request(id, 'ping', {'x': 'y' * 1500}))
        ..send(cancel(id));
    }
    stdio
      ..send(request(5, 'ping', {'x': 'y' * 1500}))
      ..send(cancel(2));
    expect(await slowFinished.future, isTrue, reason: 'cancelled in time');
    await stdio.close();
    expect(
      [for (final message in stdio.messages) (message! as Map)['id']],
      [1, 5],
    );
    expect(users, 3);
  });

  test('a cancellation in a batch, and one of a request in a batch that '
      'waits, wait for no call', () async {
    final stdio = StdioHarness(app, server, maxConcurrency: 1)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-03-26'}));
    await stdio.response(1);
    stdio.send(request(2, 'tools/call', {'name': 'slow'}));
    await slowStarted.future;
    stdio
      ..send([request(3, 'ping'), request(4, 'ping')])
      ..send(cancel(3))
      ..send([cancel(2)]);
    expect(await slowFinished.future, isTrue, reason: 'cancelled in time');
    await stdio.close();
    expect(stdio.messages.skip(1), [
      [
        {'jsonrpc': '2.0', 'id': 4, 'result': <String, Object?>{}},
      ],
    ]);
  });

  test('a batch behind the initialize that allows it is answered', () async {
    // It is read before the initialize is done.
    final stdio =
        StdioHarness(
            app,
            server,
            maxConcurrency: 1,
            actingAs: () => Future.delayed(const Duration(milliseconds: 50)),
          )
          ..send(request(1, 'initialize', {'protocolVersion': '2025-03-26'}))
          ..send([request(2, 'ping')])
          ..send(<Object?>[]);
    await stdio.close();
    expect(stdio.messages, hasLength(3));
    expect(jsonEncode(stdio.messages[1]), contains('"id":2,"result"'));
    expect(jsonEncode(stdio.messages[2]), contains('Empty batch'));
  });

  test(
    'what waits is read up to maxLineBytes, and all of it answered',
    () async {
      final stdio = StdioHarness(app, server, maxConcurrency: 1)
        ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}))
        ..send(
          request(2, 'tools/call', {
            'name': 'slow',
            'arguments': {'ms': 100},
          }),
        );
      for (var i = 3; i < 13; i++) {
        stdio.send(request(i, 'ping', {'x': 'y' * 1500}));
      }
      await stdio.close();
      expect(
        [for (final message in stdio.messages) (message! as Map)['id']],
        [for (var i = 1; i < 13; i++) i],
      );
    },
  );

  group('an answer', () {
    McpServerDefinition returning(Object? Function() handle) =>
        McpServerDefinition(
          name: 'odd',
          tools: [
            McpServerTool.from(
              name: 'odd',
              description: 'Returns what the test says.',
              handle: (input, context) => handle(),
            ),
          ],
        );

    test('with a date in it is the one that HTTP gives', () async {
      final stdio = StdioHarness(
        app,
        returning(() => {'at': DateTime.utc(2026, 12, 30)}),
      )..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
      await stdio.response(1);
      stdio.send(request(2, 'tools/call', {'name': 'odd'}));
      final result = (await stdio.response(2))['result']! as Map;
      expect(result['structuredContent'], {
        'at': '2026-12-30T00:00:00.000000Z',
      });
      await stdio.close();
    });

    for (final version in ['2025-11-25', '2025-03-26']) {
      test('that has no JSON is an error in $version, and the next request is '
          'answered', () async {
        final stdio = StdioHarness(
          app,
          returning(() => throw McpError(-32000, 'odd', data: double.nan)),
        )..send(request(1, 'initialize', {'protocolVersion': version}));
        await stdio.response(1);
        final call = request(2, 'tools/call', {'name': 'odd'});
        stdio.send(version == '2025-03-26' ? [call, request(3, 'ping')] : call);
        stdio.send(request(4, 'ping'));
        await stdio.response(4);
        await stdio.close();
        final answers = [
          for (final line in stdio.messages)
            if (line is List<Object?>) ...line else line,
        ].cast<Map<String, Object?>>();
        final failed = answers.singleWhere((a) => a['id'] == 2);
        expect(failed['error'], containsPair('code', -32603));
        expect(answers.map((a) => a['id']), contains(4));
      });
    }

    test('comes also when the server itself throws', () async {
      final debug = buildApp(server: server, env: {'APP_DEBUG': 'true'});
      await debug.boot();
      addTearDown(debug.shutdown);
      final stdio = StdioHarness(debug, returning(() => throw _Unspeakable()))
        ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
      await stdio.response(1);
      stdio.send(request(2, 'tools/call', {'name': 'odd'}));
      final answer = await stdio.response(2);
      expect(answer['error'], containsPair('code', -32603));
      await stdio.close();
    });

    test('comes also when the user cannot be looked up', () async {
      var down = true;
      final stdio = StdioHarness(
        app,
        server,
        actingAs: () => down ? throw StateError('no database') : Member(1),
      )..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}));
      expect((await stdio.response(1))['error'], containsPair('code', -32603));
      down = false;
      stdio.send(request(2, 'initialize', {'protocolVersion': '2025-11-25'}));
      expect((await stdio.response(2))['result'], isNotNull);
      await stdio.close();
      expect(stdio.lines.join(), isNot(contains('no database')));
    });
  });

  test('garbage, long lines and batches in modern revisions', () async {
    final stdio = StdioHarness(app, server)
      ..raw('not json\n')
      ..raw('${'x' * 5000}\n')
      ..raw('   \n')
      ..send(request(1, 'initialize', {'protocolVersion': '2025-11-25'}))
      ..send([request(2, 'ping')]);
    await stdio.response(1);
    await stdio.close();
    final errors = [
      for (final m in stdio.messages)
        if (m is Map && m['error'] != null) (m['error']! as Map)['code'],
    ];
    expect(errors, [-32700, -32700, -32600]);
    expect(stdio.lines.join(), isNot(contains('xxxx')));
  });

  test('a batch in 2025-03-26 is answered as one array line', () async {
    final stdio = StdioHarness(app, server)
      ..send(request(1, 'initialize', {'protocolVersion': '2025-03-26'}));
    await stdio.response(1);
    stdio.send([request(2, 'ping'), request(3, 'ping')]);
    await stdio.close();
    expect(jsonDecode(stdio.lines.last), [
      {'jsonrpc': '2.0', 'id': 2, 'result': <String, Object?>{}},
      {'jsonrpc': '2.0', 'id': 3, 'result': <String, Object?>{}},
    ]);
  });
}
