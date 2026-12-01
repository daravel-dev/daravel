import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';

import '../foundation/application.dart';
import '../foundation/env.dart';
import '../foundation/shared_result.dart';
import '../logging/logger.dart';
import '../support/request_id.dart';
import 'buffered_web_socket.dart';
import 'exception_handler.dart';
import 'headers.dart';
import 'http_exceptions.dart';
import 'kernel.dart';
import 'request.dart';
import 'realtime.dart';
import 'response.dart';
import 'websocket_guard.dart';

/// Options for [Application.serve].
final class ServeOptions {
  /// Options for serving; the defaults come from `.env` through
  /// `ServeOptions.fromEnv`.
  const ServeOptions({
    this.host = '127.0.0.1',
    this.port = 8000,
    this.isolates = 1,
    this.shared = true,
    this.idleTimeout = const Duration(seconds: 60),
    this.shutdownTimeout = const Duration(seconds: 30),
    this.requestTimeout = const Duration(seconds: 30),
    this.handleSignals = true,
    this.readyTimeout = const Duration(seconds: 30),
    this.embedQueue = false,
    this.embedScheduler = false,
    this.maxInFlight,
    this.maxQueueDelay,
    this.maxBodyBytes = defaultMaxBodyBytes,
    this.accessLog = true,
  });

  /// The body limit a request starts with: [Request.defaultMaxBodyBytes]
  /// (50 MiB, the widest limit `BodyLimitsMiddleware` applies).
  static const int defaultMaxBodyBytes = Request.defaultMaxBodyBytes;

  /// Reads `APP_HOST` / `APP_PORT`, overridable by explicit arguments.
  ///
  /// Without `APP_PORT`, the `PORT` variable injected by Cloud Run, Railway,
  /// Render, Fly.io and Heroku is used, and the host then defaults to
  /// `0.0.0.0` so the platform can reach the server (`APP_HOST` still
  /// wins). Otherwise the defaults are `127.0.0.1:8000`.
  factory ServeOptions.fromEnv(
    Env env, {
    String? host,
    int? port,
    int? isolates,
    bool? embedQueue,
    bool? embedScheduler,
    int? maxInFlight,
    Duration? maxQueueDelay,
  }) {
    final platformPort = env.has('APP_PORT') ? null : env.maybeString('PORT');
    final platform = platformPort != null && int.tryParse(platformPort) != null;
    return ServeOptions(
      host: host ?? env.string('APP_HOST', platform ? '0.0.0.0' : '127.0.0.1'),
      port:
          port ??
          (platform ? int.parse(platformPort) : env.integer('APP_PORT', 8000)),
      isolates: isolates ?? env.integer('APP_ISOLATES', 1),
      shutdownTimeout: env.duration(
        'SHUTDOWN_TIMEOUT',
        const Duration(seconds: 30),
      ),
      requestTimeout: env.duration(
        'HTTP_REQUEST_TIMEOUT',
        const Duration(seconds: 30),
      ),
      idleTimeout: env.duration(
        'HTTP_IDLE_TIMEOUT',
        const Duration(seconds: 60),
      ),
      embedQueue: embedQueue ?? env.boolean('SERVER_EMBED_QUEUE'),
      embedScheduler: embedScheduler ?? env.boolean('SERVER_EMBED_SCHEDULER'),
      maxInFlight: maxInFlight == null
          ? _maxInFlightFromEnv(env)
          : maxInFlight == 0
          ? null
          : maxInFlight,
      maxQueueDelay: maxQueueDelay == null
          ? _maxQueueDelayFromEnv(env)
          : maxQueueDelay == Duration.zero
          ? null
          : maxQueueDelay,
      maxBodyBytes: _maxBodyFromEnv(env),
      accessLog: env.boolean('HTTP_ACCESS_LOG', true),
    );
  }

