part of 'server_engine.dart';

/// Serving through a [ServerTransport] (`DARAVEL_ENGINE`, #762): the
/// request scope, the limits and the log lines of [ServerEngine._handle],
/// over a transport that reads and writes the wire itself.
///
/// Not here yet: load shedding ([ServeOptions.maxInFlight],
/// [ServeOptions.maxQueueDelay]) and WebSockets, which a transport request
/// asking for one is refused (`501`).
extension _TransportServing on ServerEngine {
  /// The transport [ServeOptions.engine] names and its name, or `null`
  /// for `dart:io`; a name the application registered nothing under is
  /// warned about, once.
  (String, ServerTransport)? _selectTransport() {
    final named = (options.engine ?? Platform.environment['DARAVEL_ENGINE'])
        ?.trim();
    if (named == null || named.isEmpty || named == ServeOptions.ioEngine) {
      return null;
    }
    final transport =
        app.httpEngine(named) ?? ServerTransport.forTests(named)?.call(app.env);
    if (transport == null) {
      _warnEngineOnce(
        'DARAVEL_ENGINE=$named: the application registers no HTTP engine '
        'of that name (the relic engine is package:daravel_relic_native, '
        'registered with withRelicEngine()). Serving with dart:io.',
      );
      return null;
    }
    return (named, transport);
  }

  /// Logs [message] at `warning`, once per isolate.
  void _warnEngineOnce(String message) {
    if (ServerEngine._engineWarnings.add(message)) {
      logger.warning(message);
    }
  }

  /// Binds [transport]; `false` when it cannot serve in this process,
  /// which was logged, and `dart:io` serves instead.
  Future<bool> _startTransport(String name, ServerTransport transport) async {
    final ServerTransportListener listener;
    try {
      listener = await transport.bind(options, _handleExchange);
    } on ServerTransportUnavailable catch (unavailable) {
      _warnEngineOnce(
        'DARAVEL_ENGINE=$name: ${unavailable.reason} '
        'Serving with dart:io.',
      );
      return false;
    }
    _listener = listener;
    _transportName = name;
    kernel.defaultTimeout = options.requestTimeout;
    final address = listener.address;
    _listenerAuthority = address.type == InternetAddressType.IPv6
        ? '[${address.host}]:${listener.port}'
        : '${address.host}:${listener.port}';
    if (options.handleSignals) {
      _installSignalHandlers();
    }
    logger.info(
      'Daravel server listening on http://${options.host}:${listener.port} '
      '($name engine, experimental)',
    );
    // TODO(#753): re-hook load shedding (maxInFlight, maxQueueDelay and
    // the pool waits #753 adds) for a transport, once #753 has landed.
    if (options.maxInFlight != null || options.maxQueueDelay != null) {
      _warnEngineOnce(
        'The $name engine does not shed load yet (#753): '
        'HTTP_MAX_IN_FLIGHT and HTTP_MAX_QUEUE_DELAY are not applied.',
      );
    }
    _zone = Zone.current;
    return true;
  }

