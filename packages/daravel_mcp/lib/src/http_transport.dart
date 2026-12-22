import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'config.dart';
import 'protocol.dart';
import 'server.dart';
import 'session_store.dart';

/// `router.mcp(...)`: an MCP endpoint over Streamable HTTP.
extension McpRouter on Router {
  /// Serves [server] at [path] over Streamable HTTP (`POST`, `GET` and
  /// `DELETE` of one route, so the route's middleware guards all three):
  ///
  /// ```dart
  /// router.mcp('/mcp/public', server: docs, stateless: true);
  /// router
  ///     .mcp('/mcp', server: workspace)
  ///     .middleware(['auth:token', 'throttle:mcp']);
  /// ```
  ///
  /// A stateful endpoint (the default) gives each client an
  /// `Mcp-Session-Id` at `initialize`, kept in the cache store
  /// [sessionStore] for [sessionTtl] (`MCP_SESSION_STORE`, `process`,
  /// shared by every isolate; `MCP_SESSION_TTL`), bound to the user the
  /// middleware authenticated: another user's request with it is a 403.
  /// `GET` opens the session's stream of server messages (with
  /// `Last-Event-ID` replay) and `DELETE` ends the session.
  ///
  /// A [stateless] endpoint keeps nothing between requests: `POST` only
  /// (`GET` and `DELETE` are 405), for public read-only servers behind a
  /// CDN or several machines without a shared store.
  ///
  /// With [streaming] (the default) a `POST` whose handler sends progress
  /// or log notifications is answered as a server-sent event stream, the
  /// notifications first and the response last; otherwise, and for
  /// clients that do not accept `text/event-stream`, as JSON. Without
  /// [streaming] clients need only accept `application/json` and `GET` is
  /// 405.
  ///
  /// Browser requests from an `Origin` not in [allowedOrigins]
  /// (`MCP_ALLOWED_ORIGINS`), not `APP_URL`'s and not `localhost` in
  /// `APP_ENV=local`, are refused with 403 (DNS rebinding). Bodies above
  /// [maxBodyBytes] are a 413; batches (2025-03-26 and older) above
  /// [maxBatchSize] a 400.
  RouteEntry mcp(
    String path, {
    required McpServerDefinition server,
    bool stateless = false,
    bool streaming = true,
    List<String>? allowedOrigins,
    String? sessionStore,
    Duration? sessionTtl,
    int? maxBodyBytes,
    int? maxBatchSize,
  }) {
    final endpoint = McpHttpEndpoint(
      server,
      stateless: stateless,
      streaming: streaming,
      allowedOrigins: allowedOrigins,
      sessionStore: sessionStore,
      sessionTtl: sessionTtl,
      maxBodyBytes: maxBodyBytes,
      maxBatchSize: maxBatchSize,
    );
    final route = match(
      const <String>['GET', 'POST', 'DELETE'],
      path,
      endpoint.handle,
    ).summary('MCP endpoint (${server.name})').tags(const <String>['MCP']);
    (_endpoints[this] ??= []).add((
      path: route.path,
      stateless: stateless,
      sessionStore: sessionStore,
    ));
    return route;
  }

  static final Expando<List<McpEndpointSessions>> _endpoints = Expando();

  /// The endpoints `mcp` registered on [router], in order: the session
  /// store each overrides ([McpEndpointSessions.sessionStore], null for
  /// `MCP_SESSION_STORE`), for [McpConfig.isolateState].
  static List<McpEndpointSessions> endpointsOf(Router router) =>
      List.unmodifiable(_endpoints[router] ?? const <McpEndpointSessions>[]);
}

/// An endpoint of `router.mcp`: its [path], whether it is [stateless], and
/// the [sessionStore] it names (null: `MCP_SESSION_STORE`).
typedef McpEndpointSessions = ({
  String path,
  bool stateless,
  String? sessionStore,
});

/// The handler of `router.mcp`: the Streamable HTTP transport of the
/// 2025-11-25 specification (and the revisions before it) for one server.
final class McpHttpEndpoint {
  /// The endpoint of [server]; null settings come from [McpConfig].
  McpHttpEndpoint(
    this.server, {
    this.stateless = false,
    this.streaming = true,
    this.allowedOrigins,
    this.sessionStore,
    this.sessionTtl,
    this.maxBodyBytes,
    this.maxBatchSize,
  });