  /// `HTTP_MAX_BODY` in bytes: unset means [defaultMaxBodyBytes], `0` no
  /// limit.
  static int? _maxBodyFromEnv(Env env) {
    final value = env.integer('HTTP_MAX_BODY', defaultMaxBodyBytes);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_MAX_BODY',
        'must be a positive number of bytes, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// `HTTP_MAX_QUEUE_DELAY`: unset, empty or `0` means no limit.
  static Duration? _maxQueueDelayFromEnv(Env env) {
    final value = env.duration('HTTP_MAX_QUEUE_DELAY', Duration.zero);
    return value <= Duration.zero ? null : value;
  }

  /// `HTTP_MAX_IN_FLIGHT`: unset, empty or `0` means no limit.
  static int? _maxInFlightFromEnv(Env env) {
    final value = env.integer('HTTP_MAX_IN_FLIGHT', 0);
    if (value < 0) {
      throw ArgumentError.value(
        value,
        'HTTP_MAX_IN_FLIGHT',
        'must be a positive integer, or 0 for no limit',
      );
    }
    return value == 0 ? null : value;
  }

  /// The address listened on (`APP_HOST`, `127.0.0.1`).
  final String host;

  /// The port (`APP_PORT`, 8000).
  final int port;

  /// Number of HTTP worker isolates (`APP_ISOLATES`, `serve --isolates`).
  /// Above 1, `Application.serveWith` runs a supervisor + workers (ADR-004).
  final int isolates;

  /// Whether several isolates may listen on the port.
  final bool shared;

  /// How long a keep-alive connection may sit without a request before
  /// the server closes it (`HTTP_IDLE_TIMEOUT`, 60 s): the bound on idle
  /// sockets a client opens and never uses, between requests. Within a
  /// request the handler is bounded by [requestTimeout], and a body the
  /// application does not read is not waited for (see
  /// [ServerEngine.unreadBodyDrainLimit]).
  final Duration idleTimeout;

  /// How long shutdown waits for requests in progress (`SHUTDOWN_TIMEOUT`).
  final Duration shutdownTimeout;

  /// Default handler timeout (routes may override with `RouteEntry.timeout`);
  /// `null` disables it.
  final Duration? requestTimeout;

  /// Whether this engine installs SIGINT/SIGTERM handlers (workers under a
  /// supervisor leave signals to the supervisor).
  final bool handleSignals;

  /// How long the supervisor waits for every worker to bind.
  final Duration readyTimeout;

  /// Runs a queue worker in its own isolate next to the HTTP workers
  /// (`serve --embed-queue`, `SERVER_EMBED_QUEUE`).
  final bool embedQueue;

  /// Runs the scheduler in its own isolate, so no cron entry is needed
  /// (`serve --embed-scheduler`, `SERVER_EMBED_SCHEDULER`).
  final bool embedScheduler;

  /// Load shedding (`HTTP_MAX_IN_FLIGHT`, `serve --max-in-flight`): the
  /// most requests one worker isolate handles at once. Beyond it a request
  /// is refused at once with `503 Service Unavailable` and `Retry-After: 1`,
  /// before routing, middleware or a request scope run, so an overloaded
  /// worker fails fast instead of queueing until every client times out.
  /// The health probes are never refused. `null` (the default) sets no
  /// limit. Under a supervisor the limit is per worker, so the server
  /// takes up to `APP_ISOLATES × HTTP_MAX_IN_FLIGHT` requests at once.
  final int? maxInFlight;

  /// Load shedding by event-loop lag (`HTTP_MAX_QUEUE_DELAY`,
  /// `serve --max-queue-delay`): a timer measures how late the worker's
  /// event loop runs it, which is how long a request has been waiting in
  /// the socket and event queues before the engine even sees it. Above this
  /// delay requests are refused with `503` like [maxInFlight]. This is the
  /// limit that catches synchronous work: a handler that only touches
  /// SQLite or the CPU finishes within one event-loop turn, so it never
  /// counts as in flight, and the queue in front of it is invisible to
  /// [maxInFlight]. `null` (the default) turns it off.
  final Duration? maxQueueDelay;

  /// The body limit every request starts with (`HTTP_MAX_BODY`, 50 MiB):
  /// a declared `Content-Length` above it is refused with `413` before
  /// the body is read, and a body that grows past it while read is cut
  /// off. `BodyLimitsMiddleware` only lowers it per content type (a limit
  /// of the middleware above this one has no effect); `RouteEntry.bodyLimit`
  /// replaces it for its route and may be larger. Without them an
  /// application still never buffers an unbounded body in memory. `null`
  /// (`HTTP_MAX_BODY=0`) sets no limit.
  final int? maxBodyBytes;

  /// Whether every request is logged at `info` when it ends (method, path,
  /// status, time; `HTTP_ACCESS_LOG`, on by default). Turn it off when a
  /// proxy in front already writes an access log: the line costs CPU per
  /// request, and `LOG_LEVEL=notice` would hide application `info` logs
  /// too.
  final bool accessLog;
}

/// Why a production server with one HTTP isolate on a machine with several
/// cores may be undersized, or `null` when it is not the case: one isolate
/// runs one CPU-bound request at a time, so heavy endpoints stop scaling
/// with concurrency. `serve` logs it and `dartisan doctor` reports it.
String? isolateSizingAdvice({
  required bool production,
  required int isolates,
  int? processors,
}) {
  final cores = processors ?? Platform.numberOfProcessors;
  if (!production || isolates != 1 || cores <= 1) {
    return null;
  }
  return 'APP_ISOLATES=1 on $cores cores: one isolate serves one CPU-bound '
      'request at a time. Set APP_ISOLATES to about the number of cores '
      '(Deployment guide, "Concurrency"), after moving state kept in '
      'statics to a shared store, since each isolate has its own memory: '
      "RateLimiter for limits, Cache.store('process') for short-lived "
      'values on one machine, the database or Redis cache for what must '
      'survive a restart (revoked tokens). Keep 1 when instances are '
      'scaled out instead.';
}

/// Binds the `dart:io` server, wraps every request in a request scope and
/// performs graceful shutdown on `SIGINT` (and `SIGTERM` outside Windows).
final class ServerEngine {
  /// A server for [app] with [options], dispatching through [kernel].
  ServerEngine(
    this.app,
    this.options, {
    required this.kernel,
    required this.logger,
    this.prepare,
    this.onShed,
    this.onWriteFailure,
    this.onUncaughtError,
  });

  /// The application served.
  final Application app;

  /// How it is served.
  final ServeOptions options;

  /// The HTTP kernel.
  final HttpKernel kernel;

  /// Logs the server's life.
  final Logger logger;

  /// Runs inside each request's scope before the kernel (as
  /// `Application.handle`'s `prepare`); the testing toolkit uses it to
  /// authenticate socket requests (`actingAs`).
  final FutureOr<void> Function(Request request)? prepare;

  /// Called for every request refused by load shedding (the application
  /// counts them in `http_requests_shed_total`).
  final void Function()? onShed;

  /// Called for every response that could not be written whole (the
  /// application counts them in `http_response_write_failures_total`).
  final void Function()? onWriteFailure;

  /// Called for every error the server's zone was handed (the application
  /// counts them in `http_server_uncaught_errors_total`).
  final void Function()? onUncaughtError;

  HttpServer? _server;

  /// The listening address as `host:port`, for a request without `Host`
  /// (HTTP/1.0): what [Request.fromHttpRequest] puts in its URI then.
  String _listenerAuthority = 'localhost';

