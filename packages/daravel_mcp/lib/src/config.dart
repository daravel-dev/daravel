import 'package:daravel/daravel.dart';

import 'http_transport.dart';

/// The `MCP_*` settings of `withMcp()`, the defaults of every `router.mcp`
/// endpoint (each may override them).
final class McpConfig implements ConfigSection {
  /// MCP settings; usually from `.env` ([McpConfig.fromEnv]).
  const McpConfig({
    this.allowedOrigins = const [],
    this.sessionStore = 'process',
    this.sessionTtl = const Duration(hours: 2),
    this.maxBodyBytes = 4 << 20,
    this.maxJsonDepth = 64,
    this.maxBatchSize = 16,
    this.streamReplay = 100,
    this.streamPollInterval = const Duration(seconds: 1),
    this.streamAfter = const Duration(seconds: 5),
  });

  /// The settings in `MCP_*`.
  factory McpConfig.fromEnv(Env env) => McpConfig(
    allowedOrigins: env.list('MCP_ALLOWED_ORIGINS'),
    sessionStore: env.string('MCP_SESSION_STORE', 'process'),
    sessionTtl: env.duration('MCP_SESSION_TTL', const Duration(hours: 2)),
    maxBodyBytes: env.integer('MCP_MAX_BODY', 4 << 20),
    maxJsonDepth: env.integer('MCP_MAX_JSON_DEPTH', 64),
    maxBatchSize: env.integer('MCP_MAX_BATCH', 16),
    streamReplay: env.integer('MCP_STREAM_REPLAY', 100),
    streamPollInterval: env.duration(
      'MCP_STREAM_POLL',
      const Duration(seconds: 1),
    ),
    streamAfter: env.duration('MCP_STREAM_AFTER', const Duration(seconds: 5)),
  );

  /// The defaults, for an application without `withMcp()`.
  static const McpConfig defaults = McpConfig();

  /// The registered settings, or [defaults].
  static McpConfig get current {
    try {
      final repository = Config.repository;
      if (repository.hasSection<McpConfig>()) {
        return repository.section<McpConfig>();
      }
    } on Object {
      // No application in this zone.
    }
    return defaults;
  }

  /// Browser origins allowed to call the endpoints
  /// (`MCP_ALLOWED_ORIGINS=https://app.example.com,...`; `*` for any),
  /// besides the origin of `APP_URL`, and `localhost` ones in
  /// `APP_ENV=local`. A request with another `Origin` is a 403 (DNS
  /// rebinding); one without `Origin` is not from a browser page and
  /// passes.
  final List<String> allowedOrigins;

  /// The cache store of sessions and streams (`MCP_SESSION_STORE`,
  /// `process`, which every isolate of the server shares). `memory` is per
  /// isolate: only for one isolate. `database` or `redis` share sessions
  /// between processes and servers.
  final String sessionStore;

  /// How long an idle session lives (`MCP_SESSION_TTL`, `2h`); every
  /// request renews it.
  final Duration sessionTtl;

  /// The largest request body (`MCP_MAX_BODY`, 4 MiB).
  final int maxBodyBytes;

  /// The deepest JSON nesting of a request (`MCP_MAX_JSON_DEPTH`, 64).
  final int maxJsonDepth;

  /// The most messages in one JSON-RPC batch (`MCP_MAX_BATCH`, 16), for
  /// the revisions that allow batches.
  final int maxBatchSize;

  /// Server-to-client messages a session keeps for a `GET` stream that
  /// reconnects with `Last-Event-ID` (`MCP_STREAM_REPLAY`, 100).
  final int streamReplay;

  /// How often a `GET` stream looks for new messages
  /// (`MCP_STREAM_POLL`, `1s`).
  final Duration streamPollInterval;

  /// How long a call of a client of 2026-07-28 may send nothing before its
  /// answer becomes a stream (`MCP_STREAM_AFTER`, `5s`; `0` for never): only
  /// while it writes does the server learn that the client has gone. The
  /// route is over then, with every middleware around it.
  final Duration streamAfter;

