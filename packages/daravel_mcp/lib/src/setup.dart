import 'package:daravel/daravel.dart';

import 'config.dart';
import 'protocol.dart';
import 'server.dart';
import 'session_store.dart';

/// `withMcp()`.
extension McpApplicationBuilder on ApplicationBuilder {
  /// Registers the application's MCP servers: the `mcp` config section
  /// ([McpConfig] from `MCP_*`) and its checks, and [servers] by name for
  /// `dartisan mcp:app <name>` (stdio) and [Mcp.servers]. Serve them over
  /// HTTP with `router.mcp(path, server: ...)` in the routes.
  ///
  /// ```dart
  /// Application.configure(basePath: '.')
  ///     .withMcp(servers: [catalog, workspace])
  ///     .withRouting(api: (r) => r.mcp('/mcp', server: workspace))
  /// ```
  ApplicationBuilder withMcp({List<McpServerDefinition> servers = const []}) {
    final registry = McpServers(servers);
    return withConfig<McpConfig>(McpConfig.fromEnv)
        .withConfigCheck(McpConfig.check)
        .withIsolateState(
          McpConfig.isolateState,
          settings: const ['MCP_SESSION_STORE'],
        )
        .withBindings((container) => container.instance<McpServers>(registry));
  }
}

/// The servers given to `withMcp(servers:)`, by name.
final class McpServers {
  /// [servers]; two with one name are an [ArgumentError].
  McpServers(List<McpServerDefinition> servers)
    : all = List.unmodifiable(servers) {
    final names = <String>{};
    for (final server in servers) {
      if (!names.add(server.name)) {
        throw ArgumentError('Two MCP servers are named "${server.name}".');
      }
    }
  }

  /// Every server, in order.
  final List<McpServerDefinition> all;

  /// The server named [name], or null.
  McpServerDefinition? named(String name) {
    for (final server in all) {
      if (server.name == name) {
        return server;
      }
    }
    return null;
  }
}

/// The MCP facade: the call being answered ([context]) and messages to a
/// session's stream ([notify]).
abstract final class Mcp {
  /// The context of the tool, resource or prompt handler running in this
  /// zone; a [StateError] outside one.
  static McpContext get context =>
      McpContext.current ??
      (throw StateError('Mcp.context is only set inside an MCP handler.'));

  /// The context of the handler running in this zone, or null.
  static McpContext? get maybeContext => McpContext.current;

  /// The session of the call being answered.
  static McpSession get session => context.session;

  /// Whether the client cancelled the call being answered.
  static bool get isCancelled => McpContext.current?.isCancelled ?? false;

  /// Reports progress of the call being answered ([McpContext.progress]).
  static void progress(num progress, {num? total, String? message}) =>
      McpContext.current?.progress(progress, total: total, message: message);

  /// Sends a log message to the client ([McpContext.log]).
  static void log(McpLogLevel level, Object? data, {String? logger}) =>
      McpContext.current?.log(level, data, logger: logger);

  /// The servers of `withMcp(servers:)`.
  static McpServers get servers => Container.current.make<McpServers>();

  /// Queues the notification [method] for the `GET` stream of the session
  /// [sessionId] of [server], from anywhere: a queued job telling the client
  /// that a resource changed, for instance. The stream sends it within
  /// `MCP_STREAM_POLL` while it is open, and replays it to a client that
  /// reconnects with `Last-Event-ID`. Returns its event number.
  ///
  /// [store] names the cache store when the endpoint was given one other
  /// than `MCP_SESSION_STORE`, and [sessionTtl] is its `sessionTtl` when it
  /// has one of its own: the message is kept for that time from now on, also
  /// when the session is renewed.
  static Future<int> notify(
    McpServerDefinition server,
    String sessionId,
    String method, {
    Map<String, Object?>? params,
    String? store,
    Duration? sessionTtl,
  }) {
    final config = McpConfig.current;
    return McpSessionStore(
      server,
      cache: Cache.store(store ?? config.sessionStore),
      ttl: sessionTtl ?? config.sessionTtl,
      replay: config.streamReplay,
    ).push(sessionId, jsonRpcNotification(method, params));
  }
}
