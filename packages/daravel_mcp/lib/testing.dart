/// Testing MCP endpoints: [McpTestClient] speaks Streamable HTTP through a
/// `daravel_test` `TestClient`, so the same test runs in process or over a
/// real socket (`DARAVEL_TEST_TRANSPORT=socket`), with fluent assertions
/// on what the server answered.
///
/// ```dart
/// final mcp = McpTestClient(TestClient(app).withToken(token));
/// await mcp.initialize();
/// (await mcp.callTool('search_products', {'query': 'tea'}))
///   ..assertToolSucceeded()
///   ..assertTextContains('Green tea');
/// ```
library;

import 'dart:convert';

import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'src/modern.dart';
import 'src/protocol.dart';

/// An MCP client for tests, over a [TestClient].
final class McpTestClient {
  /// A client of the endpoint at [path] through [http] (its headers, token
  /// and `actingAs` apply to every request).
  McpTestClient(
    this.http, {
    this.path = '/mcp',
    this.protocolVersion = '2025-11-25',
  });

  /// The HTTP test client.
  final TestClient http;

  /// The endpoint.
  final String path;

  /// The revision asked for at [initialize]; afterwards the negotiated one.
  /// `2026-07-28` needs no [initialize]: every [request] says by itself
  /// what the client is and speaks.
  String protocolVersion;

  /// The `Mcp-Session-Id` the server gave at [initialize] (null for a
  /// stateless endpoint); sent with every later request.
  String? sessionId;

  /// What `initialize` (or `server/discover`) answered.
  Map<String, Object?>? serverInfo;

  var _nextId = 1;

  /// The headers of every request.
  Map<String, String> get headers => <String, String>{
    'accept': 'application/json, text/event-stream',
    'content-type': 'application/json',
    if (_initialized || _modern) 'mcp-protocol-version': protocolVersion,
    'mcp-session-id': ?sessionId,
  };

  bool _initialized = false;

  bool get _modern => modernProtocolVersions.contains(protocolVersion);

  /// What a request of 2026-07-28 says of the client in its `_meta`.
  Map<String, Object?> _clientMeta = const {
    metaClientInfo: {'name': 'daravel-mcp-test', 'version': '1.0.0'},
    metaClientCapabilities: <String, Object?>{},
  };

  /// Sends `initialize` and `notifications/initialized`, keeping the
  /// session id and the negotiated revision. For 2026-07-28, which has
  /// neither, it asks `server/discover`, and every later request carries
  /// [clientInfo] and [capabilities]: a test runs with either revision.
  Future<McpTestResponse> initialize({
    Map<String, Object?> clientInfo = const {
      'name': 'daravel-mcp-test',
      'version': '1.0.0',
    },
    Map<String, Object?> capabilities = const {},
  }) async {
    if (_modern) {
      _clientMeta = {
        metaClientInfo: clientInfo,
        metaClientCapabilities: capabilities,
      };
      final discovered = await request('server/discover');
      serverInfo = discovered.result;
      return discovered;
    }
    final response = await request('initialize', <String, Object?>{
      'protocolVersion': protocolVersion,
      'capabilities': capabilities,
      'clientInfo': clientInfo,
    });
    final result = response.result;
    if (result != null) {
      sessionId = response.http.headers.first('mcp-session-id');
      protocolVersion = result['protocolVersion']! as String;
      serverInfo = result;
      _initialized = true;
      final ready = await notify('notifications/initialized');
      expect(
        ready.status,
        202,
        reason: 'notifications/initialized is answered with 202 Accepted',
      );
    }
    return response;
  }

  /// Sends the request [method] with [params] and reads the response (and
  /// the notifications before it, when the server streamed them).
  Future<McpTestResponse> request(
    String method, [
    Map<String, Object?>? params,
    Object? progressToken,
  ]) async {
    final id = _nextId++;
    final body = jsonRpcRequest(id, method, params, progressToken);
    final response = await (_modern ? _postModern(body) : post(body));
    return McpTestResponse.read(response, id);
  }

  /// Posts [body] with the metadata of 2026-07-28 (its own `_meta` wins),
  /// and the headers that repeat what it asks for.
  Future<TestResponse> _postModern(Map<String, Object?> body) {
    final params = switch (body['params']) {
      final Map<String, Object?> params => params,
      _ => const <String, Object?>{},
    };
    final name = params['name'] ?? params['uri'];
    return post(
      <String, Object?>{
        ...body,
        'params': <String, Object?>{
          ...params,
          '_meta': <String, Object?>{
            metaProtocolVersion: protocolVersion,
            ..._clientMeta,
            if (params['_meta'] case final Map<String, Object?> own) ...own,
          },
        },
      },
      extra: <String, String>{
        'mcp-method': body['method']! as String,
        if (name is String) 'mcp-name': encodeHeaderValue(name),
      },
    );
  }

