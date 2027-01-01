import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

import 'answers.dart';
import 'config.dart';
import 'modern.dart';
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
  /// CDN or several machines without a shared store. Clients of
  /// 2026-07-28 are answered so on either kind of endpoint: that revision
  /// has no sessions.
  ///
  /// With [streaming] (the default) a `POST` whose handler sends progress
  /// or log notifications is answered as a server-sent event stream, the
  /// notifications first and the response last, and any other as JSON.
  /// Without [streaming] clients need only accept `application/json` and
  /// `GET` is 405. A client of 2026-07-28 that closes the stream cancels its
  /// request; it also gets a stream when a call has sent nothing for
  /// [streamAfter] (`MCP_STREAM_AFTER`, `5s`; [Duration.zero] for never),
  /// for only while it writes does the server learn that the client has
  /// gone. The middleware around the route ends then, as with any stream.
  ///
  /// A call is waited for, whatever it sends, inside a transaction that a
  /// middleware opened around the route, where its notifications come with
  /// the response, and once the server drains, where they are left out. So
  /// is one that sends nothing where the timeout of the request stops its
  /// work (`HTTP_CANCEL_ON_TIMEOUT=enforce`).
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
    Duration? streamAfter,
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
      streamAfter: streamAfter,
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
  /// store each overrides (`McpEndpointSessions.sessionStore`, null for
  /// `MCP_SESSION_STORE`), for [McpConfig.isolateState].
  static List<McpEndpointSessions> endpointsOf(Router router) =>
      List.unmodifiable(_endpoints[router] ?? const <McpEndpointSessions>[]);
}

/// An endpoint of `router.mcp`: its `path`, whether it is `stateless`, and
/// the `sessionStore` it names (null: `MCP_SESSION_STORE`).
typedef McpEndpointSessions = ({
  String path,
  bool stateless,
  String? sessionStore,
});