  /// The server it serves.
  final McpServerDefinition server;

  /// Whether nothing is kept between requests.
  final bool stateless;

  /// Whether responses may be server-sent event streams.
  final bool streaming;

  /// Origins allowed besides [McpConfig.allowedOrigins]'s replacement.
  final List<String>? allowedOrigins;

  /// The cache store of sessions, or [McpConfig.sessionStore].
  final String? sessionStore;

  /// The idle lifetime of sessions, or [McpConfig.sessionTtl].
  final Duration? sessionTtl;

  /// The largest body, or [McpConfig.maxBodyBytes].
  final int? maxBodyBytes;

  /// The largest batch, or [McpConfig.maxBatchSize].
  final int? maxBatchSize;

  static const Map<String, String> _noStore = {'cache-control': 'no-store'};

  /// Answers one request of the route.
  Future<Response> handle(Request request) async {
    final config = McpConfig.current;
    if (!_originAllowed(request.header('origin'), config)) {
      return _refuse(403, 'Forbidden: the Origin is not allowed.');
    }
    return switch (request.method.toUpperCase()) {
      'POST' => _post(request, config),
      'GET' => _get(request, config),
      'DELETE' => _delete(request, config),
      _ => Future.value(_refuse(405, 'Method Not Allowed.', headers: _allow)),
    };
  }

  Map<String, String> get _allow => <String, String>{
    'allow': stateless
        ? 'POST'
        : (streaming ? 'GET, POST, DELETE' : 'POST, DELETE'),
  };

  McpSessionStore _store(McpConfig config) => McpSessionStore(
    server,
    cache: Cache.store(sessionStore ?? config.sessionStore),
    ttl: sessionTtl ?? config.sessionTtl,
    replay: config.streamReplay,
  );

  static Response _refuse(
    int status,
    String message, {
    int code = McpErrorCode.transportError,
    Map<String, String>? headers,
  }) => Response.json(
    jsonRpcError(null, code, message),
    status: status,
    headers: <String, String>{..._noStore, ...?headers},
  );

  // --- POST --------------------------------------------------------------