  /// Once per isolate, however many servers it runs: a client cannot fill
  /// the log with it. The message carries no header value.
  static bool _forwardingWarned = false;

  /// Says once that a request carried `X-Forwarded-Proto` or
  /// `X-Forwarded-Host` that no trusted proxy applied: behind a proxy the
  /// application then sees the scheme and host the proxy connected with,
  /// not the client's, until `TrustProxiesMiddleware` trusts that proxy.
  void _warnUntrustedForwarding(Request request) {
    if (_forwardingWarned || request.isFromTrustedProxy) {
      return;
    }
    final headers = request.headers;
    if (headers.first('x-forwarded-proto') == null &&
        headers.first('x-forwarded-host') == null) {
      return;
    }
    _forwardingWarned = true;
    logger.warning(
      'A request from ${request.remoteAddress} carried X-Forwarded-Proto or '
      'X-Forwarded-Host, and no trusted proxy applied them: its scheme and '
      'host come from the request line, the Host header and the listener. '
      'Behind a proxy, trust it with TrustProxiesMiddleware(proxies: [...]). '
      'Said once per server.',
    );
  }

  final Completer<void> _done = Completer<void>();
  final List<StreamSubscription<ProcessSignal>> _signals =
      <StreamSubscription<ProcessSignal>>[];
  bool _stopping = false;
  int _inFlight = 0;
  int _shed = 0;
  int _lastShedLogMs = -1;
  int _writeFailures = 0;
  int _uncaughtErrors = 0;
  int _uncaughtUnlogged = 0;

  /// The time since the last line of the server's zone, by a clock that
  /// only goes forward; it does not run before the first line.
  final Stopwatch _uncaughtLogClock = Stopwatch();

  /// The zone the server listens in, where `dart:io` completes the end of
  /// each response; requests run in error zones of their own.
  Zone _zone = Zone.root;
  late final Set<String> _neverShed = _healthPaths();
  Timer? _lagTimer;
  final Stopwatch _lagClock = Stopwatch();
  int _lagExpectedUs = 0;
  int _lagUs = 0;
  int _lagBusyUs = 0;

  /// How often the lag timer runs; the measured lag is at least this
  /// coarse, so the smallest useful [ServeOptions.maxQueueDelay] is a few
  /// ticks. The timer runs only while requests are being handled and for
  /// [lagIdleStop] after the last one, so an idle isolate does not wake up
  /// for it. An upgraded WebSocket holds no slot and does not keep it
  /// running; a response still being written (a long streamed response)
  /// does.
  static const Duration lagTick = Duration(milliseconds: 5);

  /// How long the engine must have been idle (nothing in flight) before the
  /// lag timer stops itself, which it does not do while the measured lag is
  /// over [ServeOptions.maxQueueDelay]. Not at once: a burst of synchronous requests is
  /// handled one after another and the in-flight count can touch zero
  /// between two of them, which must not reset the measured lag.
  static const Duration lagIdleStop = Duration(seconds: 1);

  /// Whether the lag timer is running: only with
  /// [ServeOptions.maxQueueDelay], from the first accepted request until the
  /// engine has been idle for [lagIdleStop].
  bool get lagTimerActive => _lagTimer != null;

  /// Requests this engine is handling right now (open WebSockets are not
  /// counted once upgraded; see [openWebSockets]).
  int get inFlight => _inFlight;

  /// Requests refused with 503 because [ServeOptions.maxInFlight] or
  /// [ServeOptions.maxQueueDelay] was reached.
  int get shedRequests => _shed;

  /// Responses that could not be written whole: a body that did not match
  /// its declared length, a source that failed, a response that could not
  /// be ended. Each is logged (`Failed to write response`), its request is
  /// terminated as any other and its connection is closed.
  int get writeFailures => _writeFailures;

  /// Errors nothing in the server's zone caught (see [start]). Each is
  /// counted. They are logged at `error` (`Uncaught error in the server's
  /// zone`, with the stack trace and the text a failed write is logged
  /// with), one line a second at most, which says how many more came
  /// since the last line.
  int get uncaughtErrors => _uncaughtErrors;

  /// The zone the server runs in, for a test that hands it an error.
  @visibleForTesting
  Zone get zone => _zone;

  /// The event loop's current lag: how late the last lag tick ran, smoothed
  /// over the last few ticks, or how overdue the next tick already is when
  /// that is more. Zero without [ServeOptions.maxQueueDelay], and zero while
  /// the lag timer is stopped (it runs only while requests are being handled
  /// and for [lagIdleStop] after the last one; see [lagTick]).
  Duration get queueDelay => Duration(microseconds: _currentLagUs());

  /// Requests queued behind synchronous work reach [_handle] before the late
  /// tick has run and updated the average, so a tick overdue right now
  /// counts as lag already.
  int _currentLagUs() {
    if (_lagTimer == null) {
      // Stopped, by idleness or by stop(): nothing is measured, and the
      // next start measures from zero.
      return 0;
    }
    final overdue = _lagClock.elapsedMicroseconds - _lagExpectedUs;
    return overdue > _lagUs ? overdue : _lagUs;
  }

  void _startLagTimer() {
    if (options.maxQueueDelay == null || _lagTimer != null || _stopping) {
      return;
    }
    _lagClock.start();
    // The stopwatch may have run for a long time: an idle gap is not lag.
    final start = _lagClock.elapsedMicroseconds;
    _lagUs = 0;
    _lagExpectedUs = start + lagTick.inMicroseconds;
    _lagBusyUs = start;
    final limitUs = options.maxQueueDelay!.inMicroseconds;
    _lagTimer = Timer.periodic(lagTick, (timer) {
      final now = _lagClock.elapsedMicroseconds;
      final late = (now - _lagExpectedUs).clamp(0, 1 << 40);
      // A short moving average: a single late tick (a GC pause) does not
      // shed, a saturated loop does within a few ticks.
      _lagUs = (_lagUs * 3 + late) ~/ 4;
      _lagExpectedUs = now + lagTick.inMicroseconds;
      if (_inFlight == 0 &&
          now - _lagBusyUs >= lagIdleStop.inMicroseconds &&
          _lagUs <= limitUs) {
        // Not while the loop is behind: work that blocked it without a
        // request in flight still sheds the requests queued behind it.
        timer.cancel();
        _lagTimer = null;
      }
    });
  }