  /// The JSON-RPC request [id] of [method].
  static Map<String, Object?> jsonRpcRequest(
    Object id,
    String method, [
    Map<String, Object?>? params,
    Object? progressToken,
  ]) => <String, Object?>{
    'jsonrpc': '2.0',
    'id': id,
    'method': method,
    if (params != null || progressToken != null)
      'params': <String, Object?>{
        ...?params,
        if (progressToken != null)
          '_meta': <String, Object?>{
            if (params?['_meta'] case final Map<String, Object?> meta) ...meta,
            'progressToken': progressToken,
          },
      },
  };

  /// Sends the notification [method] (answered with 202, no body).
  Future<TestResponse> notify(String method, [Map<String, Object?>? params]) =>
      post(jsonRpcNotification(method, params));

  /// Posts [payload] (any JSON) with this client's [headers] and [extra].
  Future<TestResponse> post(Object? payload, {Map<String, String>? extra}) =>
      http.send(
        'POST',
        path,
        body: jsonEncode(payload),
        headers: <String, String>{...headers, ...?extra},
      );

  /// `ping`.
  Future<McpTestResponse> ping() => request('ping');

  /// `tools/list`.
  Future<McpTestResponse> listTools({String? cursor}) =>
      request('tools/list', <String, Object?>{'cursor': ?cursor});

  /// `tools/call` of [name] with [arguments].
  Future<McpTestResponse> callTool(
    String name, [
    Map<String, Object?> arguments = const {},
    Object? progressToken,
  ]) => request('tools/call', <String, Object?>{
    'name': name,
    'arguments': arguments,
  }, progressToken);

  /// `resources/list`.
  Future<McpTestResponse> listResources({String? cursor}) =>
      request('resources/list', <String, Object?>{'cursor': ?cursor});

  /// `resources/templates/list`.
  Future<McpTestResponse> listResourceTemplates() =>
      request('resources/templates/list');

  /// `resources/read` of [uri].
  Future<McpTestResponse> readResource(String uri) =>
      request('resources/read', <String, Object?>{'uri': uri});

  /// `prompts/list`.
  Future<McpTestResponse> listPrompts() => request('prompts/list');

  /// `prompts/get` of [name] with [arguments].
  Future<McpTestResponse> getPrompt(
    String name, [
    Map<String, String> arguments = const {},
  ]) => request('prompts/get', <String, Object?>{
    'name': name,
    'arguments': arguments,
  });

  /// `DELETE`: ends the session.
  Future<TestResponse> terminate() => http.delete(
    path,
    headers: <String, String>{'mcp-session-id': ?sessionId},
  );
}

/// One answer of an MCP endpoint: the JSON-RPC response to the request and,
/// when the server streamed it, the notifications sent before it.
final class McpTestResponse {
  McpTestResponse._(this.http, this.message, this.notifications, this.streamed);

  /// Reads the response to request [id] from [http]: a JSON body or a
  /// server-sent event stream.
  factory McpTestResponse.read(TestResponse http, Object id) {
    final type = http.headers.first('content-type') ?? '';
    if (type.startsWith('text/event-stream')) {
      final messages = parseSse(http.body);
      final notifications = [
        for (final m in messages)
          if (!m.containsKey('id') && m['method'] is String) m,
      ];
      final answer = messages.where((m) => m['id'] == id).toList();
      return McpTestResponse._(
        http,
        answer.isEmpty ? const <String, Object?>{} : answer.single,
        notifications,
        true,
      );
    }
    final json = http.body.isEmpty ? null : jsonDecode(http.body);
    return McpTestResponse._(
      http,
      json is Map<String, Object?> ? json : const <String, Object?>{},
      const [],
      false,
    );
  }

  /// The JSON objects of the `data:` lines of a server-sent event stream.
  static List<Map<String, Object?>> parseSse(String body) {
    final messages = <Map<String, Object?>>[];
    for (final block in body.replaceAll('\r\n', '\n').split('\n\n')) {
      final data = [
        for (final line in block.split('\n'))
          if (line.startsWith('data:'))
            line.substring(5).startsWith(' ')
                ? line.substring(6)
                : line.substring(5),
      ].join('\n');
      if (data.isEmpty) {
        continue;
      }
      final decoded = jsonDecode(data);
      if (decoded is Map<String, Object?>) {
        messages.add(decoded);
      }
    }
    return messages;
  }