  Future<Response> _post(Request request, McpConfig config) async {
    final acceptsJson = _accepts(request, 'application', 'json');
    final acceptsStream = _accepts(request, 'text', 'event-stream');
    if (!acceptsJson || (streaming && !acceptsStream)) {
      return _refuse(
        406,
        streaming
            ? 'Not Acceptable: the client must accept both application/json '
                  'and text/event-stream.'
            : 'Not Acceptable: the client must accept application/json.',
      );
    }
    final contentType = (request.headers.contentType ?? '').toLowerCase();
    if (contentType.split(';').first.trim() != 'application/json') {
      return _refuse(
        415,
        'Unsupported Media Type: the body must be application/json.',
      );
    }
    final limit = maxBodyBytes ?? config.maxBodyBytes;
    final current = request.maxBodyBytes;
    request.maxBodyBytes = current == null ? limit : min(current, limit);
    final List<int> bytes;
    try {
      bytes = await request.bytes();
    } on PayloadTooLargeHttpException {
      return _refuse(413, 'Payload Too Large: at most $limit bytes.');
    }
    if (jsonNestingOf(bytes, limit: config.maxJsonDepth) >
        config.maxJsonDepth) {
      return _refuse(
        400,
        'The JSON nests deeper than ${config.maxJsonDepth} levels.',
        code: McpErrorCode.invalidRequest,
      );
    }
    final Object? payload;
    try {
      payload = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return _refuse(400, 'Parse error', code: McpErrorCode.parseError);
    }

    final headerVersion = request.header('mcp-protocol-version');
    if (headerVersion != null &&
        !mcpServerProtocolVersions.contains(headerVersion)) {
      return _refuse(
        400,
        'Bad Request: unsupported MCP-Protocol-Version $headerVersion '
        '(supported: ${mcpServerProtocolVersions.join(', ')}).',
      );
    }
    final isInitialize =
        payload is Map<String, Object?> &&
        payload['method'] == 'initialize' &&
        payload.containsKey('id');
    if (payload is List<Object?> &&
        payload.any(
          (m) => m is Map<String, Object?> && m['method'] == 'initialize',
        )) {
      return _refuse(
        400,
        'initialize must be sent alone, not in a batch.',
        code: McpErrorCode.invalidRequest,
      );
    }

    // The session.
    final McpSession session;
    McpSessionStore? store;
    if (stateless) {
      session = McpSession.stateless(
        server,
        headerVersion ?? mcpFallbackProtocolVersion,
      );
    } else {
      store = _store(config);
      if (isInitialize) {
        session = McpSession.fresh(
          server,
          id: McpSessionStore.newId(),
          principal: await _principal(),
        );
      } else {
        final found = await _session(request, store);
        if (found.refusal case final refusal?) {
          return refusal;
        }
        session = found.session!;
        if (headerVersion != null && headerVersion != session.protocolVersion) {
          return _refuse(
            400,
            'Bad Request: MCP-Protocol-Version $headerVersion is not the '
            'version negotiated for this session (${session.protocolVersion}).',
          );
        }
      }
    }

    if (payload is List<Object?>) {
      if (!mcpAllowsBatches(session.protocolVersion)) {
        return _refuse(
          400,
          'Batches are not supported in MCP ${session.protocolVersion}.',
          code: McpErrorCode.invalidRequest,
        );
      }
      final most = maxBatchSize ?? config.maxBatchSize;
      if (payload.isEmpty || payload.length > most) {
        return _refuse(
          400,
          'A batch holds 1 to $most messages.',
          code: McpErrorCode.invalidRequest,
        );
      }
    }
    final hasRequests = switch (payload) {
      final List<Object?> batch => batch.any(_isRequest),
      final single => _isRequest(single),
    };

    // Notifications collected before the response type is decided, then
    // the live stream.
    final early = <Map<String, Object?>>[];
    final firstNotification = Completer<void>();
    StreamController<Object?>? live;
    final wantsStream = streaming && acceptsStream && hasRequests;
    void notify(Map<String, Object?> message) {
      final stream = live;
      if (stream != null) {
        if (!stream.isClosed) {
          stream.add(SseEvent(message, event: 'message'));
        }
        return;
      }
      early.add(message);
      if (!firstNotification.isCompleted) {
        firstNotification.complete();
      }
    }

    final background = <Future<void>>[];
    final timers = <String, Timer>{};
    final sessionId = session.id;
    final exchange = McpExchange(
      session: session,
      request: request,
      notify: wantsStream ? notify : null,
      onRemoteCancel: store == null || sessionId == null
          ? null
          : (id, reason) => background.add(
              store!
                  .flagCancel(sessionId, id, reason)
                  .catchError((Object _) {}),
            ),
      onRequest: store == null || sessionId == null || isInitialize
          ? null
          : (id, token) {
              var busy = false;
              timers[jsonEncode(id)] = Timer.periodic(
                config.streamPollInterval,
                (_) async {
                  if (busy || token.isCancelled) {
                    return;
                  }
                  busy = true;
                  try {
                    final reason = await store!.cancelFlag(sessionId, id);
                    if (reason != null) {
                      token.cancel(reason);
                    }
                  } on Object {
                    // The store failing must not fail the request.
                  } finally {
                    busy = false;
                  }
                },
              );
            },
      onRequestDone: (id) => timers.remove(jsonEncode(id))?.cancel(),
    );

    Future<void> finish() async {
      for (final timer in timers.values) {
        timer.cancel();
      }
      await Future.wait(background);
      if (store != null && session.dirty) {
        await store.save(session);
      }
    }

    final work = server.handleMessage(payload, exchange);
    if (!hasRequests) {
      await work;
      await finish();
      return Response(status: 202, headers: Headers(_noStore));
    }
    if (wantsStream) {
      final streamed = await Future.any<bool>([
        work.then((_) => false),
        firstNotification.future.then((_) => true),
      ]);
      if (streamed) {
        final controller = StreamController<Object?>();
        for (final message in early) {
          controller.add(SseEvent(message, event: 'message'));
        }
        live = controller;
        unawaited(
          work
              .then((responses) async {
                for (final response in responses) {
                  if (!controller.isClosed) {
                    controller.add(SseEvent(response, event: 'message'));
                  }
                }
                await finish();
              })
              .catchError((Object error, StackTrace stackTrace) {
                Log.error(
                  'MCP stream of ${server.name} failed',
                  error: error,
                  stackTrace: stackTrace,
                );
              })
              .whenComplete(controller.close),
        );
        return Response.sse(
          controller.stream,
          endStreamWith: null,
          headers: _noStore,
        );
      }
    }
    final responses = await work;
    await finish();
    if (responses.isEmpty) {
      // Every request was cancelled: nothing to answer.
      return Response(status: 202, headers: Headers(_noStore));
    }
    final initialized =
        isInitialize && sessionId != null && responses.single['result'] != null;
    return Response.json(
      payload is List<Object?> ? responses : responses.single,
      headers: <String, String>{
        ..._noStore,
        if (initialized) 'mcp-session-id': sessionId,
      },
    );
  }