  /// The drain of [stop] on a transport, as close to `dart:io`'s as the
  /// transport allows: readiness fails already ([Application.markDraining]),
  /// and every response from now on carries `Connection: close`. For
  /// [ServeOptions.drainGrace] the transport still accepts, so a
  /// connection opened just before is answered, once; then it accepts no
  /// new connection, closes the idle ones and waits for the requests in
  /// flight, within [ServeOptions.shutdownTimeout], before it drops the
  /// rest.
  Future<void> _stopTransport({required bool force}) async {
    final listener = _listener;
    if (listener == null) {
      return;
    }
    final drainWatch = Stopwatch()..start();
    try {
      if (!force) {
        final grace = options.drainGrace < options.shutdownTimeout
            ? options.drainGrace
            : options.shutdownTimeout;
        if (grace > Duration.zero) {
          await Future<void>.delayed(grace);
        }
        final left = options.shutdownTimeout - drainWatch.elapsed;
        try {
          await listener.close().timeout(
            left.isNegative ? Duration.zero : left,
          );
        } on TimeoutException {
          logger.warning(
            'Shutdown timeout reached; closing remaining connections.',
          );
        }
      }
    } catch (error, stackTrace) {
      logger.error(
        'Error while closing server',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      try {
        await listener.forceClose();
      } catch (error, stackTrace) {
        logger.error(
          'Error while closing server',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  /// [ServerEngine._handle] for a request a transport read.
  void _handleExchange(ServerTransportExchange exchange) {
    final Uri target;
    final Headers headers;
    try {
      target = exchange.target;
      headers = exchange.headers;
    } on HttpException catch (refusal) {
      // The transport refuses it (relic: a chunked body it does not take).
      _refuseMalformedExchange(exchange, RequestId.generate(), refusal);
      return;
    } on Object catch (error) {
      // What the transport could not read: refused as dart:io's engine
      // refuses a request it cannot represent.
      _refuseMalformedExchange(
        exchange,
        RequestId.generate(),
        error is FormatException
            ? const BadRequestHttpException('Malformed request URI or Host.')
            : const BadRequestHttpException('Malformed request headers.'),
      );
      return;
    }
    // The framing first: what the transport made of the body has to be
    // what any server in front of it made of it too.
    if (!_framingIsPlain(headers)) {
      _refuseMalformedExchange(
        exchange,
        RequestId.generate(),
        const BadRequestHttpException('Malformed request framing.'),
      );
      return;
    }
    final targetText = target.hasScheme
        ? '${target.path.isEmpty ? '/' : target.path}'
              '${target.hasQuery ? '?${target.query}' : ''}'
        : '$target';
    if (_headersOverLimit(exchange.method.length + targetText.length, (each) {
          for (final MapEntry(key: name, value: values) in headers.entries) {
            each(name, values);
          }
        })
        case final reason?) {
      _countHeaderRefusal(exchange.method, target.path, reason);
      _answerAndClose(
        exchange,
        HttpStatus.requestHeaderFieldsTooLarge,
        'Request Header Fields Too Large',
      );
      return;
    }
    _inFlight++;
    var released = false;
    void release() {
      if (!released) {
        released = true;
        _inFlight--;
      }
    }

    final stopwatch = Stopwatch()..start();
    final id = RequestId.generate();
    final Request request;
    try {
      request = Request.fromTransport(
        exchange,
        id: id,
        listenerAuthority: _listenerAuthority,
      );
    } on Object catch (error) {
      release();
      _refuseMalformedExchange(exchange, id, error);
      return;
    }
    request.maxBodyBytes = options.maxBodyBytes;
    final head = exchange.method == 'HEAD';

    unawaited(
      app.container
          .runScoped<void>(
            'request',
            (scope) async {
              try {
                scope.put<Request>(request);
                Response response;
                try {
                  await prepare?.call(request);
                  response = await kernel.handle(request);
                  _warnUntrustedForwarding(request);
                } catch (error, stackTrace) {
                  logger.error(
                    'Unhandled error while handling '
                    '${request.methodText} ${request.path}',
                    error: error,
                    stackTrace: stackTrace,
                    context: <String, Object?>{'request_id': request.id},
                  );
                  response = laravelErrorResponse(const <String, Object?>{
                    'message': 'Server Error',
                  }, status: 500);
                }
                var close = _stopping;
                if (response.webSocket != null) {
                  if (isWebSocketUpgrade(request)) {
                    // Not served on a transport yet: refused, and the
                    // connection closed, never left waiting for a 101.
                    _warnEngineOnce(
                      'The $_transportName engine does not serve '
                      'WebSockets yet: a WebSocket request is answered '
                      '501. Serve WebSocket routes with DARAVEL_ENGINE=io.',
                    );
                    response = Response.json(const <String, Object?>{
                      'message': 'Not Implemented',
                    }, status: HttpStatus.notImplemented);
                    close = true;
                  } else {
                    response = Response.json(const <String, Object?>{
                      'message': 'Upgrade Required',
                    }, status: 426).withHeader('upgrade', 'websocket');
                  }
                }
                if (request.hasUnreadBody) {
                  // A 404, 401, 429, 413 or a handler that ignores the
                  // body: answered at once; the transport throws the
                  // body away or closes the connection after it.
                  request.detachBody();
                }
                // Over its limit while it was read: the rest is still
                // coming, so answer, then close.
                final refused = request.bodyRefusedWhileReading;
                try {
                  await exchange.respond(
                    response.toTransport(head: head, close: close || refused),
                  );
                  if (refused) {
                    await request.releaseRefusedBody();
                  }
                } catch (error) {
                  await request.releaseRefusedBody();
                  _writeFailures++;
                  onWriteFailure?.call();
                  logger.warning(
                    'Failed to write response for request ${request.id}: '
                    '${ServerEngine.writeFailureText(error)}',
                  );
                  // A response that was not written whole ends its
                  // connection.
                  exchange.abort();
                }
                // Time to response, without terminate() and deferred work.
                final elapsed = stopwatch.elapsedMicroseconds / 1000;
                await kernel.terminate(request, response);
                if (options.accessLog) {
                  logger.info(
                    '${request.methodText} ${request.path} '
                    '${response.status} '
                    '${elapsed.toStringAsFixed(2)}ms',
                    <String, Object?>{'request_id': request.id},
                  );
                }
              } finally {
                try {
                  await request.releaseRefusedBody();
                } finally {
                  release();
                }
              }
            },
            onUncaughtError: (error, stackTrace) => logger.error(
              'Uncaught asynchronous error in request ${request.id}',
              error: error,
              stackTrace: stackTrace,
            ),
          )
          .catchError((Object error, StackTrace stackTrace) {
            release();
            exchange.abort();
            logger.error(
              'Request scope failed for ${request.id}',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }

  /// Whether the body framing of [headers] is one every HTTP/1.1 parser
  /// reads the same way. Refused: a `Transfer-Encoding` whose last coding
  /// is not `chunked`, or that names `chunked` twice, or that comes with a
  /// `Content-Length`; a `Content-Length` that is not digits, is 2^53 or
  /// more, or whose values differ. A transport whose parser reads such a
  /// request otherwise than a proxy in front of it would serve a request
  /// the proxy never saw.
  static bool _framingIsPlain(Headers headers) {
    final encodings = headers.all('transfer-encoding');
    final lengths = headers.all('content-length');
    if (encodings.isNotEmpty) {
      final codings = [
        for (final value in encodings)
          for (final coding in value.split(','))
            if (coding.trim().isNotEmpty) coding.trim().toLowerCase(),
      ];
      if (codings.isEmpty ||
          codings.last != 'chunked' ||
          codings.where((coding) => coding == 'chunked').length > 1 ||
          lengths.isNotEmpty) {
        return false;
      }
    }
    int? length;
    for (final value in lengths) {
      for (final part in value.split(',')) {
        final text = part.trim();
        if (!_digits.hasMatch(text)) {
          return false;
        }
        final parsed = int.parse(text);
        if (parsed >= _maxLength || (length != null && parsed != length)) {
          return false;
        }
        length = parsed;
      }
    }
    return true;
  }

  static final RegExp _digits = RegExp(r'^[0-9]{1,16}$');

  /// 2^53: past it a length is no exact number on the web, and no
  /// parser should be trusted to read it as every other parser does.
  static const int _maxLength = 1 << 53;

  /// [ServerEngine._rejectMalformed] for a transport: the [HttpException]
  /// status of [error], or 400, logged, and the connection closed.
  void _refuseMalformedExchange(
    ServerTransportExchange exchange,
    String id,
    Object error,
  ) {
    final status = error is HttpException
        ? error.status
        : HttpStatus.badRequest;
    logger.warning(
      'Malformed request refused with $status: $error',
      <String, Object?>{'request_id': id},
    );
    _answerAndClose(
      exchange,
      status,
      error is HttpException && status < 500 ? error.message : 'Bad Request',
    );
  }

  /// Answers [status] with `{"message": message}` and closes the
  /// connection, as `dart:io` answers a request refused before routing
  /// ([ServerEngine._rejectMalformed], [ServerEngine._refuseHeaders]).
  void _answerAndClose(
    ServerTransportExchange exchange,
    int status,
    String message,
  ) {
    final body = utf8.encode(jsonEncode(<String, Object?>{'message': message}));
    unawaited(
      Future<void>.sync(
        () => exchange.respond(
          ServerTransportResponse(
            status: status,
            headers: Headers(const <String, Object>{
              'content-type': 'application/json; charset=utf-8',
              'cache-control': 'no-store',
            }),
            bytes: body,
            contentLength: body.length,
            close: true,
          ),
        ),
      ).catchError((Object _) {
        // Client gone.
      }),
    );
  }
}