  /// The HTTP response.
  final TestResponse http;

  /// The JSON-RPC response (empty when there was none).
  final Map<String, Object?> message;

  /// Notifications streamed before the response.
  final List<Map<String, Object?>> notifications;

  /// Whether the server answered with a server-sent event stream.
  final bool streamed;

  /// The HTTP status.
  int get status => http.status;

  /// The `result`, or null.
  Map<String, Object?>? get result => switch (message['result']) {
    final Map<String, Object?> result => result,
    _ => null,
  };

  /// The `error`, or null.
  Map<String, Object?>? get error => switch (message['error']) {
    final Map<String, Object?> error => error,
    _ => null,
  };

  /// The text blocks of a tool result, joined by new lines.
  String get text => [
    for (final block in (result?['content'] as List<Object?>?) ?? const [])
      if (block case {'type': 'text', 'text': final String text}) text,
  ].join('\n');

  /// The `structuredContent` of a tool result, or null.
  Map<String, Object?>? get structured =>
      switch (result?['structuredContent']) {
        final Map<String, Object?> data => data,
        _ => null,
      };

  /// Names of the tools of a `tools/list` result.
  List<String> get toolNames => [
    for (final tool in (result?['tools'] as List<Object?>?) ?? const [])
      if (tool case {'name': final String name}) name,
  ];

  /// Asserts the request succeeded (a `result`, no `error`).
  McpTestResponse assertSuccessful() {
    expect(error, isNull, reason: 'the JSON-RPC error: $error');
    expect(result, isNotNull, reason: 'a JSON-RPC result');
    return this;
  }

  /// Asserts a JSON-RPC error, of [code] when given.
  McpTestResponse assertError([int? code]) {
    expect(error, isNotNull, reason: 'a JSON-RPC error, got $message');
    if (code != null) {
      expect(error!['code'], code, reason: 'the error code of $error');
    }
    return this;
  }

  /// Asserts a `tools/list` result offers [name].
  McpTestResponse assertToolExists(String name) {
    assertSuccessful();
    expect(toolNames, contains(name), reason: 'tools/list offers $name');
    return this;
  }

  /// Asserts a `tools/list` result does not offer [name].
  McpTestResponse assertToolHidden(String name) {
    assertSuccessful();
    expect(toolNames, isNot(contains(name)), reason: 'tools/list hides $name');
    return this;
  }

  /// Asserts a tool call returned a result that is not an error.
  McpTestResponse assertToolSucceeded() {
    assertSuccessful();
    expect(result!['isError'], isNot(true), reason: 'the tool failed: $text');
    return this;
  }

  /// Asserts a tool call returned an error result (`isError`).
  McpTestResponse assertToolFailed() {
    assertSuccessful();
    expect(result!['isError'], isTrue, reason: 'the tool did not fail: $text');
    return this;
  }

  /// Asserts a tool call failed validation of exactly [fields] (or at
  /// least them, with [exact] false).
  McpTestResponse assertToolValidationErrors(
    List<String> fields, {
    bool exact = false,
  }) {
    assertToolFailed();
    final errors = switch (structured?['errors']) {
      final Map<String, Object?> errors => errors.keys.toList(),
      _ => [
        for (final line in text.split('\n'))
          if (line.startsWith('- ')) line.substring(2).split(':').first,
      ],
    };
    if (exact) {
      expect(errors.toSet(), fields.toSet(), reason: text);
    } else {
      expect(errors, containsAll(fields), reason: text);
    }
    return this;
  }

  /// Asserts the result's text contains [fragment].
  McpTestResponse assertTextContains(String fragment) {
    assertSuccessful();
    expect(text, contains(fragment));
    return this;
  }

  /// Asserts `structuredContent` holds [subset] (each key with that value).
  McpTestResponse assertStructured(Map<String, Object?> subset) {
    assertSuccessful();
    final data = structured;
    expect(data, isNotNull, reason: 'structuredContent');
    for (final MapEntry(:key, :value) in subset.entries) {
      expect(data![key], value, reason: 'structuredContent[$key]');
    }
    return this;
  }

  /// Asserts the server streamed a notification of [method].
  McpTestResponse assertNotified(String method) {
    expect(
      notifications.map((n) => n['method']),
      contains(method),
      reason: 'a $method notification before the response',
    );
    return this;
  }
}