  /// A request took or gave back its slot: [lagIdleStop] counts from the
  /// last such moment, also for a request that comes and goes between two
  /// ticks.
  void _markLagBusy() {
    if (_lagTimer != null) {
      _lagBusyUs = _lagClock.elapsedMicroseconds;
    }
  }

  /// Completes once the server has stopped.
  Future<void> get done => _done.future;

  Set<String> _healthPaths() {
    final health = app.healthPath;
    if (health == null) {
      return const <String>{};
    }
    return <String>{health, '${health == '/' ? '' : health}/ready'};
  }

  /// Whether [httpRequest] must be refused: the limit is reached and the
  /// path is not a health probe (a liveness probe that fails under load
  /// would get the worker restarted, which is the opposite of help).
  bool _mustShed(HttpRequest httpRequest) {
    final limit = options.maxInFlight;
    final delay = options.maxQueueDelay;
    final overloaded =
        (limit != null && _inFlight >= limit) ||
        (delay != null && _currentLagUs() > delay.inMicroseconds);
    return overloaded && !_neverShed.contains(httpRequest.uri.path);
  }

  /// The largest unread request body the server waits for, and throws
  /// away, before it answers, so the connection can stay open for the
  /// next request (Go's `net/http` reads up to the same 256 KiB). A larger
  /// or chunked body is not waited for: the response goes out at once and
  /// the connection is closed after it.
  static const int unreadBodyDrainLimit = 256 * 1024;

  /// How long the server waits for an unread body within
  /// [unreadBodyDrainLimit] before it answers anyway and closes the
  /// connection (never longer than [ServeOptions.requestTimeout]).
  static const Duration unreadBodyDrainTimeout = Duration(seconds: 1);

  /// How long a connection closed under a client still sending its body
  /// keeps reading (and throwing away) what arrives after the response,
  /// so the client reads the response before the connection goes.
  static const Duration _linger = Duration(seconds: 1);

  /// Takes the body of [httpRequest] off `dart:io` and throws it away, or
  /// returns `null` for a request without a body.
  ///
  /// Without a listener, `dart:io` reads the whole declared body before it
  /// writes the response headers, with no timeout: a client that sends its
  /// body slowly, or never, held the response and its in-flight slot for as
  /// long as it kept the socket open, and a `413` refusing a declared
  /// gigabyte was sent only after the gigabyte (#144). With one, the
  /// response goes out at once.
  static _DiscardedBody? _discardBody(HttpRequest httpRequest) {
    if (httpRequest.contentLength == 0) {
      return null;
    }
    final body = _DiscardedBody();
    try {
      httpRequest.listen(
        null,
        onError: (Object _) => body._end(),
        onDone: body._end,
      );
    } on StateError {
      return null; // Already listened to.
    }
    return body;
  }

  /// Before answering a request whose body nothing read: waits for a small
  /// body to arrive, briefly, to keep the connection (see [_discardBody]).
  Future<_DiscardedBody?> _settleUnreadBody(HttpRequest httpRequest) async {
    final body = _discardBody(httpRequest);
    final declared = httpRequest.contentLength;
    if (body == null || declared < 0 || declared > unreadBodyDrainLimit) {
      return body;
    }
    final requestTimeout = options.requestTimeout;
    final wait =
        requestTimeout != null && requestTimeout < unreadBodyDrainTimeout
        ? requestTimeout
        : unreadBodyDrainTimeout;
    await body.arrival.timeout(wait, onTimeout: () {});
    return body;
  }

  /// Writes [response] to a client that may still be sending a body the
  /// server will not read, and closes the connection after it.
  ///
  /// Left to `dart:io`, the socket would be destroyed right after the
  /// response, and the body bytes still arriving would make the server's
  /// system answer with a reset, which can discard the response before the
  /// client reads it. As Go's `net/http` and nginx do, the connection is
  /// half-closed after the response instead and keeps reading what arrives
  /// for up to [_linger]. Only for a response held in memory; a streamed
  /// one goes out through [Response.writeTo].
  ///
  /// The detached socket belongs to the zone the server accepts in, and
  /// so do the futures of its end: all of this runs in that zone, and its
  /// outcome is handed to the caller's (see [Response.writeTo]).
  Future<void> _writeClosing(HttpRequest httpRequest, Response response) =>
      _zone
          .run(
            () =>
                SharedResult<void>(() => _writeDetached(httpRequest, response)),
          )
          .value;

