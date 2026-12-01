import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'protocol.dart';
import 'server.dart';

/// Serves an [McpServerDefinition] over stdio: newline-delimited JSON-RPC
/// on stdin and stdout, one session per process (`dartisan mcp:app`).
///
/// Every message runs in a scope of its own, as a request does, so
/// per-request state never leaks from one tool call to the next; with
/// [actingAs] each scope authenticates that user first (`Auth.user()`,
/// `Gate`). Requests run concurrently (at most [maxConcurrency]), so a
/// `notifications/cancelled` reaches a long one; responses and
/// notifications are written whole, one per line.
///
/// stdout must carry nothing but protocol messages: `mcp:app` sends the
/// application's own output (logs, `print`) to stderr.
final class McpStdioRunner {
  /// A runner of [server].
  McpStdioRunner(
    this.server, {
    this.maxLineBytes = 4 << 20,
    this.maxConcurrency = 16,
    this.actingAs,
  }) : assert(maxConcurrency > 0, 'maxConcurrency is positive');

  /// The server.
  final McpServerDefinition server;

  /// The longest message line; a longer one is answered with a parse
  /// error and skipped, without being held whole.
  final int maxLineBytes;

  /// Requests handled at once; more wait (stdin is not read meanwhile).
  final int maxConcurrency;

  /// Authenticates each message's scope (`Auth.setUser`), or null for a
  /// guest.
  final FutureOr<Authenticatable?> Function()? actingAs;

  /// Reads messages from [input] until it closes and writes the answers to
  /// [output]; returns once every request has been answered.
  Future<void> serve(Stream<List<int>> input, IOSink output) async {
    final session = McpSession.fresh(server);
    var writing = Future<void>.value();
    void write(Map<String, Object?> message) {
      final line = utf8.encode('${jsonEncode(message)}\n');
      writing = writing.then((_) {
        output.add(line);
        return output.flush();
      });
    }

    final container = Container.current;
    final running = <Future<void>>{};
    Completer<void>? slot;

    Future<void> handle(Object? payload) async {
      if (payload is List<Object?> &&
          (payload.isEmpty || !mcpAllowsBatches(session.protocolVersion))) {
        // The batch as a whole is refused: one error, as for an empty one.
        write(
          jsonRpcError(
            null,
            McpErrorCode.invalidRequest,
            payload.isEmpty
                ? 'Empty batch'
                : 'Batches are not supported in MCP '
                      '${session.protocolVersion}.',
          ),
        );
        return;
      }
      final answers = await container.runScoped<List<Map<String, Object?>>>(
        'request',
        (_) async {
          final user = await actingAs?.call();
          if (user != null) {
            Auth.setUser(user);
          }
          return server.handleMessage(
            payload,
            McpExchange(session: session, notify: write),
          );
        },
      );
      if (payload is List<Object?>) {
        if (answers.isNotEmpty) {
          writing = writing.then((_) {
            output.add(utf8.encode('${jsonEncode(answers)}\n'));
            return output.flush();
          });
        }
      } else {
        answers.forEach(write);
      }
    }

    await for (final line in _lines(input, maxLineBytes)) {
      if (line == null) {
        write(
          jsonRpcError(
            null,
            McpErrorCode.parseError,
            'Parse error: a message is longer than $maxLineBytes bytes.',
          ),
        );
        continue;
      }
      if (line.every((byte) => byte == 0x20 || byte == 0x09 || byte == 0x0D)) {
        continue;
      }
      final Object? payload;
      try {
        payload = jsonDecode(utf8.decode(line));
      } on FormatException {
        write(jsonRpcError(null, McpErrorCode.parseError, 'Parse error'));
        continue;
      }
      while (running.length >= maxConcurrency) {
        await (slot ??= Completer<void>()).future;
      }
      late final Future<void> task;
      task = handle(payload)
          .catchError((Object error, StackTrace stackTrace) {
            Zone.current.handleUncaughtError(error, stackTrace);
          })
          .whenComplete(() {
            running.remove(task);
            final waiting = slot;
            slot = null;
            waiting?.complete();
          });
      running.add(task);
    }
    await Future.wait([...running]);
    await writing;
  }

  /// The lines of [input] (without `\n`), each at most [limit] bytes; a
  /// longer one yields null once and is skipped to its end.
  static Stream<List<int>?> _lines(Stream<List<int>> input, int limit) async* {
    final buffer = BytesBuilder(copy: false);
    var skipping = false;
    await for (final chunk in input) {
      var start = 0;
      while (start < chunk.length) {
        final newline = chunk.indexOf(0x0A, start);
        final end = newline < 0 ? chunk.length : newline;
        if (!skipping) {
          if (buffer.length + (end - start) > limit) {
            buffer.clear();
            skipping = true;
            yield null;
          } else {
            buffer.add(Uint8List.fromList(chunk.sublist(start, end)));
          }
        }
        if (newline < 0) {
          break;
        }
        if (!skipping) {
          yield buffer.takeBytes();
        }
        skipping = false;
        start = newline + 1;
      }
    }
    if (!skipping && buffer.isNotEmpty) {
      yield buffer.takeBytes();
    }
  }
}
