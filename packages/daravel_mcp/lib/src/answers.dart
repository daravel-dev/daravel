/// How both transports write an answer.
library;

import 'package:daravel/daravel.dart';

import 'protocol.dart';
import 'server.dart';

/// The JSON of [answer] of [server]. One that has none (a `NaN` in it) is an
/// error to the client, who would wait for it otherwise.
String encodeAnswer(McpServerDefinition server, Map<String, Object?> answer) {
  try {
    return Response.encodeJson(answer);
  } on Object catch (error, stackTrace) {
    logFailure(server, error, stackTrace);
    return Response.encodeJson(failureOf(answer['id']));
  }
}

/// The answer to request [id] when there is no other.
Map<String, Object?> failureOf(Object? id) =>
    jsonRpcError(id, McpErrorCode.internalError, 'Internal error');

/// Logs why a message of [server] has no answer of its own.
void logFailure(
  McpServerDefinition server,
  Object error,
  StackTrace stackTrace,
) => Log.error(
  'MCP message of ${server.name} failed',
  error: error,
  stackTrace: stackTrace,
);
