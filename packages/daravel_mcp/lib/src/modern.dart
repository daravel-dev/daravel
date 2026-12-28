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

/// The client did not say that it has what the request needs. A handler
/// answers with it, as only it knows.
const int missingClientCapability = -32021;

/// The revision asked for is none of [supportedProtocolVersions].
const int unsupportedProtocolVersion = -32022;

/// The answers of a server that does not have the method, a 404 over HTTP;
/// also the error that becomes one. A handler that answers with the same
/// code is there.
final Expando<bool> methodMissing = Expando('method missing');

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
  final version = switch (payload) {
    {'params': {'_meta': {metaProtocolVersion: final String version}}} =>
      version,
    _ => null,
  };
  // First, as it decides what the body has to be.
  final sent = sentVersion(headers);
  if (version == null &&
      sent != null &&
      !supportedProtocolVersions.contains(sent)) {
    throw unsupportedVersion(sent);
  }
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

  if (version != null) {
    _expect(headers, 'MCP-Protocol-Version', version);
  }
  requestMetaOf(params);
  _expect(headers, 'Mcp-Method', method);
  final field = switch (method) {
    'tools/call' || 'prompts/get' => 'name',
    'resources/read' => 'uri',
    _ => null,
  };
  if (field == null) {
    return;
  }
  if (params[field] case final String name) {
    _expect(headers, 'Mcp-Name', name, encoded: true);
  } else {
    throw McpError(
      headerMismatch,
      headers.all('mcp-name').isEmpty
          ? 'Header mismatch: Mcp-Name is missing'
          : 'Header mismatch: Mcp-Name is there, but no $field in the body',
    );
  }
}

/// Holds [payload], a message without an id, against what a notification
/// has to be; throws the error to refuse it with (a 400). [sent] is the
/// [sentVersion]. What it says is not acted on: the revision has nothing
/// that a client tells its server over HTTP, and asks for no headers.
void checkModernNotification(Map<String, Object?> payload, String? sent) {
  for (final version in [
    ?sent,
    if (payload['params'] case {
      '_meta': {metaProtocolVersion: final String version},
    })
      version,
  ]) {
    if (!supportedProtocolVersions.contains(version)) {
      throw unsupportedVersion(version);
    }
  }
  if (payload['jsonrpc'] != '2.0') {
    throw const McpError(McpErrorCode.invalidRequest, 'Invalid Request');
  }
  if ((payload['params'] ?? const <String, Object?>{})
      is! Map<String, Object?>) {
    throw const McpError.invalidParams('params must be an object.');
  }
}

/// The `MCP-Protocol-Version` of [headers], null without one. Lines that say
/// different things are together one value, which no revision has: a proxy
/// may have gone by any of them.
String? sentVersion(Headers headers) {
  final values = {
    for (final value in headers.all('mcp-protocol-version')) _trimmed(value),
  };
  return values.isEmpty ? null : values.join(', ');
}

/// [value] without the whitespace that HTTP allows around it: spaces and
/// tabs. [String.trim] takes away others too, such as U+00A0, which a proxy
/// sees as a part of the value.
String _trimmed(String value) {
  bool isSpace(int at) =>
      value.codeUnitAt(at) == 0x20 || value.codeUnitAt(at) == 0x09;
  var start = 0;
  var end = value.length;
  while (start < end && isSpace(start)) {
    start++;
  }
  while (end > start && isSpace(end - 1)) {
    end--;
  }
  return value.substring(start, end);
}

/// The id of the request [message]; null when it is none a request may have.
Object? requestIdOf(Object? message) => switch (message) {
  {'id': final Object id} when id is String || id is int => id,
  _ => null,
};

/// Throws unless the header [name] is there, once, with the value [body],
/// which may be [encoded].
void _expect(
  Headers headers,
  String name,
  String body, {
  bool encoded = false,
}) {
  final values = headers.all(name);
  if (values.length != 1) {
    // Of several lines a reader may take one, or all with commas between
    // them, and a space after those or none: that is no one value.
    throw McpError(
      headerMismatch,
      'Header mismatch: $name is '
      '${values.isEmpty ? 'missing' : 'there ${values.length} times'}',
    );
  }
  final value = _trimmed(values.single);
  if (!_isPlain(value) ||
      !(encoded ? _standsFor(value, body) : value == body)) {
    throw McpError(
      headerMismatch,
      "Header mismatch: $name header value '$value' does not match body "
      "value '$body'",
    );
  }
}

const String _encodedStart = '=?base64?';
const String _encodedEnd = '?=';

/// Whether the header [value] is [text], as it is or in `=?base64?…?=`. The
/// encoded forms are compared, not what they decode to: `utf8.decode` drops
/// a byte order mark, and `base64.decode` takes other spellings. A [text]
/// with half of a UTF-16 pair has no encoded form: `utf8.encode` writes
/// another character in its place.
bool _standsFor(String value, String text) =>
    value.length >= _encodedStart.length + _encodedEnd.length &&
        value.startsWith(_encodedStart) &&
        value.endsWith(_encodedEnd)
    ? value == _encoded(text) &&
          !text.runes.any((rune) => rune >= 0xD800 && rune <= 0xDFFF)
    : value == text;

String _encoded(String text) =>
    '$_encodedStart${base64.encode(utf8.encode(text))}$_encodedEnd';

/// [text] as a header value, encoded when it has to be.
String encodeHeaderValue(String text) =>
    _isPlain(text) && text == text.trim() && !text.startsWith(_encodedStart)
    ? text
    : _encoded(text);

bool _isPlain(String text) => text.codeUnits.every(
  (unit) => unit == 0x09 || (unit >= 0x20 && unit <= 0x7E),
);