/// The handler of `router.mcp`: the Streamable HTTP transport for one
/// server, of the 2026-07-28 specification and of 2025-11-25 and the
/// revisions before it.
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
    this.streamAfter,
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

  /// How long a call may send nothing before its answer becomes a stream, or
  /// [McpConfig.streamAfter]; [Duration.zero] for never.
  final Duration? streamAfter;

  static const Map<String, String> _noStore = {'cache-control': 'no-store'};

  /// Answers one request of the route.
  Future<Response> handle(Request request) async {
    final config = McpConfig.current;
    final version = sentVersion(request.headers);
    final modern = isModern(null, header: version);
    if (!_originAllowed(request.header('origin'), config)) {
      return _refuse(
        403,
        'Forbidden: the Origin is not allowed.',
        modern: modern,
      );
    }
    // GET and DELETE belong to sessions, which 2026-07-28 has none of.
    return switch (request.method.toUpperCase()) {
      'POST' => _post(request, config, version),
      'GET' when !modern => _get(request, config),
      'DELETE' when !modern => _delete(request, config),
      _ => Future.value(
        _refuse(
          405,
          'Method Not Allowed.',
          headers: modern ? const {'allow': 'POST'} : _allow,
          modern: modern,
        ),
      ),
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
    int? code,
    Map<String, String>? headers,
    bool modern = false,
  }) => Response.json(
    // 2026-07-28 leaves the codes from -32000 to -32019 to the past.
    modern
        ? modernError(
            null,
            McpError(code ?? McpErrorCode.invalidRequest, message),
          )
        : jsonRpcError(null, code ?? McpErrorCode.transportError, message),
    status: status,
    headers: <String, String>{..._noStore, ...?headers},
  );

  // --- POST --------------------------------------------------------------

  Future<Response> _post(
    Request request,
    McpConfig config,
    String? headerVersion,
  ) async {
    var modern = isModern(null, header: headerVersion);
    final acceptsJson = _accepts(request, 'application', 'json');
    final acceptsStream = _accepts(request, 'text', 'event-stream');
    if (!acceptsJson || (streaming && !acceptsStream)) {
      return _refuse(
        406,
        streaming
            ? 'Not Acceptable: the client must accept both application/json '
                  'and text/event-stream.'
            : 'Not Acceptable: the client must accept application/json.',
        modern: modern,
      );
    }
    final contentType = (request.headers.contentType ?? '').toLowerCase();
    if (contentType.split(';').first.trim() != 'application/json') {
      return _refuse(
        415,
        'Unsupported Media Type: the body must be application/json.',
        modern: modern,
      );
    }
    final limit = maxBodyBytes ?? config.maxBodyBytes;
    final current = request.maxBodyBytes;
    request.maxBodyBytes = current == null ? limit : min(current, limit);
    final List<int> bytes;
    try {
      bytes = await request.bytes();
    } on PayloadTooLargeHttpException {
      return _refuse(
        413,
        'Payload Too Large: at most $limit bytes.',
        modern: modern,
      );
    }
    if (jsonNestingOf(bytes, limit: config.maxJsonDepth) >
        config.maxJsonDepth) {
      return _refuse(
        400,
        'The JSON nests deeper than ${config.maxJsonDepth} levels.',
        code: McpErrorCode.invalidRequest,
        modern: modern,
      );
    }
    final Object? payload;
    try {
      payload = decodeUntrustedJson(bytes);
    } on FormatException {
      return _refuse(
        400,
        'Parse error',
        code: McpErrorCode.parseError,
        modern: modern,
      );
    }

    modern = modern || isModern(payload);
    if (modern) {
      try {
        if (payload is Map<String, Object?> &&
            payload['method'] is String &&
            !payload.containsKey('id')) {
          checkModernNotification(payload, headerVersion);
          return Response(status: 202, headers: Headers(_noStore));
        }
        checkModernRequest(payload, request.headers);
      } on McpError catch (error) {
        return Response.json(
          modernError(requestIdOf(payload), error),
          status: 400,
          headers: _noStore,
        );
      }
    }
    final isInitialize =
        !modern &&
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

    // The session: none for 2026-07-28, whatever Mcp-Session-Id says.
    final McpSession session;
    McpSessionStore? store;
    if (stateless || modern) {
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
    final early = <SseEvent>[];
    final firstNotification = Completer<void>();
    StreamController<Object?>? live;
    final wantsStream = streaming && acceptsStream && hasRequests;
    // A stream would end at once when the server drains, and the call with
    // it; waited for, it has the time that is left. And the route ends with a
    // stream: a transaction around it would commit what the call has written
    // so far. Asked here, not where a handler may have one of its own.
    final drain = Container.current.tryMake<DrainSignal>();
    final inTransaction = wantsStream && _inTransaction;
    bool drains() => drain?.isDraining ?? false;
    void notify(Map<String, Object?> message) {
      // Written here, where one without JSON is the handler's error: in the
      // stream it would end that, and the answer with it.
      final event = SseEvent(Response.encodeJson(message), event: 'message');
      final stream = live;
      if (stream != null) {
        if (!stream.isClosed) {
          stream.add(event);
        }
        return;
      }
      early.add(event);
      if (!firstNotification.isCompleted && !inTransaction && !drains()) {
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
              store!.flagCancel(sessionId, id, reason).catchError((
                Object error,
                StackTrace stackTrace,
              ) {
                Log.error(
                  'MCP request of ${server.name} could not be cancelled '
                  'in another isolate',
                  error: error,
                  stackTrace: stackTrace,
                );
              }),
            ),
      onRequest: store == null || sessionId == null || isInitialize
          ? null
          : (id, token) {
              var busy = false;
              // The same id twice in a batch: the later one has the name.
              timers.remove(jsonEncode(id))?.cancel();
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

    // Saves the session before the client is told, and asks again. What could
    // not be saved has failed; the calls beside it have run, and a client that
    // is told 503 sends them again: that is only for when none was asked, for
    // one that was cancelled has run and has no answer.
    Future<List<Map<String, Object?>>> settle(
      List<Map<String, Object?>> responses, {
      required bool streamed,
    }) async {
      try {
        await finish();
        return responses;
      } on Object catch (error, stackTrace) {
        final unsaved = <Object?>{};
        var othersRan = false;
        for (final message in payload is List<Object?> ? payload : [payload]) {
          switch (message) {
            case {'method': 'initialize' || 'logging/setLevel', 'id': final id}:
              unsaved.add(id);
            case {'method': _}: // A notification too.
              othersRan = true;
          }
        }
        // What has failed already has not changed the session.
        bool failsNow(Map<String, Object?> response) =>
            response.containsKey('result') && unsaved.contains(response['id']);
        if (!streamed && !othersRan && responses.every(failsNow)) {
          rethrow;
        }
        logFailure(server, error, stackTrace);
        return [
          for (final response in responses)
            failsNow(response) ? failureOf(response['id']) : response,
        ];
      }
    }

    final work = modern
        ? request.cancellation.run(
            () => server.handleMessage(payload, exchange),
          )
        : server.handleMessage(payload, exchange);
    if (!hasRequests) {
      await work;
      await finish();
      return Response(status: 202, headers: Headers(_noStore));
    }
    if (wantsStream) {
      final silence = Completer<void>();
      final after = streamAfter ?? config.streamAfter;
      // Where the timeout of the request stops the work
      // (HTTP_CANCEL_ON_TIMEOUT=enforce) it is waited for: a stream has none.
      final patience =
          modern &&
              after > Duration.zero &&
              CancellationToken.current?.remaining == null
          ? Timer(after, () {
              if (!inTransaction && !drains()) {
                silence.complete();
              }
            })
          : null;
      final streamed = await Future.any<bool>([
        // A notification may come right before the answer, and both be here
        // at once; or it was kept until now.
        work.then((_) => early.isNotEmpty && !drains()),
        firstNotification.future.then((_) => true),
        silence.future.then((_) => true),
      ]);
      patience?.cancel();
      if (streamed) {
        final controller = StreamController<Object?>(
          onCancel: () {
            // Before 2026-07-28 a disconnect is not a cancellation.
            if (modern && !(live?.isClosed ?? true)) {
              request.cancellation.cancel(
                drains()
                    ? 'The server is stopping.'
                    : 'The client closed the stream.',
              );
            }
          },
        );
        early.forEach(controller.add);
        live = controller;
        unawaited(
          work
              .then((responses) async {
                for (final response in await settle(
                  responses,
                  streamed: true,
                )) {
                  if (!controller.isClosed) {
                    controller.add(
                      SseEvent(
                        encodeAnswer(server, response),
                        event: 'message',
                      ),
                    );
                  }
                }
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
    final responses = await settle(await work, streamed: false);
    if (responses.isEmpty) {
      // Every request was cancelled: nothing to answer.
      return Response(status: 202, headers: Headers(_noStore));
    }
    final initialized =
        isInitialize && sessionId != null && responses.single['result'] != null;
    return Response.json(
      payload is List<Object?> ? responses : responses.single,
      status: modern ? _statusOf(responses.single) : 200,
      headers: <String, String>{
        ..._noStore,
        if (initialized) 'mcp-session-id': sessionId,
      },
    );
  }

  /// Whether a middleware has opened a transaction around the route, on any
  /// connection.
  static bool get _inTransaction =>
      Container.current
          .tryMake<DatabaseManager>()
          // ignore: invalid_use_of_internal_member (as daravel_payments does)
          ?.inAnyApplicationTransaction ??
      false;

  /// The status of [response] to a request of 2026-07-28. What a handler
  /// refuses is a 200: the endpoint and the method are there.
  static int _statusOf(Map<String, Object?> response) => switch (response) {
    _ when methodMissing[response] ?? false => 404,
    // The codes the specification keeps for itself.
    {'error': {'code': final int code}} when code <= -32020 && code >= -32099 =>
      400,
    _ => 200,
  };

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
    // Claimed first and counted then: a message that comes in between is one
    // of the older stream, which waits to hear where this one begins.
    var owner = McpSessionStore.newId();
    await store.claimStream(id, owner);
    final last = await store.lastEvent(id);
    final seen = int.tryParse(request.header('last-event-id') ?? '') ?? last;
    // A number that was not given yet: the store has lost the count, and all
    // that it has counted since is new to the client.
    final start = max(seen > last ? 0 : seen, max(0, last - store.replay));
    final claim = owner;
    owner = '$claim $start';
    // Unless a newer one still has claimed it by now.
    if (await store.streamOwner(id) == claim) {
      await store.claimStream(id, owner);
    }
    return Response.sse(
      _outbox(store, id, owner, start, config.streamPollInterval),
      endStreamWith: null,
      headers: _noStore,
    );
  }

  /// The messages queued for session [id] after event [start], polled every
  /// [interval] until the client goes, the session ends or a newer stream
  /// of the session takes over: what came before the newer one began is
  /// still sent here, and nothing after it.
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
    // The last message of this stream, once a newer one has begun.
    int? end;
    var unsaid = 0;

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
        final looks = ticks++ % 5 == 0;
        if (looks && await store.find(id) == null) {
          stop();
          return;
        }
        final known = end != null;
        final batch = await store.eventsAfter(
          id,
          cursor,
          skipGaps: gapPolls >= 3,
        );
        // Asked once they are read: a newer stream that has begun by now
        // sends them itself.
        if (!known && (looks || unsaid > 0 || batch.events.isNotEmpty)) {
          final current = await store.streamOwner(id);
          if (current != owner) {
            final parts = (current ?? '').split(' ');
            end = parts.length < 2 ? null : int.tryParse(parts[1]);
            if (end == null) {
              // It has not said yet where it begins; it may never.
              if (current != null && ++unsaid < 3) {
                return;
              }
              end = cursor;
            }
          }
        }
        final last = end;
        for (final (number, text) in batch.events) {
          if (stopped) {
            return;
          }
          if (last != null && number > last) {
            break;
          }
          controller.add(SseEvent(text, event: 'message', id: '$number'));
          cursor = number;
        }
        // Not before the end is reached: it may lie behind what had been read
        // when the newer stream was seen. What a look after that has not found
        // is not there.
        if (last != null && (cursor >= last || (known && batch.gap == null))) {
          stop();
          return;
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

  /// Whether [request]'s `Accept` takes [type]/[subtype]: the most specific
  /// of the ranges for it decides, and one with `q=0` is a no.
  static bool _accepts(Request request, String type, String subtype) {
    final ranges = <String, bool>{};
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
        ranges[media] = (ranges[media] ?? false) || !refused;
      }
    }
    return ranges['$type/$subtype'] ??
        ranges['$type/*'] ??
        ranges['*/*'] ??
        false;
  }
}
