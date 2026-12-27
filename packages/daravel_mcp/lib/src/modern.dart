/// What MCP 2026-07-28 asks beside the revisions before it: the
/// specification calls it "modern", as there is no `initialize` and no
/// session. Every request says in its `_meta` what the handshake said, over
/// HTTP mirrored in headers, and is answered on its own.
/// https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning
library;

import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'protocol.dart';

/// The modern revisions the server speaks, newest first.
const List<String> modernProtocolVersions = ['2026-07-28'];

/// Every revision the server speaks, newest first.
const List<String> supportedProtocolVersions = [
  ...modernProtocolVersions,
  ...mcpServerProtocolVersions,
];

/// The `_meta` fields of a modern request, and [metaServerInfo] of a result.
const String metaProtocolVersion = 'io.modelcontextprotocol/protocolVersion';
const String metaClientInfo = 'io.modelcontextprotocol/clientInfo';
const String metaClientCapabilities =
    'io.modelcontextprotocol/clientCapabilities';
const String metaLogLevel = 'io.modelcontextprotocol/logLevel';
const String metaServerInfo = 'io.modelcontextprotocol/serverInfo';

/// A header is missing or not what the body says.
const int headerMismatch = -32020;

/// The revision asked for is none of [supportedProtocolVersions].
const int unsupportedProtocolVersion = -32022;

/// The methods whose results tell how long they may be cached.
const Set<String> cacheableMethods = {
  'server/discover',
  'tools/list',
  'prompts/list',
  'resources/list',
  'resources/templates/list',
  'resources/read',
};

/// Whether [payload] (a message or a batch), sent with the
/// `MCP-Protocol-Version` [header] when there is one, follows the modern
/// rules: it names a revision that has no `initialize`, or one unknown here.
bool isModern(Object? payload, {String? header}) =>
    (header != null && !mcpServerProtocolVersions.contains(header)) ||
    switch (payload) {
      final List<Object?> batch => batch.any(isModern),
      {'params': {'_meta': {metaProtocolVersion: final version}}} =>
        !mcpServerProtocolVersions.contains(version),
      _ => false,
    };

/// What a modern request says of its client. It is for display and for what
/// the answer may hold: who calls is what the middleware found out.
typedef RequestMeta = ({
  String protocolVersion,
  Map<String, Object?> clientInfo,
  Map<String, Object?> clientCapabilities,
  McpLogLevel? logLevel,
});

/// The [RequestMeta] in [params]; throws the error to answer when it does
/// not hold what a request must say.
RequestMeta requestMetaOf(Map<String, Object?> params) {
  final meta = switch (params['_meta']) {
    final Map<String, Object?> meta => meta,
    _ => const <String, Object?>{},
  };
  final version = meta[metaProtocolVersion];
  if (version is! String) {
    throw const McpError.invalidParams(
      '_meta needs $metaProtocolVersion, a string.',
    );
  }
  if (!modernProtocolVersions.contains(version)) {
    throw unsupportedVersion(version);
  }
  final capabilities = meta[metaClientCapabilities];
  if (capabilities is! Map<String, Object?>) {
    throw const McpError.invalidParams(
      '_meta needs $metaClientCapabilities, an object.',
    );
  }
  final level = meta[metaLogLevel];
  final logLevel = McpLogLevel.tryParse(level);
  if (level != null && logLevel == null) {
    throw const McpError.invalidParams('$metaLogLevel is not a log level.');
  }
  return (
    protocolVersion: version,
    clientInfo: switch (meta[metaClientInfo]) {
      final Map<String, Object?> info => info,
      _ => const <String, Object?>{},
    },
    clientCapabilities: capabilities,
    logLevel: logLevel,
  );
}

/// The refusal of the revision [requested].
McpError unsupportedVersion(String requested) => McpError(
  unsupportedProtocolVersion,
  'Unsupported protocol version',
  data: <String, Object?>{
    'supported': supportedProtocolVersions,
    'requested': requested,
  },
);