  static bool _isRequest(Object? message) =>
      message is Map<String, Object?> &&
      message['method'] is String &&
      message.containsKey('id');

  // --- GET ---------------------------------------------------------------

  Future<Response> _get(Request request, McpConfig config) async {
    if (stateless || !streaming) {
      return _refuse(
        405,
        'Method Not Allowed: this endpoint opens no stream.',
        headers: _allow,
      );
    }
    if (!_accepts(request, 'text', 'event-stream')) {
      return _refuse(
        406,
        'Not Acceptable: the client must accept text/event-stream.',
      );
    }
    final store = _store(config);
    final found = await _session(request, store);
    if (found.refusal case final refusal?) {
      return refusal;
    }
    final id = found.session!.id!;
    final owner = McpSessionStore.newId();
    await store.claimStream(id, owner);
    final lastEventId = int.tryParse(request.header('last-event-id') ?? '');
    final start = lastEventId ?? await store.lastEvent(id);
    return Response.sse(
      _outbox(store, id, owner, start, config.streamPollInterval),
      endStreamWith: null,
      headers: _noStore,
    );
  }

  /// The messages queued for session [id] after event [start], polled every
  /// [interval] until the client goes, the session ends or a newer stream
  /// of the session takes over.
  Stream<Object?> _outbox(
    McpSessionStore store,
    String id,
    String owner,
    int start,
    Duration interval,
  ) {
    late final StreamController<Object?> controller;
    Timer? timer;
    var stopped = false;
    var busy = false;
    var cursor = start;
    int? gap;
    var gapPolls = 0;
    var ticks = 0;

    void stop() {
      if (stopped) {
        return;
      }
      stopped = true;
      timer?.cancel();
      unawaited(controller.close());
    }

    Future<void> tick() async {
      if (busy || stopped) {
        return;
      }
      busy = true;
      try {
        if (ticks++ % 5 == 0) {
          if (await store.streamOwner(id) != owner ||
              await store.find(id) == null) {
            stop();
            return;
          }
        }
        final batch = await store.eventsAfter(
          id,
          cursor,
          skipGaps: gapPolls >= 3,
        );
        for (final (number, text) in batch.events) {
          if (stopped) {
            return;
          }
          controller.add(SseEvent(text, event: 'message', id: '$number'));
          cursor = number;
        }
        if (batch.gap == null) {
          gap = null;
          gapPolls = 0;
        } else if (batch.gap == gap) {
          gapPolls++;
        } else {
          gap = batch.gap;
          gapPolls = 1;
        }
      } on Object catch (error, stackTrace) {
        Log.error(
          'MCP stream of ${server.name} failed',
          error: error,
          stackTrace: stackTrace,
        );
        stop();
      } finally {
        busy = false;
      }
    }

    controller = StreamController<Object?>(
      onListen: () {
        unawaited(tick());
        timer = Timer.periodic(interval, (_) => unawaited(tick()));
      },
      onCancel: () {
        stopped = true;
        timer?.cancel();
      },
    );
    return controller.stream;
  }

