/// MCP 2026-07-28 ("modern" in the specification: no `initialize`, every
/// request says itself what it speaks) beside the four revisions with a
/// handshake. Above a test stands the paragraph it holds the server to.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mcp/daravel_mcp.dart';
import 'package:daravel_mcp/testing.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'stdio_test.dart' show StdioHarness, request;
import 'stream_test.dart' show EventReader;
import 'support.dart';

const _version = 'io.modelcontextprotocol/protocolVersion';
const _clientInfo = 'io.modelcontextprotocol/clientInfo';
const _capabilities = 'io.modelcontextprotocol/clientCapabilities';
const _logLevel = 'io.modelcontextprotocol/logLevel';
const _serverInfo = 'io.modelcontextprotocol/serverInfo';

const _allVersions = [
  '2026-07-28',
  '2025-11-25',
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// A request as a client of 2026-07-28 writes it; [meta] is merged into its
/// `_meta`, where null takes a field away.
Map<String, Object?> _call(
  String method, {
  Map<String, Object?> params = const {},
  Map<String, Object?> meta = const {},
  Object? id = 1,
}) => {
  'jsonrpc': '2.0',
  'id': id,
  'method': method,
  'params': {
    ...params,
    '_meta': {
      _version: '2026-07-28',
      _clientInfo: {'name': 'ExampleClient', 'version': '1.0.0'},
      _capabilities: <String, Object?>{},
      ...meta,
    }..removeWhere((_, value) => value == null),
  },
};

Map<String, Object?> _tool(
  String name, {
  Map<String, Object?> arguments = const {},
  Map<String, Object?> meta = const {},
  Object? id = 1,
}) => _call(
  'tools/call',
  params: {'name': name, 'arguments': arguments},
  meta: meta,
  id: id,
);

/// The headers that go with [message]; null in [other] takes one away.
Map<String, String> _headers(
  Object? message, [
  Map<String, String?> other = const {},
]) {
  final (method, name) = switch (message) {
    {'method': final String method, 'params': final Map<String, Object?> p} => (
      method,
      p['name'] ?? p['uri'],
    ),
    {'method': final String method} => (method, null),
    _ => (null, null),
  };
  final headers = <String, String?>{
    'accept': 'application/json, text/event-stream',
    'content-type': 'application/json',
    'mcp-protocol-version': '2026-07-28',
    'mcp-method': method,
    if (name is String) 'mcp-name': name,
    ...other,
  };
  return {for (final MapEntry(:key, :value) in headers.entries) key: ?value};
}

Request _request(
  Object? message, {
  String path = '/mcp',
  Map<String, String?> headers = const {},
}) => Request.fake(
  method: 'POST',
  path: path,
  headers: _headers(message, headers),
  body: jsonEncode(message),
);

/// A call of [tool] as a client of the revision before sends it.
Request _oldCall(String tool, {required String path}) => Request.fake(
  method: 'POST',
  path: path,
  headers: const {
    'accept': 'application/json, text/event-stream',
    'content-type': 'application/json',
    'mcp-protocol-version': '2025-11-25',
  },
  body: jsonEncode({
    'jsonrpc': '2.0',
    'id': 1,
    'method': 'tools/call',
    'params': {
      'name': tool,
      'arguments': <String, Object?>{},
      '_meta': {'progressToken': 1},
    },
  }),
);

/// The error of [response], which has [status], [code] and the [id] of the
/// request (none when it could not be read).
Map<String, Object?> _error(
  TestResponse response,
  int status,
  int code, {
  Object? id = 1,
  String? reason,
}) {
  expect(response.status, status, reason: '$reason: ${response.body}');
  final body = response.jsonMap;
  expect(body['jsonrpc'], '2.0');
  expect(body.containsKey('result'), isFalse);
  final error = body['error']! as Map<String, Object?>;
  expect(error['code'], code, reason: '$reason: ${response.body}');
  if (id == null) {
    expect(body.containsKey('id'), isFalse, reason: 'no id rather than null');
  } else {
    expect(body['id'], id, reason: reason);
  }
  return error;
}

Map<String, Object?> _result(TestResponse response) {
  expect(response.status, 200, reason: response.body);
  final result = response.jsonMap['result'];
  expect(result, isNotNull, reason: response.body);
  return result! as Map<String, Object?>;
}

/// What the handler knows of its caller.
final class _Caller extends McpServerTool {
  @override
  String get name => 'caller';

  @override
  String get description => 'What this request said of its client.';

  @override
  Object? handle(ValidatedData input, McpContext context) => {
    'version': context.protocolVersion,
    'client': context.session.clientInfo,
    'capabilities': context.session.clientCapabilities,
    'session': context.sessionId,
    'principal': context.session.principal,
  };
}

/// Reports progress until it is cancelled (at most 10 s).
final class _Ticking extends McpServerTool {
  _Ticking(this.cancelled);

  final Completer<bool> cancelled;

  @override
  String get name => 'ticking';

  @override
  String get description => 'Reports progress until cancelled.';

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    for (var i = 1; i <= 500 && !context.isCancelled; i++) {
      context.progress(i);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    cancelled.complete(context.isCancelled);
    return 'done';
  }
}

/// Needs what the client did not declare.
final class _Sampling extends McpServerTool {
  @override
  String get name => 'needs_sampling';

  @override
  String get description => 'Needs a client that samples.';

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      throw const McpError(
        -32021,
        'Missing required client capability',
        data: {
          'requiredCapabilities': {'sampling': <String, Object?>{}},
        },
      );
}

/// Fails with an error of its own choice.
final class _Refusing extends McpServerTool {
  @override
  String get name => 'refusing';

  @override
  String get description => 'What a server behind this one said.';

  @override
  Object? handle(ValidatedData input, McpContext context) =>
      throw const McpError(McpErrorCode.methodNotFound, 'No such method there');
}

/// Fails with the code it is asked for.
final class _Coded extends McpServerTool {
  @override
  String get name => 'coded';

  @override
  String get description => 'Fails with a code.';

  @override
  Map<String, Object> get rules => const {'code': 'required|integer'};

  @override
  Object? handle(ValidatedData input, McpContext context) => throw McpError(
    input.integer('code'),
    'Open the address',
    data: const {'url': 'https://example.com'},
  );
}

final class _Hello extends McpServerPrompt {
  @override
  String get name => 'Hello, 世界';

  @override
  Object? handle(ValidatedData arguments, McpContext context) => 'Hello!';
}

final class _Greeting extends McpServerResource {
  @override
  String get uri => 'docs://grüße';

  @override
  String get name => 'greeting';

  @override
  Object? read(McpContext context) => 'Hallo';
}

/// Two rows that belong together, with a silence between them, or a word on
/// how far it is.
final class _Booking extends McpServerTool {
  _Booking(this.connection, {this.tells = false});

  final String? connection;
  final bool tells;

  @override
  String get name => 'book';

  @override
  String get description => 'Books an order and its payment.';

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    await DB.table('rows', connection: connection).insert({'what': 'order'});
    await Future<void>.delayed(const Duration(milliseconds: 150));
    if (tells) {
      context.progress(1, total: 2);
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await DB.table('rows', connection: connection).insert({'what': 'payment'});
    return 'booked';
  }
}

/// `DB.transaction` around the route, on one connection.
final class _InTransaction implements Middleware {
  const _InTransaction(this.connection);

  final String? connection;

  @override
  Future<Response> handle(Request request, Next next) =>
      DB.transaction(() => next(request), connection: connection);
}

late Completer<bool> _tickingCancelled;

/// The shared server and what only these tests need.
McpServerDefinition _server() {
  final shared = testServer();
  return McpServerDefinition(
    name: shared.name,
    version: shared.version,
    title: shared.title,
    instructions: shared.instructions,
    tools: [
      ...shared.tools,
      _Caller(),
      _Ticking(_tickingCancelled),
      _Sampling(),
      _Refusing(),
      _Coded(),
    ],
    resources: [...shared.resources, _Greeting()],
    resourceTemplates: shared.resourceTemplates,
    prompts: [...shared.prompts, _Hello()],
  );
}

/// Every request a client may send, by name, without its `_meta`.
const _dialogue = <(String, Map<String, Object?>)>[
  ('tools/list', {}),
  (
    'tools/call',
    {
      'name': 'add',
      'arguments': {'a': 20, 'b': 22},
    },
  ),
  (
    'tools/call',
    {
      'name': 'add',
      'arguments': {'a': 'x'},
    },
  ),
  (
    'tools/call',
    {
      'name': 'weather',
      'arguments': {'city': 'Rome'},
    },
  ),
  ('resources/list', {}),
  ('resources/templates/list', {}),
  ('resources/read', {'uri': 'docs://overview'}),
  ('resources/read', {'uri': 'docs://products/A1'}),
  ('prompts/list', {}),
  (
    'prompts/get',
    {
      'name': 'summarize',
      'arguments': {'topic': 'tea'},
    },
  ),
];

const _cacheable = {
  'server/discover',
  'tools/list',
  'prompts/list',
  'resources/list',
  'resources/templates/list',
  'resources/read',
};

void main() {
  late Application app;
  late TestClient http;

  setUp(() async {
    slowStarted = Completer<void>();
    slowFinished = Completer<bool>();
    _tickingCancelled = Completer<bool>();
    app = buildApp(server: _server());
    await app.boot();
    http = TestClient(app);
  });

  tearDown(() => app.shutdown());

  Future<TestResponse> post(
    Object? message, {
    String path = '/mcp',
    Map<String, String?> headers = const {},
    TestClient? client,
  }) => (client ?? http).send(
    'POST',
    path,
    headers: _headers(message, headers),
    body: jsonEncode(message),
  );

  group('server/discover', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/server/discover#discoverresult
    test('answers what the server speaks, offers and is, on every kind of '
        'endpoint and without a session', () async {
      for (final path in ['/mcp', '/mcp/public', '/mcp/json']) {
        final response = await post(_call('server/discover'), path: path);
        expect(response.status, 200, reason: path);
        expect(response.headers.contentType, startsWith('application/json'));
        expect(response.headers.first('mcp-session-id'), isNull);
        expect(response.jsonMap, {
          'jsonrpc': '2.0',
          'id': 1,
          'result': {
            'resultType': 'complete',
            'supportedVersions': ['2026-07-28'],
            'capabilities': {
              'logging': <String, Object?>{},
              'tools': {'listChanged': false},
              'resources': {'subscribe': false, 'listChanged': false},
              'prompts': {'listChanged': false},
            },
            'instructions': 'Use the tools.',
            'ttlMs': 0,
            'cacheScope': 'private',
            '_meta': {
              _serverInfo: {
                'name': 'test',
                'version': '2.0.0',
                'title': 'Test server',
              },
            },
          },
        });
      }
    });
  });

  group('the metadata of a request', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('a required field that is missing is a 400 with -32602', () async {
      final malformed = <String, Map<String, Object?>>{
        _version: {_version: null},
        _capabilities: {_capabilities: null},
        '$_version of another type': {_version: 20260728},
        '$_capabilities of another type': {_capabilities: 'none'},
      };
      for (final MapEntry(key: field, value: meta) in malformed.entries) {
        final error = _error(
          await post(_call('tools/list', meta: meta)),
          400,
          -32602,
          reason: field,
        );
        expect(error['message'], contains(field.split(' ').first));
      }
      // Not "unsupported", which the revision in the header is not.
      _error(
        await post(
          _call('tools/list', meta: {_version: 20260728}),
          headers: {'mcp-protocol-version': '2025-11-25'},
        ),
        400,
        -32602,
      );
      for (final params in [
        null,
        <String, Object?>{},
        {'_meta': <String, Object?>{}},
        {'_meta': 'x'},
      ]) {
        final message = {
          'jsonrpc': '2.0',
          'id': 'abc',
          'method': 'tools/list',
          'params': ?params,
        };
        _error(await post(message), 400, -32602, id: 'abc');
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('clientInfo is not required', () async {
      _result(await post(_call('tools/list', meta: {_clientInfo: null})));
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#statelessness
    test('what one request says of its client is not kept for the '
        'next', () async {
      Future<Object?> caller(Map<String, Object?> meta) async =>
          _result(await post(_tool('caller', meta: meta)))['structuredContent'];

      expect(
        await caller({
          _clientInfo: {'name': 'first', 'version': '1'},
          _capabilities: {'sampling': <String, Object?>{}},
        }),
        {
          'version': '2026-07-28',
          'client': {'name': 'first', 'version': '1'},
          'capabilities': {'sampling': <String, Object?>{}},
          'session': null,
          'principal': null,
        },
      );
      expect(await caller({_clientInfo: null}), {
        'version': '2026-07-28',
        'client': <String, Object?>{},
        'capabilities': <String, Object?>{},
        'session': null,
        'principal': null,
      });
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('a capability the client did not declare: -32021 is a 400', () async {
      final error = _error(await post(_tool('needs_sampling')), 400, -32021);
      expect(error['data'], {
        'requiredCapabilities': {'sampling': <String, Object?>{}},
      });
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning#protocol-version-negotiation
    test('a version the server does not speak is a 400 with -32022 and the '
        'versions it does', () async {
      for (final asked in ['2099-01-01', '1900-01-01', 'latest', '']) {
        for (final method in ['server/discover', 'tools/list', 'nope']) {
          final error = _error(
            await post(
              _call(method, meta: {_version: asked, _capabilities: null}),
              headers: {'mcp-protocol-version': asked},
            ),
            400,
            -32022,
            reason: '$method $asked',
          );
          expect(error['message'], 'Unsupported protocol version');
          expect(error['data'], {
            'supported': _allVersions,
            'requested': asked,
          });
        }
      }
      // Without _meta, as before 2026-07-28, the header alone says it.
      for (final path in ['/mcp', '/mcp/public']) {
        final error = _error(
          await post(
            {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'},
            path: path,
            headers: {'mcp-protocol-version': '2099-01-01'},
          ),
          400,
          -32022,
          reason: path,
        );
        expect(error['data'], containsPair('requested', '2099-01-01'));
      }
      // What the body has to be is for a revision that is known.
      for (final body in <Object?>[
        [_call('tools/list')],
        <Object?>[],
        {'jsonrpc': '2.0', 'result': <String, Object?>{}},
      ]) {
        _error(
          await post(body, headers: {'mcp-protocol-version': '2099-01-01'}),
          400,
          -32022,
          id: null,
          reason: '$body',
        );
      }
    });
  });

  group('headers', () {
    void mismatch(TestResponse response, String header, {String? reason}) {
      final error = _error(response, 400, -32020, reason: reason ?? header);
      expect(error['message'], startsWith('Header mismatch: $header'));
    }

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#protocol-version-header
    test('MCP-Protocol-Version must be there and that of _meta', () async {
      for (final version in [null, '2025-11-25', '2099-01-01']) {
        mismatch(
          await post(
            _call('tools/list'),
            headers: {'mcp-protocol-version': version},
          ),
          'MCP-Protocol-Version',
          reason: 'the header $version',
        );
      }
      mismatch(
        await post(_call('tools/list', meta: {_version: '2099-01-01'})),
        'MCP-Protocol-Version',
      );
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#standard-request-headers
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#case-sensitivity
    test('Mcp-Method must be there and the method of the body', () async {
      for (final method in [null, '', 'tools/call', 'TOOLS/LIST']) {
        mismatch(
          await post(_call('tools/list'), headers: {'mcp-method': method}),
          'Mcp-Method',
          reason: 'the header $method',
        );
      }
      // Only Mcp-Name may be encoded.
      mismatch(
        await post(
          _call('tools/list'),
          headers: {'mcp-method': '=?base64?dG9vbHMvbGlzdA==?='},
        ),
        'Mcp-Method',
      );
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#standard-request-headers
    test('Mcp-Name must be there and name the tool, prompt or '
        'resource', () async {
      final named = [
        _tool('add', arguments: {'a': 1, 'b': 2}),
        _call(
          'prompts/get',
          params: {
            'name': 'summarize',
            'arguments': {'topic': 'tea'},
          },
        ),
        _call('resources/read', params: {'uri': 'docs://overview'}),
      ];
      for (final message in named) {
        for (final name in [null, 'whoami', 'ADD']) {
          mismatch(
            await post(message, headers: {'mcp-name': name}),
            'Mcp-Name',
            reason: '${message['method']} with the header $name',
          );
        }
        _result(await post(message));
      }
      // The header is asked for by the method, also when the body forgets
      // what it repeats.
      for (final method in ['tools/call', 'prompts/get', 'resources/read']) {
        mismatch(await post(_call(method)), 'Mcp-Name', reason: method);
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#value-encoding
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#server-validation
    test('an encoded Mcp-Name is decoded before it is compared', () async {
      // The examples of the specification.
      const encoded = {
        'us-west1': 'us-west1',
        'Hello, 世界': '=?base64?SGVsbG8sIOS4lueVjA==?=',
        ' padded ': '=?base64?IHBhZGRlZCA=?=',
        'line1\nline2': '=?base64?bGluZTEKbGluZTI=?=',
        '=?base64?literal?=': '=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=',
      };
      for (final MapEntry(key: name, value: header) in encoded.entries) {
        final message = _call('prompts/get', params: {'name': name});
        final response = await post(message, headers: {'mcp-name': header});
        if (name == 'Hello, 世界') {
          _result(response);
        } else {
          // Past the headers: there is no such prompt.
          _error(response, 200, -32602, reason: name);
        }
        mismatch(
          await post(message, headers: {'mcp-name': '=?base64?YWRk?='}),
          'Mcp-Name',
          reason: name,
        );
      }
      _result(
        await post(
          _call('resources/read', params: {'uri': 'docs://grüße'}),
          headers: {'mcp-name': '=?base64?ZG9jczovL2dyw7zDn2U=?='},
        ),
      );
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#server-validation
    test('a value with invalid characters or Base64 is refused', () async {
      final read = _call('resources/read', params: {'uri': 'docs://grüße'});
      for (final value in [
        'docs://grüße', // must have been encoded
        '=?base64?ZG9jczovL2dyw7zDn2U?=', // no padding
        '=?base64?***?=',
        '=?base64?/w==?=', // not UTF-8
        '=?BASE64?ZG9jczovL2dyw7zDn2U=?=',
      ]) {
        mismatch(
          await post(read, headers: {'mcp-name': value}),
          'Mcp-Name',
          reason: value,
        );
      }
      // Even where the body holds the same characters.
      mismatch(
        await post(_call('prompts/get', params: {'name': '=?base64?***?='})),
        'Mcp-Name',
      );
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#server-validation
    test('a value is held against the body to the letter: a proxy may have '
        'judged by it', () async {
      final call = _tool('add', arguments: {'a': 1, 'b': 2});
      for (final (header, value) in [
        // Not the whitespace of HTTP, which is spaces and tabs.
        ('mcp-name', 'add\u00A0'),
        ('mcp-name', '\u0085add'),
        ('mcp-name', 'add\x0B'),
        ('mcp-name', '\x0Cadd'),
        ('mcp-method', 'tools/call\u00A0'),
        ('mcp-protocol-version', '2026-07-28\u00A0'),
        // Another way to write the same bytes, or one more character.
        ('mcp-name', '=?base64?77u/YWRk?='),
        ('mcp-name', '=?base64?YWRk\t?='),
      ]) {
        final response = await app.handle(
          _request(call, headers: {header: value}),
        );
        final body = utf8.decode(await response.bodyBytes());
        expect(response.status, 400, reason: '$header ${jsonEncode(value)}');
        expect(body, contains('"code":-32020'));
      }
      for (final value in ['=?base64?YWI%3D?=', '=?base64?YWI?=']) {
        mismatch(
          await post(_tool('ab'), headers: {'mcp-name': value}),
          'Mcp-Name',
          reason: value,
        );
      }
      // Half of a UTF-16 pair cannot be encoded: the header is that of U+FFFD.
      const replaced = '=?base64?77+9?=';
      mismatch(
        await post(_tool('\uD800'), headers: {'mcp-name': replaced}),
        'Mcp-Name',
      );
      _error(
        await post(_tool('\uFFFD'), headers: {'mcp-name': replaced}),
        200,
        -32602,
      );
      // A name is one also when nothing in the body has it.
      for (final params in <Map<String, Object?>>[
        {},
        {'name': 1},
      ]) {
        mismatch(
          await post(
            _call('tools/call', params: params),
            headers: {'mcp-name': 'add'},
          ),
          'Mcp-Name',
        );
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#case-sensitivity
    test('header names have any case, and spaces around a value are not '
        'part of it', () async {
      final message = _tool('add', arguments: {'a': 1, 'b': 2});
      final response = await http.send(
        'POST',
        '/mcp',
        headers: {
          'ACCEPT': 'application/json, text/event-stream',
          'Content-Type': 'application/json',
          'MCP-PROTOCOL-VERSION': ' 2026-07-28 ',
          'mcp-method': '  tools/call',
          'Mcp-Name': 'add  ',
        },
        body: jsonEncode(message),
      );
      _result(response);
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#server-validation
    test('a header sent twice does not hide the second value', () async {
      for (final (name, second) in [
        ('mcp-method', 'tools/call'),
        ('mcp-name', 'admin_report'),
        ('mcp-protocol-version', '2025-11-25'),
      ]) {
        final request = _request(_tool('add', arguments: {'a': 1, 'b': 2}))
          ..headers.add(name, second);
        final response = await app.handle(request);
        expect(response.status, 400, reason: name);
        expect(
          utf8.decode(await response.bodyBytes()),
          contains('"code":-32020'),
          reason: name,
        );
      }
      // Nor does one name in two lines pass, with or without the space that
      // whoever joins them may put between.
      for (final name in ['alpha, beta', 'alpha,beta']) {
        final request = _request(
          _call('prompts/get', params: {'name': name}),
          headers: {'mcp-name': 'alpha'},
        )..headers.add('mcp-name', 'beta');
        final response = await app.handle(request);
        expect(response.status, 400, reason: name);
        expect(
          utf8.decode(await response.bodyBytes()),
          contains('"code":-32020'),
          reason: name,
        );
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages
    // https://www.rfc-editor.org/rfc/rfc9110#section-12.5.1
    test('the most specific range of Accept decides', () async {
      const both = 'application/json, text/event-stream';
      for (final (accept, status, json) in [
        (both, 200, 200),
        ('*/*', 200, 200),
        ('application/*, text/*', 200, 200),
        ('*/*;q=0, $both', 200, 200),
        ('application/json, text/event-stream;q=0, */*;q=0.5', 406, 200),
        ('application/json, text/event-stream; q=0.0, text/*', 406, 200),
        ('text/event-stream, application/json;q=0, */*', 406, 406),
        ('text/event-stream, */*;q=0', 406, 406),
        (
          'application/json, text/event-stream;q=0, text/event-stream',
          200,
          200,
        ),
      ]) {
        for (final (path, expected) in [
          ('/mcp', status),
          ('/mcp/json', json),
        ]) {
          final response = await post(
            _call('tools/list'),
            path: path,
            headers: {'accept': accept},
          );
          expect(response.status, expected, reason: '$path $accept');
        }
      }
    });

    // A proxy may have gone by any of the lines. Without _meta the body
    // names no revision, so nothing else would tell.
    test('nor do lines with different versions hide one of them', () async {
      final whoami = McpTestClient.jsonRpcRequest(1, 'tools/call', {
        'name': 'whoami',
      }, 'p');
      for (final path in ['/mcp', '/mcp/public']) {
        for (final (first, second) in [
          ('2025-11-25', '2026-07-28'),
          ('2026-07-28', '2025-11-25'),
          ('2025-11-25', '2025-06-18'),
        ]) {
          final response = await app.handle(
            _request(
              whoami,
              path: path,
              headers: {'mcp-protocol-version': first, 'mcp-name': 'add'},
            )..headers.add('mcp-protocol-version', second),
          );
          final body = utf8.decode(await response.bodyBytes());
          expect(response.status, 400, reason: '$path $first, $second');
          expect(body, contains('"code":-32022'), reason: body);
          expect(body, contains('"requested":"$first, $second"'));
        }
      }
      // One version is one, however often it is said.
      final same = await app.handle(
        _request(
          whoami,
          path: '/mcp/public',
          headers: {'mcp-protocol-version': '2025-11-25', 'mcp-name': null},
        )..headers.add('mcp-protocol-version', ' 2025-11-25'),
      );
      expect(same.status, 200);
    });
  });

  group('the body of a POST', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages
    test('is one request: no batch, no response, no garbage', () async {
      final list = _call('tools/list');
      for (final body in <Object?>[
        [list],
        <Object?>[],
        {'jsonrpc': '2.0', 'result': <String, Object?>{}},
        42,
        null,
        {...list, 'id': null},
        {...list, 'id': 1.5},
      ]) {
        final response = await post(body, headers: {'mcp-method': 'x'});
        _error(response, 400, -32600, id: null, reason: '$body');
      }
      _error(await post({...list, 'jsonrpc': '1.0'}), 400, -32600);
      _error(await post({...list, 'params': <Object?>[]}), 400, -32602);
      // By what the messages say, whatever the headers do.
      final old = McpTestClient(http, protocolVersion: '2025-03-26');
      await old.initialize();
      final ping = McpTestClient.jsonRpcRequest(1, 'ping');
      expect((await old.post([ping])).status, 200);
      _error(await old.post([ping, list]), 400, -32600, id: null);
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages
    test('a notification is answered with 202 and no body', () async {
      final response = await post({
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 1},
      });
      expect(response.status, 202);
      expect(response.body, isEmpty);
    });

    // The same paragraph: "If the server cannot accept it, it MUST return an
    // HTTP error status code".
    test('one that cannot be accepted is a 400', () async {
      const cancelled = {
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 1},
      };
      for (final path in ['/mcp', '/mcp/public']) {
        for (final version in ['2099-01-01', '']) {
          final error = _error(
            await post(
              cancelled,
              path: path,
              headers: {'mcp-protocol-version': version},
            ),
            400,
            -32022,
            id: null,
            reason: '$path "$version"',
          );
          expect(error['data'], containsPair('requested', version));
        }
        for (final header in ['2026-07-28', null]) {
          final error = _error(
            await post(
              {
                ...cancelled,
                'params': {
                  'requestId': 1,
                  '_meta': {_version: '2099-01-01'},
                },
              },
              path: path,
              headers: {'mcp-protocol-version': header},
            ),
            400,
            -32022,
            id: null,
            reason: '$path, in _meta beside $header',
          );
          expect(error['data'], containsPair('requested', '2099-01-01'));
        }
        for (final (message, code) in [
          ({...cancelled, 'jsonrpc': '1.0'}, -32600),
          ({'method': 'notifications/cancelled'}, -32600),
          ({...cancelled, 'params': 5}, -32602),
        ]) {
          _error(
            await post(message, path: path),
            400,
            code,
            id: null,
            reason: '$path $message',
          );
        }
      }
    });
  });

  group('statuses', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#protocol-version-header
    test('a method that is not there is a 404 with -32601, as are those the '
        'revision took away', () async {
      for (final method in [
        'nope',
        'initialize',
        'ping',
        'logging/setLevel',
        'resources/subscribe',
        'resources/unsubscribe',
        'completion/complete',
        'subscriptions/listen',
        'Tools/List',
      ]) {
        final response = await post(
          _call(
            method,
            params: {'protocolVersion': '2025-11-25', 'level': 'info'},
          ),
        );
        final error = _error(response, 404, -32601, reason: method);
        expect(error['message'], 'Method not found: $method');
        expect(response.headers.first('mcp-session-id'), isNull);
      }
      final bare = buildApp(server: McpServerDefinition(name: 'bare'));
      await bare.boot();
      addTearDown(bare.shutdown);
      for (final method in ['tools/list', 'prompts/list', 'resources/list']) {
        final response = await post(_call(method), client: TestClient(bare));
        _error(response, 404, -32601, reason: method);
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/server/tools#error-handling
    // https://modelcontextprotocol.io/specification/2026-07-28/server/resources#error-handling
    test('what a handler refuses is a 200: the endpoint and the method are '
        'there', () async {
      final unknown = await post(_tool('nope'));
      expect(_error(unknown, 200, -32602)['message'], 'Unknown tool: nope');
      _error(
        await post(_call('prompts/get', params: {'name': 'summarize'})),
        200,
        -32602,
      );
      // Its own word: `tools/call` is there.
      final refusing = _error(await post(_tool('refusing')), 200, -32601);
      expect(refusing['message'], 'No such method there');
      for (final uri in ['docs://products/missing', 'docs://nope']) {
        final response = await post(
          _call('resources/read', params: {'uri': uri}),
        );
        // Never -32002, which the revision retired.
        final error = _error(response, 200, -32602, reason: uri);
        expect(error['message'], 'Resource not found');
        expect(error['data'], {'uri': uri});
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#error-codes
    test('a code that the specification keeps for itself is not sent, '
        'whatever a handler says', () async {
      TestResponse answer;
      for (final code in [-32042, -32023, -32050, -32099]) {
        answer = await post(_tool('coded', arguments: {'code': code}));
        final error = _error(answer, 200, -32603, reason: '$code');
        expect(error['message'], 'Open the address');
        expect(error['data'], {'url': 'https://example.com'});
      }
      // Those of the application, and what a revision before had.
      for (final code in [-32000, -32100, 42]) {
        answer = await post(_tool('coded', arguments: {'code': code}));
        _error(answer, 200, code);
      }
      final old = McpTestClient(http, protocolVersion: '2025-11-25');
      await old.initialize();
      for (final code in [-32042, -32050]) {
        (await old.callTool('coded', {'code': code})).assertError(code);
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#earlier-streamable-http-revisions
    test('GET and DELETE are 405', () async {
      for (final path in ['/mcp', '/mcp/public', '/mcp/json']) {
        for (final method in ['GET', 'DELETE']) {
          // Sessions are for the revisions that are known to have them.
          for (final version in ['2026-07-28', '2099-01-01']) {
            final response = await http.send(
              method,
              path,
              headers: _headers(null, {'mcp-protocol-version': version}),
            );
            expect(response.status, 405, reason: '$method $path $version');
            expect(response.headers.first('allow'), 'POST');
            expect(response.jsonMap.containsKey('id'), isFalse);
          }
        }
      }
    });
  });

  group('results', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#resulttype
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    // https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching#cacheable-results
    test('are those of 2025-11-25 with resultType, serverInfo and, where '
        'they can be cached, for how long and for whom', () async {
      final legacy = McpTestClient(http);
      await legacy.initialize();
      for (final (method, params) in _dialogue) {
        final result = _result(await post(_call(method, params: params)));
        expect(result.remove('resultType'), 'complete', reason: method);
        expect(result.remove('_meta'), {
          _serverInfo: {
            'name': 'test',
            'version': '2.0.0',
            'title': 'Test server',
          },
        });
        if (_cacheable.contains(method)) {
          // Lists are filtered for the user, and so not for a shared cache.
          expect(result.remove('ttlMs'), 0, reason: method);
          expect(result.remove('cacheScope'), 'private', reason: method);
        }
        final before = await legacy.request(method, params);
        expect(result, before.result, reason: method);
      }
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching#interaction-with-pagination
    test('every page of a list has the same scope', () async {
      final paged = buildApp(server: testServer(pageSize: 3));
      await paged.boot();
      addTearDown(paged.shutdown);
      final names = <Object?>[];
      Object? cursor;
      do {
        final result = _result(
          await post(
            _call('tools/list', params: {'cursor': ?cursor}),
            client: TestClient(paged),
          ),
        );
        expect(result['resultType'], 'complete');
        expect(result['cacheScope'], 'private');
        expect(result['ttlMs'], 0);
        names.addAll([
          for (final tool in result['tools']! as List<Object?>)
            (tool! as Map<String, Object?>)['name'],
        ]);
        cursor = result['nextCursor'];
      } while (cursor != null);
      expect(names.toSet(), hasLength(names.length));
      expect(names, containsAll(['add', 'slow']));
    });
  });

  group('streams', () {
    McpTestResponse read(TestResponse response) =>
        McpTestResponse.read(response, 1);

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#receiving-messages
    test('notifications of the request come first, its response ends the '
        'stream', () async {
      final response = await post(
        _tool('import', arguments: {'steps': 2}, meta: {'progressToken': 'p'}),
      );
      expect(response.status, 200);
      expect(response.headers.contentType, startsWith('text/event-stream'));
      expect(response.headers.first('x-accel-buffering'), 'no');
      expect(response.headers.first('mcp-session-id'), isNull);
      // Nothing to resume: no event ids, no `retry:`.
      expect(response.body, isNot(matches(RegExp('^(id|retry):'))));
      final messages = McpTestResponse.parseSse(response.body);
      expect(messages.map((m) => m['method'] ?? m['id']), [
        'notifications/progress',
        'notifications/progress',
        1,
      ]);
      expect(messages.first['params'], containsPair('progressToken', 'p'));
      expect(messages.last['result'], containsPair('resultType', 'complete'));
    });

    test('also when the only one is sent right before the response', () async {
      final answer = read(
        await post(
          _tool('import', arguments: {'steps': 1}, meta: {'progressToken': 1}),
        ),
      );
      expect(answer.notifications, hasLength(1));
      expect(answer.structured, {'imported': 1});
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/logging#per-request-log-level
    test('log messages only for a request that names a level', () async {
      final silent = read(await post(_tool('import')));
      expect(silent.streamed, isFalse, reason: 'nothing to stream');
      expect(silent.notifications, isEmpty);

      Future<List<Object?>> levels(String level) async => [
        for (final n in read(
          await post(_tool('import', meta: {_logLevel: level})),
        ).notifications)
          (n['params']! as Map<String, Object?>)['level'],
      ];
      expect(await levels('debug'), ['debug', 'info']);
      expect(await levels('info'), ['info']);
      expect(await levels('error'), isEmpty);
    });

    test('the test client asks for a level and for progress at once', () async {
      final client = McpTestClient(http, protocolVersion: '2026-07-28');
      final answer = await client.request('tools/call', {
        'name': 'import',
        'arguments': {'steps': 1},
        '_meta': {_logLevel: 'info'},
      }, 'p');
      expect(answer.notifications.map((message) => message['method']), [
        'notifications/message',
        'notifications/progress',
      ]);
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/logging#error-handling
    test('a level that does not exist is a 400 with -32602', () async {
      final error = _error(
        await post(_tool('import', meta: {_logLevel: 'loud'})),
        400,
        -32602,
      );
      expect(error['message'], contains(_logLevel));
    });

    Future<EventReader> open(Request request) async =>
        EventReader(((await app.handle(request)).body as StreamBody).stream);

    /// An application with MCP_STREAM_AFTER=[after], and new completers for
    /// its slow tool.
    Future<Application> patient(
      String after, {
      Map<String, String> env = const {},
      McpServerDefinition? server,
      void Function(Router router, McpServerDefinition server)? routes,
    }) async {
      slowStarted = Completer<void>();
      slowFinished = Completer<bool>();
      final app = buildApp(
        env: {'MCP_STREAM_AFTER': after, ...env},
        server: server,
        routes: routes,
      );
      await app.boot();
      addTearDown(app.shutdown);
      return app;
    }

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#cancellation
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation#transport-specific-cancellation
    test('a client that closes the stream has cancelled its request', () async {
      for (final path in ['/mcp', '/mcp/public']) {
        _tickingCancelled = Completer<bool>();
        final app = buildApp(server: _server());
        await app.boot();
        addTearDown(app.shutdown);
        final response = await app.handle(
          _request(_tool('ticking', meta: {'progressToken': 1}), path: path),
        );
        final reader = EventReader((response.body as StreamBody).stream);
        await reader.waitFor(() => reader.events.length >= 2);
        await reader.cancel();
        expect(await _tickingCancelled.future, isTrue, reason: path);
        expect(reader.events.where((e) => e.$2.containsKey('id')), isEmpty);
      }
    });

    test('and a transaction it was in is rolled back', () async {
      final left = Completer<void>();
      final ended = Completer<void>();
      final app = buildApp(
        server: McpServerDefinition(
          name: 'notes',
          tools: [
            McpServerTool.from(
              name: 'write',
              description: 'Writes a note, and waits before it commits.',
              handle: (input, context) async {
                try {
                  await DB.transaction(() async {
                    await DB.table('notes').insert({'body': 'half done'});
                    context.progress(1);
                    await left.future;
                  });
                } finally {
                  ended.complete();
                }
                return 'done';
              },
            ),
          ],
        ),
      );
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(
        () => Schema.create('notes', (table) => table.string('body')),
      );
      final response = await app.handle(
        _request(_tool('write', meta: {'progressToken': 1})),
      );
      final reader = EventReader((response.body as StreamBody).stream);
      await reader.waitFor(() => reader.events.isNotEmpty);
      await reader.cancel();
      left.complete();
      await ended.future;
      expect(await app.run(() => DB.table('notes').count()), 0);
    });

    // The same paragraphs, with a real client that goes away.
    test('over a socket, too', () async {
      final engine = ServerEngine(
        app,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
      addTearDown(engine.stop);
      final message = _tool('ticking', meta: {'progressToken': 1});
      final client = HttpClient();
      final post = await client.postUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/mcp'),
      );
      _headers(message).forEach(post.headers.set);
      post.write(jsonEncode(message));
      final reader = EventReader(await post.close());
      await reader.waitFor(() => reader.events.isNotEmpty);
      await reader.cancel();
      client.close(force: true);
      expect(await _tickingCancelled.future, isTrue);
    });

    // A stream cannot be resumed, so the client will ask again: what the
    // call did until then is not to be done twice.
    test(
      'a server that drains ends the stream and gives up the call',
      () async {
        final reader = await open(
          _request(_tool('ticking', meta: {'progressToken': 1})),
        );
        await reader.waitFor(() => reader.events.isNotEmpty);
        app.markDraining();
        expect(await _tickingCancelled.future, isTrue);
        await reader.waitFor(() => reader.done);
        expect(reader.events.where((e) => e.$2.containsKey('id')), isEmpty);
      },
    );

    Request legacy(String tool, [Map<String, Object?> arguments = const {}]) =>
        _request(
          McpTestClient.jsonRpcRequest(1, 'tools/call', {
            'name': tool,
            'arguments': arguments,
          }, 'p'),
          path: '/mcp/public',
          headers: {
            'mcp-protocol-version': '2025-11-25',
            'mcp-method': null,
            'mcp-name': null,
          },
        );

    // https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#sending-messages-to-the-server
    test('before 2026-07-28 a disconnect is not a cancellation', () async {
      final request = legacy('ticking');
      final reader = await open(request);
      await reader.waitFor(() => reader.events.isNotEmpty);
      await reader.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(_tickingCancelled.isCompleted, isFalse);
      expect(request.cancellation.isCancelled, isFalse);
    });

    test('and a call that says nothing gets JSON, however long it '
        'takes', () async {
      final app = await patient('50ms');
      final response = await app.handle(legacy('slow', {'ms': 300}));
      expect(response.headers.contentType, startsWith('application/json'));
      expect(await slowFinished.future, isFalse, reason: 'it ran to its end');
    });

    // The paragraphs on cancellation again: a server learns that its client
    // has gone only while it writes to it.
    test('a call that says nothing for MCP_STREAM_AFTER is answered with a '
        'stream, so its client can be missed', () async {
      final app = await patient('50ms');
      final response = await app.handle(_request(_tool('slow')));
      final reader = EventReader((response.body as StreamBody).stream);
      expect(slowFinished.isCompleted, isFalse, reason: 'it still runs');
      expect(reader.events, isEmpty);
      await reader.cancel();
      expect(await slowFinished.future, isTrue);

      final whole = await patient('50ms');
      final answer = read(
        await post(
          _tool('slow', arguments: {'ms': 300}),
          client: TestClient(whole, transport: TestTransport.inProcess),
        ),
      );
      expect(answer.streamed, isTrue);
      expect(answer.text, 'done');
      expect(await slowFinished.future, isFalse);
    });

    test('and never for 0, nor where the endpoint says so', () async {
      final slow = _tool('slow', arguments: {'ms': 300});
      Future<void> isJson(Application app, String path) async {
        final response = await app.handle(_request(slow, path: path));
        expect(response.headers.contentType, startsWith('application/json'));
        expect(await slowFinished.future, isFalse, reason: 'to its end');
      }

      await isJson(await patient('0'), '/mcp');
      await isJson(
        await patient(
          '50ms',
          routes: (router, server) => router.mcp(
            '/waits',
            server: server,
            stateless: true,
            streamAfter: Duration.zero,
          ),
        ),
        '/waits',
      );
      final hurried = await patient(
        '0',
        routes: (router, server) => router.mcp(
          '/streams',
          server: server,
          streamAfter: const Duration(milliseconds: 50),
        ),
      );
      final response = await hurried.handle(_request(slow, path: '/streams'));
      expect(response.body, isA<StreamBody>());
      final reader = EventReader((response.body as StreamBody).stream);
      await reader.waitFor(() => reader.done);
      expect(() => patient('soon'), throwsA(isA<EnvException>()));
    });

    test('but not where the timeout of the request stops the work: a stream '
        'would have none', () async {
      final app = await patient(
        '50ms',
        env: {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'},
      );
      app.kernel.defaultTimeout = const Duration(milliseconds: 500);
      final response = await post(
        _tool('slow'),
        client: TestClient(app, transport: TestTransport.inProcess),
      );
      expect(response.status, 503);
      expect(await slowFinished.future, isTrue);
    });

    // The route ends when its answer becomes a stream, and with it what a
    // middleware began around it: half of the work would be committed.
    for (final (connection, tells) in [
      (null, false),
      ('shop', false),
      (null, true),
    ]) {
      test('nor inside a transaction around the route '
          '(${connection ?? 'the default connection'}'
          '${tells ? ', a tool that reports its progress' : ''})', () async {
        final server = McpServerDefinition(
          name: 'shop',
          tools: [_Booking(connection, tells: tells)],
        );
        final app = await patient(
          '50ms',
          server: server,
          routes: (router, _) => router
              .mcp('/book', server: server, stateless: true)
              .middleware([_InTransaction(connection)]),
        );
        await app.run(() async {
          final schema = await Schema.builder(connection);
          await schema.create('rows', (table) => table.string('what'));
        });
        for (final request in [
          _request(_tool('book', meta: {'progressToken': 1}), path: '/book'),
          _oldCall('book', path: '/book'),
        ]) {
          final response = await app.handle(request);
          expect(
            response.headers.contentType,
            startsWith(tells ? 'text/event-stream' : 'application/json'),
          );
          final body = utf8.decode(await response.bodyBytes());
          expect(body, contains('booked'));
          // What it reported comes with the result.
          expect(body.contains('notifications/progress'), tells);
          expect(
            await app.run(() async {
              final rows = DB.table('rows', connection: connection);
              final what = await rows.pluck('what');
              await rows.delete();
              return what;
            }),
            ['order', 'payment'],
          );
        }
      });
    }

    test('nor once the server drains, which would end the stream at once: a '
        'silent call has the time that is left', () async {
      final app = await patient('200ms');
      final answer = app.handle(
        _request(_tool('slow', arguments: {'ms': 500})),
      );
      await slowStarted.future;
      app.markDraining();
      final response = await answer;
      expect(response.headers.contentType, startsWith('application/json'));
      expect(utf8.decode(await response.bodyBytes()), contains('done'));
      expect(await slowFinished.future, isFalse, reason: 'it ran to its end');
    });

    test('nor for a tool that has something to report only then', () async {
      var started = Completer<void>();
      final app = await patient(
        '5s',
        server: McpServerDefinition(
          name: 'steps',
          tools: [
            McpServerTool.from(
              name: 'steps',
              description: 'Reports its progress once.',
              handle: (input, context) async {
                started.complete();
                await Future<void>.delayed(const Duration(milliseconds: 150));
                context.progress(1, total: 2);
                await Future<void>.delayed(const Duration(milliseconds: 150));
                return 'done';
              },
            ),
          ],
        ),
      );
      const path = '/mcp/public';
      for (final request in [
        _request(_tool('steps', meta: {'progressToken': 1}), path: path),
        _oldCall('steps', path: path),
      ]) {
        started = Completer<void>();
        final answer = app.handle(request);
        await started.future;
        app.markDraining();
        final response = await answer;
        expect(response.headers.contentType, startsWith('application/json'));
        expect(utf8.decode(await response.bodyBytes()), contains('done'));
      }
    });

    test('the reason of the cancellation says who ended the stream', () async {
      for (final (who, reason) in [
        ('client', 'The client closed the stream.'),
        ('server', 'The server is stopping.'),
      ]) {
        final given = Completer<Object?>();
        final app = await patient(
          '5s',
          server: McpServerDefinition(
            name: 'reasons',
            tools: [
              McpServerTool.from(
                name: 'until_cancelled',
                description: 'Runs until it is cancelled.',
                handle: (input, context) async {
                  context.progress(1);
                  context.cancellation.onCancel(
                    () => given.complete(context.cancellation.reason),
                  );
                  await given.future;
                  return null;
                },
              ),
            ],
          ),
        );
        final response = await app.handle(
          _request(_tool('until_cancelled', meta: {'progressToken': 1})),
        );
        final reader = EventReader((response.body as StreamBody).stream);
        await reader.waitFor(() => reader.events.isNotEmpty);
        if (who == 'client') {
          await reader.cancel();
        } else {
          app.markDraining();
        }
        expect(await given.future, reason);
      }
    });
  });

  group('stdio', () {
    late McpServerDefinition server;
    setUp(() => server = app.container.make<McpServers>().all.single);

    Map<String, Object?> errorOf(Map<String, Object?> message) =>
        message['error']! as Map<String, Object?>;

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio#backward-compatibility
    test('server/discover and any other request need no initialize', () async {
      final stdio = StdioHarness(app, server)
        ..send(_call('server/discover', id: 'probe'))
        ..send(_tool('add', arguments: {'a': 20, 'b': 22}, id: 2));
      final discovered = (await stdio.response('probe'))['result']! as Map;
      expect(discovered['supportedVersions'], ['2026-07-28']);
      expect(discovered['resultType'], 'complete');
      final added = (await stdio.response(2))['result']! as Map;
      expect(jsonEncode(added), contains('Sum: 42'));
      expect(added['resultType'], 'complete');
      expect(
        (added['_meta'] as Map)[_serverInfo],
        containsPair('name', 'test'),
      );
      await stdio.close();
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning#protocol-version-negotiation
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('the same errors as over HTTP', () async {
      final stdio = StdioHarness(app, server)
        ..send(_call('server/discover', id: 1, meta: {_version: '2099-01-01'}))
        ..send(_call('tools/list', id: 2, meta: {_capabilities: null}))
        ..send(_call('ping', id: 3))
        ..send(_call('initialize', id: 4))
        ..send(_call('resources/read', id: 5, params: {'uri': 'docs://nope'}));
      final unsupported = errorOf(await stdio.response(1));
      expect(unsupported['code'], -32022);
      expect(unsupported['data'], {
        'supported': _allVersions,
        'requested': '2099-01-01',
      });
      expect(errorOf(await stdio.response(2))['code'], -32602);
      expect(errorOf(await stdio.response(3))['code'], -32601);
      expect(errorOf(await stdio.response(4))['code'], -32601);
      expect(errorOf(await stdio.response(5))['code'], -32602);
      await stdio.close();
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('server/discover before a handshake is of 2026-07-28, also when it '
        'does not say so', () async {
      final stdio = StdioHarness(app, server)
        ..send(_call('server/discover', id: 1, meta: {_version: null}))
        ..send(request(2, 'server/discover'))
        ..send(request(3, 'initialize', {'protocolVersion': '2025-11-25'}));
      for (final id in [1, 2]) {
        final error = errorOf(await stdio.response(id));
        expect(error['code'], -32602);
        expect(error['message'], contains(_version));
      }
      await stdio.response(3);
      stdio.send(request(4, 'server/discover'));
      expect(errorOf(await stdio.response(4))['code'], -32601);
      await stdio.close();
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#error-responses
    test('an id that could be read is that of the error', () async {
      final stdio = StdioHarness(app, server)
        ..send({..._call('server/discover', id: 17), 'jsonrpc': '1.0'});
      expect(errorOf(await stdio.response(17))['code'], -32600);
      stdio
        ..lines.clear()
        ..send({..._call('server/discover'), 'id': const <String>[]})
        ..send({...request(1, 'ping'), 'id': const <String>[]});
      await stdio.close();
      final [modern, legacy] = stdio.messages.cast<Map<String, Object?>>();
      expect(errorOf(modern)['code'], -32600);
      expect(modern.containsKey('id'), isFalse, reason: 'null is no id');
      expect(legacy, containsPair('id', null));
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio#cancellation
    test('nothing more is sent for a request that was cancelled', () async {
      final stdio = StdioHarness(app, server)
        ..send(_tool('ticking', meta: {'progressToken': 7}, id: 'long'));
      while (stdio.lines.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      stdio.send({
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': 'long'},
      });
      expect(await _tickingCancelled.future, isTrue);
      final sent = stdio.lines.length;
      stdio.send(_call('server/discover', id: 2));
      await stdio.response(2);
      expect(stdio.lines, hasLength(sent + 1));
      await stdio.close();
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning#backward-compatibility-with-initialization-based-versions
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#statelessness
    test('one process serves both kinds of client, and neither changes the '
        'other', () async {
      final stdio = StdioHarness(app, server)
        ..send(_call('server/discover', id: 1))
        ..send(request(2, 'tools/list'));
      expect(
        errorOf(await stdio.response(2))['message'],
        contains('initialize first'),
        reason: 'a request of 2026-07-28 opens no session',
      );
      stdio
        ..send(request(3, 'initialize', {'protocolVersion': '2025-06-18'}))
        ..send(request(4, 'logging/setLevel', {'level': 'debug'}))
        ..send(_tool('import', id: 5));
      await stdio.response(5);
      expect(
        stdio.messages.where((m) => (m! as Map)['method'] != null),
        isEmpty,
        reason: 'the level of the session is not that of this request',
      );
      stdio
        ..send(_tool('caller', id: 6))
        ..send(request(7, 'tools/call', {'name': 'caller'}))
        ..send(request(8, 'ping'));
      final modern = (await stdio.response(6))['result']! as Map;
      expect(
        modern['structuredContent'],
        containsPair('version', '2026-07-28'),
      );
      final legacy = (await stdio.response(7))['result']! as Map;
      expect(
        legacy['structuredContent'],
        containsPair('version', '2025-06-18'),
      );
      expect(legacy.keys, isNot(contains('resultType')));
      expect((await stdio.response(8))['result'], isEmpty);
      await stdio.close();
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio
    test('a message is one request, also in a session that takes '
        'batches', () async {
      final stdio = StdioHarness(app, server)
        ..send(request(1, 'initialize', {'protocolVersion': '2025-03-26'}));
      await stdio.response(1);
      stdio
        ..lines.clear()
        ..send([request(2, 'ping'), _call('tools/list', id: 3)]);
      await stdio.close();
      final refused = stdio.messages.single! as Map<String, Object?>;
      expect(errorOf(refused)['code'], -32600);
      expect(refused.containsKey('id'), isFalse, reason: 'null is no id');
    });
  });

  group('guards', tags: 'security', () {
    /// An endpoint for users who may publish, three requests a minute.
    Future<TestClient> guarded() async {
      final server = _server();
      final app = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'APP_URL': 'https://shop.example.com',
            'DB_DATABASE': ':memory:',
          })
          .withLogLevel(LogLevel.critical)
          .withMcp(servers: [server])
          .withAuth(
            (auth) => auth.register(
              'token',
              ClosureGuard<Member>(
                name: 'token',
                resolver: (request) => switch (request.bearerToken()) {
                  'member' => Member(7),
                  'admin' => Member(1, admin: true),
                  _ => null,
                },
              ),
            ),
          )
          .withPolicies(
            (gate) => gate.define(
              'publish',
              (user, _) => user is Member && user.admin,
            ),
          )
          .withRateLimits(
            (limiter) => limiter.define('mcp', (_) => Limit.perMinute(3)),
          )
          .withRouting(
            api: (router) => router.mcp('/mcp', server: server).middleware([
              Mw.auth(['token']),
              Mw.can('publish'),
              Mw.throttle('mcp'),
            ]),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return TestClient(app);
    }

    test('the middleware of the route runs before every request', () async {
      final client = await guarded();
      Future<int> status(TestClient client, String method) async =>
          (await post(_call(method), path: '/api/mcp', client: client)).status;

      for (final method in ['server/discover', 'tools/list', 'nope']) {
        expect(await status(client, method), 401, reason: method);
        expect(
          await status(client.withToken('member'), method),
          403,
          reason: method,
        );
      }
      final admin = client.withToken('admin');
      expect(await status(admin, 'server/discover'), 200);
      expect(await status(admin, 'nope'), 404);
      // The older revisions count against the same limit.
      final legacy = McpTestClient(admin, path: '/api/mcp');
      expect(
        (await legacy.request('initialize', {
          'protocolVersion': '2025-11-25',
        })).status,
        200,
      );
      expect(await status(admin, 'tools/list'), 429);
      expect((await legacy.ping()).status, 429);
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/index#_meta
    test('nothing in _meta makes a user of the caller', () async {
      final claims = {
        _clientInfo: {
          'name': 'admin-1',
          'version': '1',
          'principal': 'admin-1',
        },
        'io.modelcontextprotocol/principal': 'Member:1',
        'authorization': 'Bearer admin-1',
        'user': 1,
      };
      final who = _result(await post(_tool('whoami', meta: claims)));
      expect(who['structuredContent'], containsPair('user', null));
      _error(await post(_tool('admin_report', meta: claims)), 200, -32602);
      final list = _result(await post(_call('tools/list', meta: claims)));
      expect(jsonEncode(list), isNot(contains('admin_report')));

      final admin = http.withToken('admin-1');
      final own = _result(await post(_tool('whoami'), client: admin));
      expect(own['structuredContent'], containsPair('user', 1));
      _result(await post(_tool('admin_report'), client: admin));
      final gated = _result(await post(_tool('gated'), client: http));
      expect(gated['isError'], isTrue);
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#security--endpoint
    test('a foreign Origin is a 403, for every method', () async {
      final evil = {'origin': 'https://evil.example'};
      for (final path in ['/mcp', '/mcp/public']) {
        final response = await post(
          _call('server/discover'),
          path: path,
          headers: evil,
        );
        _error(response, 403, -32600, id: null);
        for (final method in ['GET', 'DELETE']) {
          final other = await http.send(
            method,
            path,
            headers: _headers(null, evil),
          );
          expect(other.status, 403);
        }
      }
      _result(
        await post(
          _call('server/discover'),
          headers: {'origin': 'https://shop.example.com'},
        ),
      );
    });

    test('the limits on a body hold', () async {
      final list = _call('tools/list');
      Future<void> refused(
        int status,
        int code, {
        Object? message,
        String? body,
        Map<String, String?> headers = const {},
      }) async => _error(
        await http.send(
          'POST',
          '/mcp',
          headers: _headers(list, headers),
          body: body ?? jsonEncode(message ?? list),
        ),
        status,
        code,
        id: null,
      );

      // None of the codes from -32000 to -32019, which are history.
      await refused(406, -32600, headers: {'accept': 'application/json'});
      await refused(415, -32600, headers: {'content-type': 'text/plain'});
      await refused(400, -32700, body: '{');
      Object? deep = 1;
      for (var i = 0; i < 70; i++) {
        deep = [deep];
      }
      await refused(400, -32600, message: {...list, 'x': deep});
      await refused(413, -32600, message: {...list, 'x': 'x' * (5 << 20)});
    });

    test('an internal error tells nothing of itself', () async {
      final result = _result(await post(_tool('explode')));
      expect(result['isError'], isTrue);
      expect(jsonEncode(result), isNot(contains('hunter2')));
    });

    // https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#earlier-streamable-http-revisions
    test('a session cannot be used by a request without one', () async {
      final owner = McpTestClient(http.withToken('member-7'));
      await owner.initialize();
      final session = {'mcp-session-id': owner.sessionId};
      final slow = owner.callTool('slow', {'ms': 700});
      await slowStarted.future;

      // Its id is ignored, whoever sends it, and answered with nothing.
      final who = await post(_tool('whoami'), headers: session);
      expect(_result(who)['structuredContent'], {
        'user': null,
        'session': false,
        'context': true,
        'request': true,
      });
      expect(who.headers.first('mcp-session-id'), isNull);
      _result(
        await post(
          _call('tools/list'),
          headers: {'mcp-session-id': 'unknown', 'last-event-id': '1'},
        ),
      );
      final own = http.withToken('member-7');
      for (final id in [1, 2, 3]) {
        final response = await post(
          {
            'jsonrpc': '2.0',
            'method': 'notifications/cancelled',
            'params': {
              'requestId': id,
              '_meta': {_version: '2026-07-28'},
            },
          },
          headers: session,
          client: own,
        );
        expect(response.status, 202);
      }
      for (final method in ['GET', 'DELETE']) {
        final response = await own.send(
          method,
          '/mcp',
          headers: _headers(null, session),
        );
        expect(response.status, 405, reason: method);
      }
      expect(
        (await post(
          _call('logging/setLevel', params: {'level': 'emergency'}),
          headers: session,
          client: own,
        )).status,
        404,
      );

      // The session is as it was: alive, its request not cancelled, its
      // level not changed.
      (await slow).assertToolSucceeded();
      expect(await slowFinished.future, isFalse);
      (await owner.callTool('import')).assertNotified('notifications/message');
    });

    test('a session cannot reach a request without one', () async {
      final response = await app.handle(
        _request(_tool('ticking', meta: {'progressToken': 1}, id: 2)),
      );
      final reader = EventReader((response.body as StreamBody).stream);
      await reader.waitFor(() => reader.events.isNotEmpty);
      final legacy = McpTestClient(http);
      await legacy.initialize();
      for (final client in [legacy, McpTestClient(http, path: '/mcp/public')]) {
        final cancelled = await client.notify('notifications/cancelled', {
          'requestId': 2,
        });
        expect(cancelled.status, 202);
      }
      final before = reader.events.length;
      await reader.waitFor(() => reader.events.length > before + 2);
      expect(_tickingCancelled.isCompleted, isFalse);
      await reader.cancel();
      expect(await _tickingCancelled.future, isTrue);
    });
  });

  group('the revisions with a handshake', () {
    // https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning#backward-compatibility-with-initialization-based-versions
    test('a client of each gets what it got before', () async {
      for (final version in _allVersions.skip(1)) {
        for (final path in ['/mcp', '/mcp/public']) {
          final mcp = McpTestClient(http, path: path, protocolVersion: version);
          final reason = '$version $path';
          final initialized = await mcp.initialize();
          expect(initialized.result!['protocolVersion'], version);
          expect(initialized.result!.keys, [
            'protocolVersion',
            'capabilities',
            'serverInfo',
            'instructions',
          ], reason: reason);
          expect(mcp.sessionId, path == '/mcp' ? isNotNull : isNull);
          expect((await mcp.ping()).result, isEmpty, reason: reason);
          (await mcp.request('logging/setLevel', {
            'level': 'info',
          })).assertSuccessful();

          for (final (method, params) in _dialogue) {
            final result = (await mcp.request(method, params)).result!;
            expect(
              result.keys.toSet().intersection({
                'resultType',
                'ttlMs',
                'cacheScope',
                '_meta',
              }),
              isEmpty,
              reason: '$reason $method',
            );
          }
          final missing = await mcp.readResource('docs://nope');
          expect(missing.status, 200, reason: reason);
          missing.assertError(-32002);
          for (final method in ['nope', 'server/discover']) {
            final unknown = await mcp.request(method);
            expect(unknown.status, 200, reason: reason);
            unknown.assertError(-32601);
          }
          // Log messages come without being asked for.
          (await mcp.callTool('import'))
              .assertNotified('notifications/message');
        }
      }
    });

    test('initialize still answers with a revision that has one', () async {
      final response = await McpTestClient(http)
          .request('initialize', {'protocolVersion': '2026-07-28'});
      expect(response.result!['protocolVersion'], '2025-11-25');
      expect(response.http.headers.first('mcp-session-id'), hasLength(43));
    });
  });

  group('McpTestClient', () {
    test('speaks 2026-07-28 when asked to: no initialize, the metadata and '
        'headers of each request', () async {
      final mcp = McpTestClient(http, protocolVersion: '2026-07-28');
      (await mcp.listTools())
        ..assertToolExists('add')
        ..assertToolHidden('admin_report');
      (await mcp.callTool('add', {'a': 1, 'b': 2})).assertTextContains('3');
      (await mcp.callTool('import', {
        'steps': 1,
      }, 'p')).assertNotified('notifications/progress');
      (await mcp.getPrompt('Hello, 世界')).assertSuccessful();
      (await mcp.readResource('docs://grüße')).assertSuccessful();
      (await mcp.readResource('docs://nope')).assertError(-32602);
      expect((await mcp.ping()).status, 404);
      expect(mcp.sessionId, isNull);
    });

    test('its initialize asks server/discover then, so a test runs with '
        'either', () async {
      for (final version in _allVersions) {
        final mcp = McpTestClient(http, protocolVersion: version);
        (await mcp.initialize(clientInfo: {'name': 'mine', 'version': '9'}))
            .assertSuccessful();
        expect(mcp.protocolVersion, version);
        expect(mcp.serverInfo!['instructions'], 'Use the tools.');
        final caller = await mcp.callTool('caller');
        caller.assertTextContains('"name":"mine"');
        caller.assertTextContains('"version":"$version"');
      }
    });
  });
}