  static Future<void> _writeDetached(
    HttpRequest httpRequest,
    Response response,
  ) async {
    // Closed by detachSocket below.
    // ignore: close_sinks
    final out = httpRequest.response;
    out.statusCode = response.status;
    for (final entry in response.headers.entries) {
      if (entry.key == 'content-length') {
        continue;
      }
      out.headers.removeAll(entry.key);
      for (final value in entry.value) {
        out.headers.add(entry.key, value);
      }
    }
    out.persistentConnection = false;
    final status = response.status;
    final allowsBody = status >= 200 && status != 204 && status != 304;
    var payload = const <int>[];
    switch (response.body) {
      case EmptyBody():
        if (allowsBody) {
          out.contentLength = response.contentLengthOverride ?? 0;
        }
      case BytesBody(:final bytes):
        if (allowsBody) {
          out.contentLength = bytes.length;
          payload = bytes;
        }
      case StreamBody():
        throw StateError('A streamed response is written by writeTo.');
    }
    if (httpRequest.method == 'HEAD') {
      payload = const <int>[];
    }
    final socket = await out.detachSocket();
    final closed = Completer<void>();
    void end() {
      if (!closed.isCompleted) {
        closed.complete();
      }
    }

    socket.listen(
      null,
      onError: (Object _) => end(),
      onDone: end,
      cancelOnError: true,
    );
    socket.add(payload);
    // Sends the response and then FIN; reading continues.
    unawaited(socket.close().catchError((Object _) => end()));
    unawaited(
      closed.future
          .timeout(_linger, onTimeout: () {})
          .whenComplete(socket.destroy),
    );
  }

  /// Answers `503` without routing, scope or body read. A body-less
  /// request (most `GET`s) keeps its keep-alive connection, which costs the
  /// server less than a reconnect; one with a body is answered without
  /// waiting for it, and its connection is closed after the answer, so a
  /// client streaming into an overloaded worker is not kept.
  void _shedRequest(HttpRequest httpRequest) {
    final body = _discardBody(httpRequest);
    _shed++;
    onShed?.call();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastShedLogMs >= 1000) {
      _lastShedLogMs = now;
      final limit = options.maxInFlight;
      final reason = limit != null && _inFlight >= limit
          ? '$limit requests in flight'
          : 'event loop '
                '${(_currentLagUs() / 1000).toStringAsFixed(0)}ms behind';
      logger.warning(
        'Load shedding: $reason; refused '
        '${httpRequest.method} ${httpRequest.uri.path} with 503 '
        '($_shed refused so far).',
      );
    }
    if (body != null) {
      final refusal = Response(
        status: HttpStatus.serviceUnavailable,
        headers: Headers(const <String, Object>{
          'content-type': 'application/json',
          'retry-after': '1',
          'cache-control': 'no-store',
        }),
        body: BytesBody(utf8.encode('{"message":"Service Unavailable"}')),
      );
      unawaited(
        _writeClosing(httpRequest, refusal).catchError((Object _) {
          // Client gone.
        }),
      );
      return;
    }
    final response = httpRequest.response
      ..statusCode = HttpStatus.serviceUnavailable
      ..headers.contentType = ContentType.json
      ..headers.set(HttpHeaders.retryAfterHeader, '1')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.write('{"message":"Service Unavailable"}');
    unawaited(
      response.close().catchError((Object _) {
        // Client gone.
      }),
    );
  }

  /// The bound port (useful when `port: 0` was requested).
  int? get port => _server?.port;

  /// Binds and starts listening.
  ///
  /// The server runs in an error zone of its own, the requests in error
  /// zones inside it, which report their own errors as before. An error
  /// nothing in the server's zone caught is logged, counted
  /// ([uncaughtErrors]), and the server goes on serving. An
  /// [OutOfMemoryError] or a [StackOverflowError] is counted and handed on
  /// to the zone around the server's, where it ends the isolate: its text
  /// is then on the error output, and its line is in the log when the
  /// isolate lives long enough to write it. A failure to bind is thrown
  /// here, to the caller.
  Future<void> start() {
    // Made outside that zone, where the caller is: a future hands its
    // error to the listeners of its own error zone only.
    final started = Completer<void>();
    runZonedGuarded(() {
      unawaited(
        _start().then<void>(
          (_) => started.complete(),
          onError: started.completeError,
        ),
      );
    }, _uncaught);
    return started.future;
  }