  // --- DELETE ------------------------------------------------------------

  Future<Response> _delete(Request request, McpConfig config) async {
    if (stateless) {
      return _refuse(
        405,
        'Method Not Allowed: a stateless endpoint has no session.',
        headers: _allow,
      );
    }
    final store = _store(config);
    final found = await _session(request, store);
    if (found.refusal case final refusal?) {
      return refusal;
    }
    await store.delete(found.session!.id!);
    return Response.noContent(headers: _noStore);
  }

  // --- Sessions and guards -----------------------------------------------

  /// The session of [request]'s `Mcp-Session-Id`, or the refusal: 400
  /// without the header, 404 for an unknown or expired session, 403 for a
  /// session another principal started.
  Future<({McpSession? session, Response? refusal})> _session(
    Request request,
    McpSessionStore store,
  ) async {
    final id = request.header('mcp-session-id');
    if (id == null || id.isEmpty) {
      return (
        session: null,
        refusal: _refuse(
          400,
          'Bad Request: Mcp-Session-Id header is required.',
        ),
      );
    }
    final session = await store.find(id);
    if (session == null) {
      return (session: null, refusal: _refuse(404, 'Session not found.'));
    }
    if (session.principal != await _principal()) {
      return (
        session: null,
        refusal: _refuse(
          403,
          'Forbidden: the session belongs to another user.',
        ),
      );
    }
    return (session: session, refusal: null);
  }

  /// Who the middleware authenticated, as `Type:id`, or null for a guest
  /// and without authentication. A user who cannot be read is not a guest:
  /// their session would be open to whoever knows its id.
  static Future<String?> _principal() async {
    final auth = Container.current.tryMake<AuthManager>();
    final user = await auth?.optionalUser();
    try {
      return user == null ? null : '${user.runtimeType}:${user.authIdentifier}';
    } on StateError {
      return null; // A model not saved yet, as a test may act as.
    }
  }

  /// Whether a browser at [origin] may call: no `Origin` (not a browser
  /// page), an allowed origin, `APP_URL`'s, or `localhost` in local.
  bool _originAllowed(String? origin, McpConfig config) {
    if (origin == null) {
      return true;
    }
    final allowed = allowedOrigins ?? config.allowedOrigins;
    if (allowed.contains('*')) {
      return true;
    }
    final asked = _normalizeOrigin(origin);
    if (asked == null) {
      return false; // `null` (a sandboxed page) or garbage.
    }
    for (final entry in allowed) {
      if (_normalizeOrigin(entry) == asked) {
        return true;
      }
    }
    try {
      final app = Config.section<AppConfig>();
      if (_normalizeOrigin(app.url) == asked) {
        return true;
      }
      if (app.env == 'local' || app.env == 'testing') {
        final host = Uri.parse(asked).host;
        return host == 'localhost' || host == '127.0.0.1' || host == '::1';
      }
    } on Object {
      // No application config.
    }
    return false;
  }

  /// `scheme://host[:port]`, lower case, default ports dropped.
  static String? _normalizeOrigin(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final defaultPort = scheme == 'https' ? 443 : 80;
    final port = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
    final shown = host.contains(':') ? '[$host]' : host;
    return '$scheme://$shown$port';
  }

  /// Whether [request]'s `Accept` lists [type]/[subtype] (or a wildcard
  /// for it) without `q=0`.
  static bool _accepts(Request request, String type, String subtype) {
    for (final line in request.headers.all('accept')) {
      for (final range in line.split(',')) {
        final parts = range.split(';');
        final media = parts.first.trim().toLowerCase();
        final refused = parts
            .skip(1)
            .map((p) => p.trim().toLowerCase().replaceAll(' ', ''))
            .any(
              (p) =>
                  p == 'q=0' || p == 'q=0.0' || p == 'q=0.00' || p == 'q=0.000',
            );
        if (refused) {
          continue;
        }
        if (media == '$type/$subtype' || media == '$type/*' || media == '*/*') {
          return true;
        }
      }
    }
    return false;
  }
}