  @override
  String get key => 'mcp';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'allowed_origins': allowedOrigins,
    'session_store': sessionStore,
    'session_ttl': sessionTtl.inSeconds,
    'max_body': maxBodyBytes,
    'max_json_depth': maxJsonDepth,
    'max_batch': maxBatchSize,
    'stream_replay': streamReplay,
    'stream_poll_ms': streamPollInterval.inMilliseconds,
    'stream_after_ms': streamAfter.inMilliseconds,
  };

  /// The session stores of the stateful endpoints when one names a cache
  /// store of each isolate (`memory`: a session started in one isolate is
  /// unknown to the others) or of each process (`process` with several
  /// processes): `MCP_SESSION_STORE`, and the `sessionStore` an endpoint
  /// of `router.mcp` names, once the routes are registered. Before boot,
  /// and in an application without `router.mcp` endpoints,
  /// `MCP_SESSION_STORE`. `withMcp()` registers it with
  /// `withIsolateState`, so an unset `APP_ISOLATES` is held to one isolate
  /// for one of each isolate, and a server of several isolates or
  /// processes warns of it when it starts (`dartisan doctor` notes it).
  static Iterable<IsolateScopedSetting> isolateState(
    IsolateStateQuery query,
  ) sync* {
    final app = query.app;
    final global =
        app?.config.section<McpConfig>().sessionStore ??
        McpConfig.fromEnv(query.env).sessionStore;
    final endpoints = app == null
        ? const <McpEndpointSessions>[]
        : McpRouter.endpointsOf(app.container.make<Router>());
    // Each store once, with the setting that names it.
    final stores = <String, String>{
      if (endpoints.isEmpty) global: 'MCP_SESSION_STORE=$global',
      for (final endpoint in endpoints)
        if (!endpoint.stateless)
          endpoint.sessionStore ?? global: endpoint.sessionStore == null
              ? 'MCP_SESSION_STORE=$global'
              : "router.mcp('${endpoint.path}', sessionStore: "
                    "'${endpoint.sessionStore}')",
    };
    const lost =
        'a session started in one is unknown to the others (404 Not Found).';
    for (final MapEntry(key: store, value: setting) in stores.entries) {
      switch (query.cacheStoreScope(store)) {
        case StateScope.isolate:
          yield (
            setting: setting,
            advice:
                '$setting keeps MCP sessions in each isolate: $lost Use '
                'process (the default), database or redis.',
            scope: StateScope.isolate,
          );
        case StateScope.process:
          yield (
            setting: setting,
            advice:
                '$setting keeps MCP sessions in each process: $lost Use '
                'database or redis.',
            scope: StateScope.process,
          );
        case StateScope.cluster || null:
          break;
      }
    }
  }

  /// The checks of `withMcp()`: impossible limits are errors, origins
  /// open to any page in production a warning. A session store kept in
  /// each isolate is [isolateState]'s.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) sync* {
    final mcp = config.section<McpConfig>();
    if (mcp.maxBodyBytes < 1024) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'MCP_MAX_BODY must be at least 1024 bytes.',
      );
    }
    if (mcp.maxJsonDepth < 4) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'MCP_MAX_JSON_DEPTH must be at least 4.',
      );
    }
    if (mcp.maxBatchSize < 1) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'MCP_MAX_BATCH must be at least 1.',
      );
    }
    if (mcp.streamReplay < 0) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'MCP_STREAM_REPLAY must not be negative.',
      );
    }
    if (mcp.sessionTtl <= Duration.zero ||
        mcp.streamPollInterval <= Duration.zero) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'MCP_SESSION_TTL and MCP_STREAM_POLL must be positive durations.',
      );
    }
    if (mcp.allowedOrigins.contains('*') &&
        env.string('APP_ENV', 'production') == 'production') {
      yield const ConfigIssue(
        ConfigIssueLevel.warning,
        'MCP_ALLOWED_ORIGINS=* lets any web page call the MCP endpoints from '
        'a browser; list the origins instead.',
      );
    }
  }
}