  void _uncaught(Object error, StackTrace stackTrace) {
    _uncaughtErrors++;
    final fatal = error is OutOfMemoryError || error is StackOverflowError;
    // The report runs in a zone of its own, which drops what it throws or
    // leaves behind (a log handler that fails): nothing of it is handed
    // to the zone around the server's, and nothing reports it.
    runZonedGuarded(() {
      onUncaughtError?.call();
      if (!fatal &&
          _uncaughtLogClock.isRunning &&
          _uncaughtLogClock.elapsedMilliseconds < 1000) {
        _uncaughtUnlogged++;
        return;
      }
      _uncaughtLogClock
        ..reset()
        ..start();
      final unlogged = _uncaughtUnlogged;
      _uncaughtUnlogged = 0;
      logger.error(
        "Uncaught error in the server's zone: "
        '${writeFailureText(error)}'
        '${unlogged == 0 ? '' : ' ($unlogged more since the last line)'}',
        stackTrace: stackTrace,
      );
    }, (Object _, StackTrace _) {});
    if (fatal) {
      // Not a state to go on serving in: handed on to the zone around the
      // server's, as an error outside the server's zone is.
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<void> _start() async {
    if (_server != null) {
      throw StateError('ServerEngine is already running.');
    }
    final server = await HttpServer.bind(
      options.host,
      options.port,
      shared: options.shared,
    );
    server.idleTimeout = options.idleTimeout;
    // dart:io starts every response from these defaults (X-Frame-Options:
    // SAMEORIGIN, ...) and shares their value lists, so adding to a response
    // header appended to the server's defaults: values piled up across
    // requests. Daravel's middleware sets these headers itself.
    server.defaultResponseHeaders.clear();
    kernel.defaultTimeout = options.requestTimeout;
    _server = server;
    final address = server.address;
    _listenerAuthority = address.type == InternetAddressType.IPv6
        ? '[${address.host}]:${server.port}'
        : '${address.host}:${server.port}';
    if (options.handleSignals) {
      _installSignalHandlers();
    }
    logger.info(
      'Daravel server listening on http://${options.host}:${server.port}',
    );
    _zone = Zone.current;
    server.listen(
      _handle,
      onError: (Object error, StackTrace stackTrace) => logger.error(
        'HTTP server error',
        error: error,
        stackTrace: stackTrace,
      ),
      onDone: () {
        if (!_done.isCompleted) {
          _done.complete();
        }
      },
    );
  }

  final Set<WebSocket> _sockets = <WebSocket>{};

  /// The guard of each upgraded socket ([_upgrade]), handed the
  /// BufferedWebSocket over it in [_session], which is what closes the
  /// connection once the application's frames flow.
  final Expando<WebSocketGuard> _guards = Expando<WebSocketGuard>('guard');

  /// Open WebSocket connections on this engine.
  int get openWebSockets => _sockets.length;

  /// What upgrades a WebSocket request in place of
  /// [WebSocketTransformer.upgrade], for deterministic failure tests.
  @visibleForTesting
  static Future<WebSocket> Function(
    HttpRequest request, {
    CompressionOptions compression,
    int? maxPayloadLength,
  })?
  webSocketUpgradeOverride;

  /// The 400 a handshake that cannot be upgraded gets
  /// ([_refuseHandshake]), as `kernel.terminate` sees it.
  static Response get _handshakeRefused =>
      Response.text('Bad Request', status: 400);

  /// Reads whether [raw] asks for one valid WebSocket handshake.
  static _UpgradeAsk _upgradeAsk(HttpRequest raw, Request request) {
    if (!isWebSocketUpgrade(request)) {
      return _UpgradeAsk.none;
    }
    try {
      return WebSocketTransformer.isUpgradeRequest(raw)
          ? _UpgradeAsk.upgrade
          : _UpgradeAsk.none;
    } on Object {
      return _UpgradeAsk.malformed;
    }
  }

  /// Upgrades [httpRequest], or returns the 400 seen by termination.
  Future<({WebSocket? socket, Response? answered})> _upgrade(
    HttpRequest httpRequest,
    Request request,
    Response response,
    String id,
  ) async {
    if (_upgradeAsk(httpRequest, request) == _UpgradeAsk.malformed) {
      logger.warning(
        'WebSocket handshake refused for request $id: its headers do not '
        'read as one handshake',
        <String, Object?>{'request_id': id},
      );
      await _refuseHandshake(httpRequest);
      return (socket: null, answered: _handshakeRefused);
    }
    // The server reads the frames itself (WebSocketGuard): a message is
    // limited as a whole, fragments are assembled before the WebSocket
    // reads them, control frames are rate limited, and what waits to be
    // written (PONGs included) is counted.
    final guard = WebSocketGuard(
      WebSocketGuardLimits(
        maxMessageBytes: response.webSocketMaxPayloadBytes,
        maxBufferedBytes: response.webSocketMaxBufferedBytes,
        assembleTimeout: response.webSocketAssembleTimeout,
        controlFrameBurst: response.webSocketControlFrameBurst,
        controlFramesPerSecond: response.webSocketControlFramesPerSecond,
      ),
      onViolation: (code, reason) => logger.warning(
        'WebSocket closed ($code): $reason',
        <String, Object?>{'request_id': id},
      ),
      onSlowClient: () {
        app.container.tryMake<SlowClients>()?.record(SlowClients.webSocket);
        logger.warning(
          'WebSocket closed: the client read too slowly '
          '(more than ${response.webSocketMaxBufferedBytes} bytes waiting '
          'to be written)',
          <String, Object?>{'request_id': id},
        );
      },
    );
    try {
      final socket =
          await (webSocketUpgradeOverride ?? WebSocketTransformer.upgrade)(
            guard.wrap(httpRequest),
            compression: response.webSocketCompression
                ? CompressionOptions.compressionDefault
                : CompressionOptions.compressionOff,
            // With the guard's assembly, the limit of a whole message (and
            // of what a compressed one inflates to).
            maxPayloadLength: response.webSocketMaxPayloadBytes,
          );
      guard.attach(socket);
      _guards[socket] = guard;
      return (socket: socket, answered: null);
    } catch (error) {
      logger.warning(
        'WebSocket upgrade failed for request $id: $error',
        <String, Object?>{'request_id': id},
      );
      if (guard.detached) {
        guard.abort();
      } else {
        await _refuseHandshake(httpRequest);
      }
      return (socket: null, answered: _handshakeRefused);
    }
  }

  static const List<String> _handshakeHeaders = [
    'upgrade',
    'sec-websocket-accept',
    'sec-websocket-extensions',
    'sec-websocket-protocol',
  ];

  /// Answers a handshake refusal with 400 and closes the connection.
  Future<void> _refuseHandshake(HttpRequest httpRequest) async {
    try {
      final response = httpRequest.response;
      for (final name in _handshakeHeaders) {
        response.headers.removeAll(name);
      }
      response
        ..statusCode = HttpStatus.badRequest
        ..persistentConnection = false
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..headers.contentType = ContentType.text
        ..write('Bad Request');
      // Ended in the server's zone: see [Response.writeTo].
      await _zone.run(() => SharedResult<void>(response.close)).value;
    } on Object {
      // The response was already sent, or the connection is gone.
    }
  }

  /// Runs [handler] in the request's scope until [socket] closes. It holds
  /// no [HttpRequest]: an idle connection keeps only what it needs.
  Future<void> _session(
    WebSocket upgraded,
    Request request,
    Response response,
    WebSocketHandler handler,
    String id,
  ) async {
    // Frames wait in a counted queue: a client that reads too slowly is
    // closed instead of growing the heap (BufferedWebSocket).
    final slowClients = app.container.tryMake<SlowClients>();
    final socket = BufferedWebSocket(
      upgraded,
      maxBufferedBytes: response.webSocketMaxBufferedBytes,
      slowClientCode: response.webSocketSlowClientCode,
      onSlowClient: () {
        slowClients?.record(SlowClients.webSocket);
        logger.warning(
          'WebSocket closed: the client read too slowly '
          '(more than ${response.webSocketMaxBufferedBytes} bytes waiting)',
          <String, Object?>{'request_id': id},
        );
      },
    );
    _guards[upgraded]?.attach(socket);
    _sockets.add(socket);
    logger.info(
      '${request.method} ${request.path} 101 (WebSocket)',
      <String, Object?>{'request_id': id},
    );
    try {
      await handler(socket, request);
      // A handler that returned without listening may still listen later
      // (once its async setup is done). If nothing has listened after
      // [_lateListen], what the client sends is read here and dropped, so
      // its close or its going away ends the session; a listen after that
      // takes the reading over. Not when the socket is closing or closed
      // (its close reads the client's answer itself).
      final takeOver = Timer(_lateListen, () {
        if (socket.readyState == WebSocket.open && !socket.isListened) {
          try {
            socket.drainUnlistened();
          } on StateError {
            // A last fence: the stream was read without going through this
            // socket (none of the server's paths does that), so it is read
            // already and nothing is left to do.
          }
        }
      });
      try {
        await socket.done;
      } finally {
        // Also when `done` fails: the timer is not left behind.
        takeOver.cancel();
      }
    } catch (error, stackTrace) {
      logger.error(
        'WebSocket handler failed for request $id',
        error: error,
        stackTrace: stackTrace,
        context: <String, Object?>{'request_id': id},
      );
      await socket.close(WebSocketStatus.internalServerError);
    } finally {
      _sockets.remove(socket);
      await kernel.terminate(request, response);
    }
  }

  /// What a failed write is logged with: the type of [error] and the first
  /// line of its text, [writeFailureTextLength] characters at most. Never
  /// the whole text: `dart:io` quotes in it what it did not take, the chunk
  /// that went past a declared length (`... expected 1024. [<the chunk>]`)
  /// or a header value (`... field value: "<the value>"`), which are parts
  /// of the response, and it ends an `HttpException` with the URL of the
  /// request or of an upstream (`, uri = ...`), whose query may hold a
  /// signature or a token. The text ends before each of them.
  @visibleForTesting
  static String writeFailureText(Object error) {
    var text = '$error';
    for (final (said, quote) in const [
      ('Content size exceeds', '['),
      ('Invalid HTTP header field value', ': "'),
      ('', ', uri = '),
    ]) {
      final quoted = text.indexOf(quote, text.indexOf(said) + 1);
      if (text.contains(said) && quoted >= 0) {
        text = text.substring(0, quoted).trimRight();
      }
    }
    final line = text.indexOf('\n');
    if (line >= 0) {
      text = text.substring(0, line);
    }
    if (text.length > writeFailureTextLength) {
      text = '${text.substring(0, writeFailureTextLength)}…';
    }
    final type = '${error.runtimeType}';
    return text.startsWith(type) ? text : '$type: $text';
  }

  /// The most characters of an error's text a failed write is logged with.
  static const int writeFailureTextLength = 200;

  /// Stops accepting connections, lets in-flight requests finish (up to
  /// [ServeOptions.shutdownTimeout]) and completes [done].
  Future<void> stop({bool force = false}) async {
    if (_stopping) {
      return done;
    }
    _stopping = true;
    app.markDraining();
    _lagTimer?.cancel();
    _lagTimer = null;
    for (final subscription in _signals) {
      await subscription.cancel();
    }
    _signals.clear();
    // Open WebSockets would hold the shutdown until its timeout: tell
    // clients the server is going away so they reconnect elsewhere.
    for (final socket in _sockets.toList()) {
      unawaited(
        socket.close(WebSocketStatus.goingAway, 'Server shutting down'),
      );
    }
    final server = _server;
    if (server != null) {
      try {
        try {
          await Future<void>(() async {
            await server.close(force: force);
          }).timeout(options.shutdownTimeout);
        } on TimeoutException {
          logger.warning(
            'Shutdown timeout reached; closing remaining connections.',
          );
          await server.close(force: true);
        }
      } catch (error, stackTrace) {
        logger.error(
          'Error while closing server',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  /// How long a `router.ws` handler that returned without listening has to
  /// listen before the server reads (and drops) what its client sends.
  static const Duration _lateListen = Duration(seconds: 5);
  void _installSignalHandlers() {
    _signals.add(
      ProcessSignal.sigint.watch().listen((_) => _onSignal('SIGINT')),
    );
    if (!Platform.isWindows) {
      _signals.add(
        ProcessSignal.sigterm.watch().listen((_) => _onSignal('SIGTERM')),
      );
    }
  }

  void _onSignal(String name) {
    logger.info('Received $name, shutting down gracefully...');
    unawaited(stop());
  }

  /// Answers a request that could not be turned into a [Request] (see
  /// [Request.fromHttpRequest]) with its [HttpException] status, or 400, and
  /// closes the connection: nothing of it was read or trusted.
  void _rejectMalformed(HttpRequest httpRequest, String id, Object error) {
    _discardBody(httpRequest);
    final status = error is HttpException
        ? error.status
        : HttpStatus.badRequest;
    final message = error is HttpException && status < 500
        ? error.message
        : 'Bad Request';
    logger.warning(
      'Malformed request refused with $status: $error',
      <String, Object?>{'request_id': id},
    );
    try {
      final response = httpRequest.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.connectionHeader, 'close')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.write(jsonEncode(<String, Object?>{'message': message}));
      unawaited(
        response.close().catchError((Object _) {
          // Client gone.
        }),
      );
    } on Object {
      // Headers already sent or the socket is gone: nothing left to do.
    }
  }

  void _handle(HttpRequest httpRequest) {
    if (_mustShed(httpRequest)) {
      _shedRequest(httpRequest);
      return;
    }
    // The slot is held until the response is written and terminate() has
    // run (deferred work runs on this worker's event loop too), or until a
    // WebSocket upgrade: a session can last hours and holds a socket, not a
    // slot (see [openWebSockets]). Released exactly once on every path.
    _inFlight++;
    _startLagTimer();
    _markLagBusy();
    var released = false;
    void release() {
      if (!released) {
        released = true;
        _inFlight--;
        _markLagBusy();
      }
    }

    final stopwatch = Stopwatch()..start();
    final id = RequestId.generate();
    final Request request;
    try {
      // The listener is plain TCP (GracefulServerSocket): TLS ends in front
      // of it, and only a trusted proxy may say otherwise.
      request = Request.fromHttpRequest(
        httpRequest,
        id: id,
        listenerAuthority: _listenerAuthority,
      );
    } on Object catch (error) {
      // This runs inside the server's listen callback: an error thrown here
      // is uncaught and ends the isolate (the whole process with one
      // isolate, a worker under a supervisor). A request dart:io accepted
      // but the engine cannot represent is a client error: answer it.
      release();
      _rejectMalformed(httpRequest, id, error);
      return;
    }
    request.maxBodyBytes = options.maxBodyBytes;
    // The closure below lives as long as a WebSocket does: it lets go of
    // the HTTP request once the socket has taken over.
    HttpRequest? raw = httpRequest;

    unawaited(
      app.container
          .runScoped<void>(
            'request',
            (scope) async {
              var bodyDetached = false;
              try {
                scope.put<Request>(request);
                Response response;
                try {
                  await prepare?.call(request);
                  response = await kernel.handle(request);
                  _warnUntrustedForwarding(request);
                } catch (error, stackTrace) {
                  logger.error(
                    'Unhandled error while handling ${request.method} ${request.path}',
                    error: error,
                    stackTrace: stackTrace,
                    context: <String, Object?>{'request_id': id},
                  );
                  response = laravelErrorResponse(const <String, Object?>{
                    'message': 'Server Error',
                  }, status: 500);
                }
                final upgradeAsk = response.webSocket == null
                    ? null
                    : _upgradeAsk(raw!, request);
                if (response.webSocket != null &&
                    (upgradeAsk == _UpgradeAsk.none ||
                        (_stopping && upgradeAsk == _UpgradeAsk.upgrade))) {
                  response = Response.json(const <String, Object?>{
                    'message': 'Upgrade Required',
                  }, status: 426).withHeader('upgrade', 'websocket');
                }
                final onSocket = response.webSocket;
                if (onSocket != null) {
                  final (:socket, :answered) = await _upgrade(
                    raw!,
                    request,
                    response,
                    id,
                  );
                  raw = null;
                  request.detachBody();
                  if (socket != null) {
                    release();
                    await _session(socket, request, response, onSocket, id);
                  } else {
                    await kernel.terminate(request, answered!);
                    release();
                  }
                  return;
                }
                _DiscardedBody? unread;
                if (request.hasUnreadBody) {
                  // A 404, 401, 429, 413 or a handler that ignores the
                  // body: answer without waiting for it.
                  request.detachBody();
                  unread = await _settleUnreadBody(raw!);
                }
                try {
                  if ((request.bodyRefusedWhileReading ||
                          (unread != null && !unread.arrived)) &&
                      response.body is! StreamBody) {
                    await _writeClosing(raw!, response);
                    // The detached socket owns the remaining body read.
                    bodyDetached = true;
                  } else {
                    if (request.bodyRefusedWhileReading) {
                      raw!.response.persistentConnection = false;
                    }
                    await response.writeTo(raw!.response, sinkZone: _zone);
                    await request.releaseRefusedBody();
                  }
                } catch (error) {
                  await request.releaseRefusedBody();
                  _writeFailures++;
                  onWriteFailure?.call();
                  logger.warning(
                    'Failed to write response for request $id: '
                    '${writeFailureText(error)}',
                  );
                  // A response that was not written whole ends its
                  // connection.
                  raw?.response.deadline = Duration.zero;
                }
                // Time to response, without terminate() and deferred work.
                final elapsed = stopwatch.elapsedMicroseconds / 1000;
                await kernel.terminate(request, response);
                if (options.accessLog) {
                  logger.info(
                    '${request.method} ${request.path} ${response.status} '
                    '${elapsed.toStringAsFixed(2)}ms',
                    <String, Object?>{'request_id': id},
                  );
                }
              } finally {
                try {
                  if (!bodyDetached) {
                    await request.releaseRefusedBody();
                  }
                } finally {
                  release();
                }
              }
            },
            onUncaughtError: (error, stackTrace) => logger.error(
              'Uncaught asynchronous error in request $id',
              error: error,
              stackTrace: stackTrace,
            ),
          )
          .catchError((Object error, StackTrace stackTrace) {
            release();
            logger.error(
              'Request scope failed for $id',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }
}

/// A request body the server takes off the connection and throws away.
final class _DiscardedBody {
  final Completer<void> _arrival = Completer<void>();

  /// Whether all of it has arrived (or the connection failed).
  bool get arrived => _arrival.isCompleted;

  /// Completes when it has.
  Future<void> get arrival => _arrival.future;

  void _end() {
    if (!_arrival.isCompleted) {
      _arrival.complete();
    }
  }
}

enum _UpgradeAsk { none, upgrade, malformed }