/// The answer that a modern request failed with [error]. Its [id] is left
/// out when it could not be read.
Map<String, Object?> modernError(Object? id, McpError error) =>
    <String, Object?>{'jsonrpc': '2.0', 'id': ?id, 'error': error.toJson()};

/// Holds [payload], the body of a modern POST, against its [headers]; throws
/// the error to refuse it with (a 400). A proxy may have judged the request
/// by its headers alone, so they must say what the body says.
void checkModernRequest(Object? payload, Headers headers) {
  if (payload is! Map<String, Object?>) {
    throw const McpError(
      McpErrorCode.invalidRequest,
      'The body must be one JSON-RPC message; there are no batches.',
    );
  }
  final method = payload['method'];
  if (payload['jsonrpc'] != '2.0' ||
      method is! String ||
      requestIdOf(payload) == null) {
    throw const McpError(McpErrorCode.invalidRequest, 'Invalid Request');
  }
  final params = payload['params'] ?? const <String, Object?>{};
  if (params is! Map<String, Object?>) {
    throw const McpError.invalidParams('params must be an object.');
  }

  final version = switch (params['_meta']) {
    {metaProtocolVersion: final String version} => version,
    _ => null,
  };
  final sent = headers.first('mcp-protocol-version')?.trim();
  if (version != null) {
    _expect(headers, 'MCP-Protocol-Version', version);
  } else if (sent != null && !supportedProtocolVersions.contains(sent)) {
    throw unsupportedVersion(sent);
  }
  requestMetaOf(params);
  _expect(headers, 'Mcp-Method', method);
  final name = switch (method) {
    'tools/call' || 'prompts/get' => params['name'],
    'resources/read' => params['uri'],
    _ => null,
  };
  if (name is String) {
    _expect(headers, 'Mcp-Name', name, encoded: true);
  }
}

/// The id of the request [message]; null when it is none a request may have.
Object? requestIdOf(Object? message) => switch (message) {
  {'id': final Object id} when id is String || id is int => id,
  _ => null,
};

/// Throws unless the header [name] is there, once, with the value [body];
/// one that may be [encoded] is decoded first.
void _expect(
  Headers headers,
  String name,
  String body, {
  bool encoded = false,
}) {
  final values = headers.all(name);
  if (values.isEmpty) {
    throw McpError(headerMismatch, 'Header mismatch: $name is missing');
  }
  // Two lines of one header are one value, as HTTP reads them.
  final value = values.join(', ').trim();
  if ((encoded ? _decodeValue(value) : value) != body) {
    throw McpError(
      headerMismatch,
      "Header mismatch: $name header value '$value' does not match body "
      "value '$body'",
    );
  }
}

const String _encodedStart = '=?base64?';
const String _encodedEnd = '?=';

/// What the header [value] stands for: itself when it is plain ASCII, or
/// the text in `=?base64?…?=`. Null when it is neither.
String? _decodeValue(String value) {
  if (value.length >= _encodedStart.length + _encodedEnd.length &&
      value.startsWith(_encodedStart) &&
      value.endsWith(_encodedEnd)) {
    try {
      return utf8.decode(
        base64.decode(
          value.substring(
            _encodedStart.length,
            value.length - _encodedEnd.length,
          ),
        ),
      );
    } on FormatException {
      return null;
    }
  }
  return _isPlain(value) ? value : null;
}

/// [text] as a header value, encoded when it has to be.
String encodeHeaderValue(String text) =>
    _isPlain(text) && text == text.trim() && !text.startsWith(_encodedStart)
    ? text
    : '$_encodedStart${base64.encode(utf8.encode(text))}$_encodedEnd';

bool _isPlain(String text) => text.codeUnits.every(
  (unit) => unit == 0x09 || (unit >= 0x20 && unit <= 0x7E),
);
