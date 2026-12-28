import 'package:daravel/daravel.dart';

/// The MCP revisions with an `initialize` handshake an application server
/// speaks, newest first. A client asking for one of them gets it; any other
/// request is answered with the newest, as their version negotiation says.
/// Clients of 2026-07-28, which has no handshake, are served beside them.
const List<String> mcpServerProtocolVersions = [
  '2025-11-25',
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// The revision assumed for a Streamable HTTP request without an
/// `MCP-Protocol-Version` header (the specification's fallback).
const String mcpFallbackProtocolVersion = '2025-03-26';

/// Whether [version] is at least [minimum]: revisions are dates, so they
/// compare as strings.
bool mcpProtocolAtLeast(String version, String minimum) =>
    version.compareTo(minimum) >= 0;

/// Whether JSON-RPC batches are allowed in [version]: 2025-06-18 removed
/// them, so only the two older revisions accept a JSON array of messages.
bool mcpAllowsBatches(String version) =>
    !mcpProtocolAtLeast(version, '2025-06-18');

/// JSON-RPC 2.0 and MCP error codes.
abstract final class McpErrorCode {
  /// The message is not valid JSON.
  static const int parseError = -32700;

  /// The message is not a valid JSON-RPC request.
  static const int invalidRequest = -32600;

  /// The method does not exist or is not offered.
  static const int methodNotFound = -32601;

  /// The parameters are malformed (or name an unknown tool or prompt).
  static const int invalidParams = -32602;

  /// The server failed while answering.
  static const int internalError = -32603;

  /// A resource that does not exist (or is hidden from the caller); a
  /// client of 2026-07-28 gets [invalidParams] in its place.
  static const int resourceNotFound = -32002;

  /// Transport-level refusals (an HTTP status with a JSON-RPC body), as
  /// the official SDKs send them.
  static const int transportError = -32000;
}

/// A JSON-RPC error a handler throws on purpose: the client receives
/// [code], [message] and [data] as they are, whatever `APP_DEBUG` says.
///
/// Tools report their own failures with `McpToolResult.error` instead, so
/// the model sees them; this is for protocol errors, such as a resource
/// that does not exist ([McpError.resourceNotFound]).
final class McpError extends DaravelException {
  /// An error with a JSON-RPC [code].
  const McpError(this.code, super.message, {this.data});

  /// `-32602`: the parameters are invalid.
  const McpError.invalidParams(String message, {Object? data})
    : this(McpErrorCode.invalidParams, message, data: data);

  /// `-32002`: no resource has [uri].
  McpError.resourceNotFound(String uri)
    : this(
        McpErrorCode.resourceNotFound,
        'Resource not found',
        data: <String, Object?>{'uri': uri},
      );

  /// The JSON-RPC error code.
  final int code;

  /// Sent as the error's `data`.
  final Object? data;

  /// The `error` member of the response.
  Map<String, Object?> toJson() => <String, Object?>{
    'code': code,
    'message': message,
    'data': ?data,
  };
}

/// A JSON-RPC response carrying [result] for the request [id].
Map<String, Object?> jsonRpcResult(Object? id, Object? result) =>
    <String, Object?>{'jsonrpc': '2.0', 'id': id, 'result': result};

/// A JSON-RPC error response for the request [id] (`null` when the request
/// could not be read).
Map<String, Object?> jsonRpcError(
  Object? id,
  int code,
  String message, {
  Object? data,
}) => <String, Object?>{
  'jsonrpc': '2.0',
  'id': id,
  'error': <String, Object?>{'code': code, 'message': message, 'data': ?data},
};

/// A JSON-RPC notification of [method].
Map<String, Object?> jsonRpcNotification(
  String method, [
  Map<String, Object?>? params,
]) => <String, Object?>{'jsonrpc': '2.0', 'method': method, 'params': ?params};

/// The severity of a log message sent to the client (`notifications/message`),
/// the syslog levels of RFC 5424, lowest first.
enum McpLogLevel {
  /// Detailed debugging information.
  debug,

  /// General information.
  info,

  /// Normal but significant events.
  notice,

  /// Warning conditions.
  warning,

  /// Error conditions.
  error,

  /// Critical conditions.
  critical,

  /// Action must be taken immediately.
  alert,

  /// The system is unusable.
  emergency;

  /// The level named [name] (`warning`), or null.
  static McpLogLevel? tryParse(Object? name) {
    for (final level in values) {
      if (level.name == name) {
        return level;
      }
    }
    return null;
  }
}

/// Counts how deeply the JSON text in [bytes] nests, stopping as soon as it
/// passes [limit]: one pass over the bytes, strings skipped, no recursion,
/// so a hostile body is refused before anything decodes it.
int jsonNestingOf(List<int> bytes, {required int limit}) {
  var depth = 0;
  var deepest = 0;
  var inString = false;
  var escaped = false;
  for (final byte in bytes) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (byte == 0x5C) {
        escaped = true; // backslash
      } else if (byte == 0x22) {
        inString = false;
      }
      continue;
    }
    switch (byte) {
      case 0x22: // "
        inString = true;
      case 0x5B || 0x7B: // [ {
        depth++;
        if (depth > deepest) {
          deepest = depth;
          if (deepest > limit) {
            return deepest;
          }
        }
      case 0x5D || 0x7D: // ] }
        depth--;
    }
  }
  return deepest;
}
