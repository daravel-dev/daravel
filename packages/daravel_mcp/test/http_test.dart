import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support.dart';

/// A resource that is what [step] gives.
final class _Step extends McpServerResource {
  _Step(this.step);

  final Future<Object?> Function() step;

  @override
  String get uri => 'docs://step';

  @override
  String get name => 'step';

  @override
  Future<Object?> read(McpContext context) => step();
}

void main() {
  late Application app;
  late TestClient http;

  setUp(() async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    app = buildApp();
    await app.boot();
    http = TestClient(app);
  });

  tearDown(() => app.shutdown());

  group('lifecycle', () {
    test(
      'initialize negotiates, gives a session id and capabilities',
      () async {
        final mcp = McpTestClient(http);
        final response = await mcp.initialize();
        response.assertSuccessful();
        expect(response.status, 200);
        expect(mcp.sessionId, hasLength(43));
        expect(response.http.headers.first('cache-control'), 'no-store');
        final result = response.result!;
        expect(result['protocolVersion'], '2025-11-25');
        expect(result['serverInfo'], {
          'name': 'test',
          'version': '2.0.0',
          'title': 'Test server',
        });
        expect(result['instructions'], 'Use the tools.');
        expect(result['capabilities'], {
          'logging': <String, Object?>{},
          'tools': {'listChanged': false},
          'resources': {'subscribe': false, 'listChanged': false},
          'prompts': {'listChanged': false},
        });
        (await mcp.ping()).assertSuccessful();
      },
    );

    test('an unknown revision is answered with the newest', () async {
      final mcp = McpTestClient(http, protocolVersion: '2099-01-01');
      final response = await mcp.initialize();
      expect(response.result!['protocolVersion'], '2025-11-25');
      expect(mcp.protocolVersion, '2025-11-25');
    });

    test('an older revision is kept and shapes the answers', () async {
      final mcp = McpTestClient(http, protocolVersion: '2024-11-05');
      await mcp.initialize();
      expect(mcp.protocolVersion, '2024-11-05');
      final tools = await mcp.listTools();
      final add =
          (tools.result!['tools']! as List<Object?>).first
              as Map<String, Object?>;
      expect(add.containsKey('title'), isFalse);
      expect(add.containsKey('annotations'), isFalse);
      final call = await mcp.callTool('import', {'steps': 1});
      expect(call.result!.containsKey('structuredContent'), isFalse);
    });

    test('initialize without protocolVersion is -32602', () async {
      final response = await McpTestClient(http).request('initialize', {});
      response.assertError(McpErrorCode.invalidParams);
      expect(response.http.headers.first('mcp-session-id'), isNull);
    });

    test('a request without the session header is a 400', () async {
      final response = await McpTestClient(http)
          .post(McpTestClient.jsonRpcRequest(1, 'tools/list'));
      expect(response.status, 400);
      expect(response.jsonMap['error'], containsPair('code', -32000));
    });

    test('an unknown session is a 404, a malformed id too', () async {
      for (final id in ['A' * 43, 'nope', '../../etc']) {
        final response = await McpTestClient(http).post(
          McpTestClient.jsonRpcRequest(1, 'ping'),
          extra: {'mcp-session-id': id},
        );
        expect(response.status, 404, reason: id);
      }
    });

    test('DELETE ends the session; it is then a 404', () async {
      final mcp = McpTestClient(http);
      await mcp.initialize();
      (await mcp.terminate()).assertNoContent();
      final after = await mcp.ping();
      expect(after.status, 404);
      expect((await mcp.terminate()).status, 404);
    });

    test('a notification is answered with 202 and no body', () async {
      final mcp = McpTestClient(http);
      await mcp.initialize();
      final response = await mcp.notify('notifications/cancelled', {
        'requestId': 99,
      });
      expect(response.status, 202);
      expect(response.body, isEmpty);
    });

    test('a mismatched MCP-Protocol-Version is a 400', () async {
      final mcp = McpTestClient(http);
      await mcp.initialize();
      final unsupported = await mcp.post(
        McpTestClient.jsonRpcRequest(9, 'ping'),
        extra: {'mcp-protocol-version': '1999-01-01'},
      );
      expect(unsupported.status, 400);
      final other = await mcp.post(
        McpTestClient.jsonRpcRequest(9, 'ping'),
        extra: {'mcp-protocol-version': '2025-06-18'},
      );
      expect(other.status, 400);
    });
  });

  group('transport guards', tags: 'security', () {
    test('Accept must list JSON and event streams (406)', () async {
      for (final accept in [
        'application/json',
        'text/event-stream',
        'text/html',
      ]) {
        final response = await McpTestClient(http).post(
          McpTestClient.jsonRpcRequest(1, 'ping'),
          extra: {'accept': accept},
        );
        expect(response.status, 406, reason: accept);
      }
      final refused = await McpTestClient(http).post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'accept': 'application/json, text/event-stream;q=0'},
      );
      expect(refused.status, 406);
    });

    test('a JSON-only endpoint needs application/json only', () async {
      final mcp = McpTestClient(http, path: '/mcp/json');
      final response = await mcp.post(
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-11-25',
        }),
        extra: {'accept': 'application/json'},
      );
      expect(response.status, 200);
      final get = await http.get(
        '/mcp/json',
        headers: {'accept': 'text/event-stream'},
      );
      expect(get.status, 405);
      expect(get.headers.first('allow'), 'POST, DELETE');
    });

    test('a body that is not JSON is a 415', () async {
      final response = await McpTestClient(http).post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'content-type': 'text/plain'},
      );
      expect(response.status, 415);
    });

    test('malformed JSON is a parse error (400, -32700)', () async {
      final response = await http.send(
        'POST',
        '/mcp/public',
        body: '{"jsonrpc": "2.0", "id": 1,',
        headers: McpTestClient(http).headers,
      );
      expect(response.status, 400);
      expect(response.jsonMap['error'], containsPair('code', -32700));
    });

    test('a body above MCP_MAX_BODY is a 413', () async {
      final small = buildApp(env: {'MCP_MAX_BODY': '2048'});
      await small.boot();
      addTearDown(small.shutdown);
      final response = await McpTestClient(
        TestClient(small),
        path: '/mcp/public',
      ).callTool('add', {'a': 1, 'b': 2, 'pad': 'x' * 4096});
      expect(response.status, 413);
    });

    test('JSON nested past MCP_MAX_JSON_DEPTH is a 400', () async {
      final deep = '${'[' * 100}${']' * 100}';
      final response = await http.send(
        'POST',
        '/mcp/public',
        body: '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":$deep}}',
        headers: McpTestClient(http).headers,
      );
      expect(response.status, 400);
      expect(response.jsonMap['error'], containsPair('code', -32600));
    });

    test('a foreign Origin is a 403; APP_URL and no Origin pass', () async {
      final client = McpTestClient(http, path: '/mcp/public');
      final evil = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'https://evil.example'},
      );
      expect(evil.status, 403);
      final sandboxed = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'null'},
      );
      expect(sandboxed.status, 403);
      final own = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'https://shop.example.com:443'},
      );
      expect(own.status, 200);
      final local = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'http://localhost:6274'},
      );
      expect(local.status, 200, reason: 'localhost in APP_ENV=testing');
      expect((await client.ping()).status, 200);
    });

    test('localhost origins are refused in production', () async {
      final prod = buildApp(
        env: {
          'APP_ENV': 'production',
          'MCP_ALLOWED_ORIGINS': 'https://agent.example.org',
        },
      );
      await prod.boot();
      addTearDown(prod.shutdown);
      final client = McpTestClient(TestClient(prod), path: '/mcp/public');
      final local = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'http://localhost:6274'},
      );
      expect(local.status, 403);
      final listed = await client.post(
        McpTestClient.jsonRpcRequest(1, 'ping'),
        extra: {'origin': 'https://AGENT.example.org'},
      );
      expect(listed.status, 200);
    });

    test('batches: allowed in 2025-03-26, bounded, refused later', () async {
      final old = McpTestClient(http, protocolVersion: '2025-03-26');
      await old.initialize();
      final batch = await old.post([
        McpTestClient.jsonRpcRequest(1, 'ping'),
        jsonRpcNotification('notifications/initialized'),
        McpTestClient.jsonRpcRequest(2, 'tools/call', {
          'name': 'add',
          'arguments': {'a': 2, 'b': 3},
        }),
      ]);
      expect(batch.status, 200);
      final answers = batch.json! as List<Object?>;
      expect(answers, hasLength(2));
      expect(jsonEncode(answers), contains('Sum: 5'));

      final big = await old.post([
        for (var i = 0; i < 17; i++) McpTestClient.jsonRpcRequest(i, 'ping'),
      ]);
      expect(big.status, 400);
      expect((await old.post(<Object?>[])).status, 400);

      final modern = McpTestClient(http);
      await modern.initialize();
      final refused = await modern.post([
        McpTestClient.jsonRpcRequest(1, 'ping'),
      ]);
      expect(refused.status, 400);
    });

    test('initialize inside a batch is refused', () async {
      final response = await McpTestClient(http).post([
        McpTestClient.jsonRpcRequest(1, 'initialize', {
          'protocolVersion': '2025-03-26',
        }),
      ]);
      expect(response.status, 400);
    });

    test(
      'invalid JSON-RPC shapes are -32600; unknown methods -32601',
      () async {
        final mcp = McpTestClient(http, path: '/mcp/public');
        final wrongVersion = await mcp.post({
          'jsonrpc': '1.0',
          'id': 1,
          'method': 'ping',
        });
        expect(wrongVersion.jsonMap['error'], containsPair('code', -32600));
        final nullId = await mcp.post({
          'jsonrpc': '2.0',
          'id': null,
          'method': 'ping',
        });
        expect(nullId.jsonMap['error'], containsPair('code', -32600));
        final unknown = await mcp.request('completion/complete', {});
        unknown.assertError(McpErrorCode.methodNotFound);
        final badParams = await mcp.post({
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'tools/list',
          'params': [1, 2],
        });
        expect(badParams.jsonMap['error'], containsPair('code', -32602));
      },
    );
  });

  group('tools', () {
    late McpTestClient mcp;

    setUp(() async {
      mcp = McpTestClient(http.actingAs(Member(7)));
      await mcp.initialize();
    });

    test('tools/list derives inputSchema from rules', () async {
      final response = await mcp.listTools();
      response
        ..assertToolExists('add')
        ..assertToolHidden('admin_report');
      final add =
          (response.result!['tools']! as List<Object?>).first
              as Map<String, Object?>;
      expect(add['title'], 'Add numbers');
      expect(add['annotations'], {
        'readOnlyHint': true,
        'idempotentHint': true,
      });
      expect(add['inputSchema'], {
        'type': 'object',
        'properties': {
          'a': {'type': 'integer'},
          'b': {'type': 'integer', 'maximum': 1000},
        },
        'required': ['a', 'b'],
      });
      final weather = (response.result!['tools']! as List<Object?>)
          .cast<Map<String, Object?>>()
          .firstWhere((t) => t['name'] == 'weather');
      expect(weather['outputSchema'], containsPair('type', 'object'));
    });

    test('a valid call runs the handler', () async {
      (await mcp.callTool('add', {'a': 2, 'b': 40}))
        ..assertToolSucceeded()
        ..assertTextContains('Sum: 42');
    });

    test('invalid arguments are a tool error listing the fields', () async {
      (await mcp.callTool('add', {
        'a': 'two',
        'b': 5000,
      })).assertToolValidationErrors(['a', 'b'], exact: true);
      final missing = await mcp.callTool('add');
      missing.assertToolValidationErrors(['a', 'b']);
      expect(missing.text, contains('The arguments are invalid:'));
      expect(missing.text, contains('- a: The a field is required.'));
    });

    test('unknown and hidden tools are -32602 alike', () async {
      (await mcp.callTool('nope')).assertError(McpErrorCode.invalidParams);
      final hidden = await mcp.callTool('admin_report');
      hidden.assertError(McpErrorCode.invalidParams);
      expect(hidden.error!['message'], 'Unknown tool: admin_report');
      final admin = McpTestClient(http.actingAs(Member(1, admin: true)));
      await admin.initialize();
      (await admin.listTools()).assertToolExists('admin_report');
      (await admin.callTool('admin_report')).assertTextContains('secret');
    });

    test('malformed params are -32602', () async {
      (await mcp.request('tools/call', {
        'arguments': {},
      })).assertError(McpErrorCode.invalidParams);
      (await mcp.request('tools/call', {
        'name': 'add',
        'arguments': [1],
      })).assertError(McpErrorCode.invalidParams);
    });

    test('handlers run in the request zone: Auth, Mcp.context', () async {
      (await mcp.callTool('whoami')).assertStructured({
        'user': 7,
        'session': true,
        'context': true,
        'request': true,
      });
    });

    test('Gate.authorize failures are tool errors with the message', () async {
      (await mcp.callTool('gated'))
        ..assertToolFailed()
        ..assertTextContains('This action is unauthorized.');
      final admin = McpTestClient(http.actingAs(Member(1, admin: true)));
      await admin.initialize();
      (await admin.callTool('gated')).assertTextContains('published');
    });

    test('structured output: structuredContent and its JSON text', () async {
      final response = await mcp.callTool('weather', {'city': 'Denpasar'});
      response
        ..assertToolSucceeded()
        ..assertStructured({'city': 'Denpasar', 'celsius': 31.5});
      expect(jsonDecode(response.text), {'city': 'Denpasar', 'celsius': 31.5});
      (await mcp.callTool('weather', {'city': 'Nowhere'}))
        ..assertToolFailed()
        ..assertTextContains('An internal error occurred.');
    });

    test(
      'internal errors are sanitized unless APP_DEBUG',
      tags: 'security',
      () async {
        final response = await mcp.callTool('explode');
        response.assertToolFailed();
        expect(response.text, 'An internal error occurred.');
        expect(response.http.body, isNot(contains('hunter2')));

        final debug = buildApp(env: {'APP_DEBUG': 'true'});
        await debug.boot();
        addTearDown(debug.shutdown);
        final verbose = McpTestClient(TestClient(debug), path: '/mcp/public');
        (await verbose.callTool('explode')).assertTextContains('hunter2');
      },
    );

    test('progress and logs turn the response into an event stream', () async {
      final response = await mcp.callTool('import', {'steps': 3}, 'tok-1');
      expect(response.streamed, isTrue);
      expect(
        response.http.headers.first('content-type'),
        startsWith('text/event-stream'),
      );
      response
        ..assertToolSucceeded()
        ..assertStructured({'imported': 3})
        ..assertNotified('notifications/progress')
        ..assertNotified('notifications/message');
      final progress = [
        for (final n in response.notifications)
          if (n['method'] == 'notifications/progress') n['params'],
      ];
      expect(progress, [
        {
          'progressToken': 'tok-1',
          'progress': 1,
          'total': 3,
          'message': 'step 1',
        },
        {
          'progressToken': 'tok-1',
          'progress': 2,
          'total': 3,
          'message': 'step 2',
        },
        {
          'progressToken': 'tok-1',
          'progress': 3,
          'total': 3,
          'message': 'step 3',
        },
      ]);
      final logs = [
        for (final n in response.notifications)
          if (n['method'] == 'notifications/message') n['params'],
      ];
      expect(logs, [
        {'level': 'info', 'logger': 'import', 'data': 'starting'},
      ]);
    });

    test('also when the only one is sent right before the response', () async {
      (await mcp.request('logging/setLevel', {
        'level': 'error',
      })).assertSuccessful();
      final response = await mcp.callTool('import', {'steps': 1}, 'tok-1');
      response
        ..assertStructured({'imported': 1})
        ..assertNotified('notifications/progress');
      expect(response.streamed, isTrue);
    });

    test('logging/setLevel changes what the session receives', () async {
      (await mcp.request('logging/setLevel', {
        'level': 'debug',
      })).assertSuccessful();
      final verbose = await mcp.callTool('import', {'steps': 1});
      final levels = [
        for (final n in verbose.notifications) (n['params']! as Map)['level'],
      ];
      expect(levels, ['debug', 'info']);
      (await mcp.request('logging/setLevel', {
        'level': 'error',
      })).assertSuccessful();
      final quiet = await mcp.callTool('import', {'steps': 1});
      expect(quiet.streamed, isFalse, reason: 'no notification, plain JSON');
      (await mcp.request('logging/setLevel', {
        'level': 'loud',
      })).assertError(McpErrorCode.invalidParams);
    });

    test('the JSON-only endpoint drops notifications', () async {
      final json = McpTestClient(http, path: '/mcp/json');
      await json.initialize();
      final response = await json.callTool('import', {'steps': 2}, 'p');
      expect(response.streamed, isFalse);
      response.assertStructured({'imported': 2});
    });

    test(
      'notifications/cancelled stops a running call, without answer',
      () async {
        final call = mcp.callTool('slow');
        await slowStarted.future;
        final cancel = await mcp.notify('notifications/cancelled', {
          'requestId': 2, // initialize was 1
          'reason': 'user pressed stop',
        });
        expect(cancel.status, 202);
        final response = await call;
        expect(await slowFinished.future, isTrue);
        expect(response.status, 202, reason: 'no response to a cancelled call');
      },
    );

    // The client is still there, and waits.
    test('a step that a handler itself gave up is its failure, not a '
        'cancelled call', () async {
      Future<Object?> step() async {
        final step = CancellationToken()..cancel('It took too long.');
        return step.run(() async {
          CancellationToken.current!.throwIfCancelled();
          return 'not reached';
        });
      }

      final app = buildApp(
        server: McpServerDefinition(
          name: 'steps',
          tools: [
            McpServerTool.from(
              name: 'step',
              description: 'Has a step with a limit of its own.',
              handle: (input, context) => step(),
            ),
          ],
          resources: [_Step(step)],
        ),
      );
      await app.boot();
      addTearDown(app.shutdown);
      for (final version in ['2025-11-25', '2026-07-28']) {
        final mcp = McpTestClient(TestClient(app), protocolVersion: version);
        await mcp.initialize();
        (await mcp.callTool('step'))
          ..assertToolFailed()
          ..assertTextContains('An internal error occurred.');
        final read = await mcp.request('resources/read', {
          'uri': 'docs://step',
        });
        read.assertError(McpErrorCode.internalError);
      }
    });

    test('a call whose HTTP request ran past its timeout is stopped with '
        'enforce, and not without it', () async {
      for (final mode in ['enforce', 'observe']) {
        slowStarted = Completer<void>();
        slowFinished = Completer<bool>();
        final app = buildApp(env: {'HTTP_CANCEL_ON_TIMEOUT': mode});
        await app.boot();
        addTearDown(app.shutdown);
        // In one answer: a call that streams has answered at once.
        final json = McpTestClient(TestClient(app), path: '/mcp/json');
        await json.initialize();
        // After the first request: over a socket that one starts the server,
        // which gives the kernel its own HTTP_REQUEST_TIMEOUT.
        app.kernel.defaultTimeout = const Duration(milliseconds: 300);
        final response = await json.callTool('slow', {'ms': 900});
        expect(response.status, 503);
        expect(await slowFinished.future, mode == 'enforce', reason: mode);
      }
    });

    test('a cancellation from another isolate reaches the call', () async {
      final call = mcp.callTool('slow');
      await slowStarted.future;
      // What the isolate that received notifications/cancelled writes.
      await app.run(
        () => McpSessionStore(
          app.container.make<McpServers>().all.single,
          cache: Cache.store('process'),
          ttl: const Duration(minutes: 5),
        ).flagCancel(mcp.sessionId!, 2, 'from elsewhere'),
      );
      await call;
      expect(await slowFinished.future, isTrue);
    });
  });

  test('a URI that does not decode is one that is not there', () async {
    final mcp = McpTestClient(http);
    await mcp.initialize();
    for (final sku in ['%FF', '%C3%28', '%zz']) {
      final read = await mcp.request('resources/read', {
        'uri': 'docs://products/$sku',
      });
      read.assertError(McpErrorCode.resourceNotFound);
    }
  });

  group('sessions are bound to their principal', tags: 'security', () {
    test('another user cannot use the session (403)', () async {
      final alice = McpTestClient(http.actingAs(Member(1)));
      await alice.initialize();
      final mallory = McpTestClient(http.actingAs(Member(2)))
        ..sessionId = alice.sessionId
        ..protocolVersion = alice.protocolVersion;
      final stolen = await mallory.post(
        McpTestClient.jsonRpcRequest(5, 'ping'),
      );
      expect(stolen.status, 403);
      final guest = McpTestClient(http)..sessionId = alice.sessionId;
      expect(
        (await guest.post(McpTestClient.jsonRpcRequest(5, 'ping'))).status,
        403,
      );
      expect((await mallory.terminate()).status, 403);
      (await alice.ping()).assertSuccessful();
    });

    test('a user who cannot be read is no guest (503)', () async {
      addTearDown(() => guardOutage = null);
      final alice = McpTestClient(http.withToken('member-1'));
      await alice.initialize();
      guardOutage = const ServiceUnavailableHttpException();
      expect((await alice.ping()).status, 503);
      expect((await alice.terminate()).status, 503);

      // A session made now would be a guest's, open to who knows its id.
      final late = McpTestClient(http.withToken('member-1'));
      expect((await late.initialize()).status, 503);
      expect(late.sessionId, isNull);
      await McpTestClient(http).initialize();

      guardOutage = null;
      (await alice.ping()).assertSuccessful();
    });
  });

  group('stateless endpoint', () {
    test('answers without a session; GET and DELETE are 405', () async {
      final mcp = McpTestClient(http, path: '/mcp/public');
      final init = await mcp.initialize();
      init.assertSuccessful();
      expect(mcp.sessionId, isNull);
      (await mcp.callTool('add', {
        'a': 1,
        'b': 1,
      })).assertTextContains('Sum: 2');
      final fresh = McpTestClient(http, path: '/mcp/public');
      (await fresh.listTools()).assertToolExists('add');
      final get = await http.get(
        '/mcp/public',
        headers: {'accept': 'text/event-stream'},
      );
      expect(get.status, 405);
      expect(get.headers.first('allow'), 'POST');
      expect((await http.delete('/mcp/public')).status, 405);
    });

    test(
      "one client cannot cancel another client's request",
      tags: 'security',
      () async {
        final victim = McpTestClient(http, path: '/mcp/public');
        final call = victim.callTool('slow', {'ms': 400}); // request id 1
        await slowStarted.future;
        final attacker = McpTestClient(http, path: '/mcp/public');
        final cancel = await attacker.notify('notifications/cancelled', {
          'requestId': 1,
        });
        expect(cancel.status, 202);
        (await call).assertTextContains('done');
        expect(await slowFinished.future, isFalse, reason: 'ran to its end');
      },
    );
  });

  group('resources and prompts', () {
    late McpTestClient mcp;

    setUp(() async {
      mcp = McpTestClient(http);
      await mcp.initialize();
    });

    test('resources/list and resources/read', () async {
      final list = await mcp.listResources();
      expect(list.result!['resources'], [
        {
          'uri': 'docs://overview',
          'name': 'overview',
          'description': 'The overview.',
          'mimeType': 'text/markdown',
        },
      ]);
      final read = await mcp.readResource('docs://overview');
      expect(read.result!['contents'], [
        {
          'uri': 'docs://overview',
          'mimeType': 'text/markdown',
          'text': '# Overview',
        },
      ]);
    });

    test('templates are listed, matched and validated', () async {
      final templates = await mcp.listResourceTemplates();
      expect(templates.result!['resourceTemplates'], [
        {
          'uriTemplate': 'docs://products/{sku}',
          'name': 'product',
          'mimeType': 'application/json',
        },
      ]);
      final read = await mcp.readResource('docs://products/TEA-01');
      final contents =
          (read.result!['contents']! as List<Object?>).single
              as Map<String, Object?>;
      expect(contents['mimeType'], 'application/json');
      expect(jsonDecode(contents['text']! as String), {
        'sku': 'TEA-01',
        'name': 'Product TEA-01',
      });
      final invalid = await mcp.readResource('docs://products/a%20b');
      invalid.assertError(McpErrorCode.invalidParams);
      expect(jsonEncode(invalid.error), contains('sku'));
      (await mcp.readResource('docs://products/missing'))
          .assertError(McpErrorCode.resourceNotFound);
      (await mcp.readResource('docs://nothing'))
          .assertError(McpErrorCode.resourceNotFound);
      (await mcp.readResource('x' * 5000))
          .assertError(McpErrorCode.invalidParams);
    });

    test('prompts derive arguments from rules and validate them', () async {
      final list = await mcp.listPrompts();
      expect(list.result!['prompts'], [
        {
          'name': 'summarize',
          'description': 'Summarizes a topic.',
          'arguments': [
            {
              'name': 'topic',
              'description': 'What to summarize.',
              'required': true,
            },
            {'name': 'tone', 'required': false},
          ],
        },
      ]);
      final prompt = await mcp.getPrompt('summarize', {
        'topic': 'tea',
        'tone': 'casual',
      });
      expect(prompt.result!['messages'], [
        {
          'role': 'user',
          'content': {'type': 'text', 'text': 'Summarize tea (casual).'},
        },
        {
          'role': 'assistant',
          'content': {'type': 'text', 'text': 'Sure.'},
        },
      ]);
      (await mcp.getPrompt('summarize', {
        'tone': 'angry',
      })).assertError(McpErrorCode.invalidParams);
      (await mcp.getPrompt('nope')).assertError(McpErrorCode.invalidParams);
    });
  });

  group('pagination', () {
    test('lists are paged with an opaque cursor', () async {
      final paged = buildApp(server: testServer(pageSize: 3));
      await paged.boot();
      addTearDown(paged.shutdown);
      final mcp = McpTestClient(TestClient(paged), path: '/mcp/public');
      final names = <String>[];
      String? cursor;
      var pages = 0;
      do {
        final page = await mcp.listTools(cursor: cursor);
        names.addAll(page.toolNames);
        cursor = page.result!['nextCursor'] as String?;
        pages++;
      } while (cursor != null);
      expect(pages, 3, reason: '7 visible tools, 3 per page');
      expect(names, hasLength(7));
      (await mcp.listTools(cursor: 'garbage'))
          .assertError(McpErrorCode.invalidParams);
    });
  });
}
