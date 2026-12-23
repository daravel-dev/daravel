part of 'server_engine.dart';

/// Serving through a [ServerTransport] (`DARAVEL_ENGINE`, #762): the
/// request scope, the limits (load shedding and the handler limit
/// included) and the log lines of [ServerEngine._handle], over a transport
/// that reads and writes the wire itself.
///
/// What [ServerEngine._handle] learns has to be repeated here: the suites
/// of packages/daravel/test/http that `daravel_native` runs on its
/// engine tell when it was not.
extension _TransportServing on ServerEngine {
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
    if (_stopping) {
      // stop() came while the port was being bound and has drained what
      // there was: nothing listens.
      await listener.forceClose();
      return true;
    }
    _listener = listener;
    _transportName = name;
    _transportClosesWithIsolate = transport.info.closesWithIsolate;
    kernel.defaultTimeout = options.requestTimeout;
    // dartisan doctor --live: measured while the server runs.
    app.startLiveDoctor();
    if (_gate case final gate?) {
      onHandlerLimit?.call(gate.limit);
      onWaiting?.call(0);
    }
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
    _zone = Zone.current;
    return true;
  }

  /// The drain of [stop] on a transport, as close to `dart:io`'s as the
  /// transport allows: readiness fails already ([Application.markDraining]),
  /// and every response from now on carries `Connection: close`. For
  /// [ServeOptions.drainDelay] and then [ServeOptions.drainGrace] the
  /// transport still accepts, so a connection opened just before the end is
  /// answered, once; then it accepts no new connection, closes the idle
  /// ones, and the requests in flight end (their responses written,
  /// `terminate()` run), within [ServeOptions.shutdownTimeout], before the
  /// rest is dropped. A stop with `force` meanwhile ends each wait.
  Future<void> _stopTransport({required bool force}) async {
    final listener = _listener;
    if (listener == null) {
      return;
    }
    final drainWatch = Stopwatch()..start();
    try {
      if (!force && !_forced) {
        await _untilForced(_drainDelay);
        final rest = options.shutdownTimeout - drainWatch.elapsed;
        await _untilForced(
          options.drainGrace < rest ? options.drainGrace : rest,
        );
      }
      if (!force && !_forced) {
        // Accepts nothing from this call on ([ServerTransportListener.close]):
        // what a request that asked for the stop waits for. It cannot wait
        // for the close itself, which waits for that request.
        final closing = listener.close();
        if (!_closed.isCompleted) {
          _closed.complete();
        }
        final left = options.shutdownTimeout - drainWatch.elapsed;
        final forced = _grace = Completer<void>();
        try {
          await Future.any<void>([
            Future<void>(() async {
              await closing;
              // The transport knows of the responses only: the work after
              // them (terminate(), deferred work) is in flight here too.
              if (!_forced && _inFlight > 0) {
                await (_idle ??= Completer<void>()).future;
              }
            }),
            forced.future,
          ]).timeout(left.isNegative ? Duration.zero : left);
        } on TimeoutException {
          logger.warning(
            'Shutdown timeout reached; closing remaining connections.',
          );
        } finally {
          if (identical(_grace, forced)) {
            _grace = null;
          }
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
        _transportHeld = true;
        logger.error(
          'Error while closing server',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  /// Waits [time] in the drain, or until a stop with `force`.
  Future<void> _untilForced(Duration time) async {
    if (time <= Duration.zero || _forced) {
      return;
    }
    final waited = _grace = Completer<void>();
    final timer = Timer(time, () {
      if (identical(_grace, waited)) {
        _grace = null;
        waited.complete();
      }
    });
    await waited.future;
    timer.cancel();
  }

  /// [ServerEngine._handle] for a request a transport read.
  void _handleExchange(ServerTransportExchange exchange) {
    final arrived = ServeClock.read();
    final Uri target;
    final Headers headers;
    try {
      target = exchange.target;
      headers = exchange.headers;
    } on HttpException catch (refusal) {
      // The transport refuses it (a chunked body the native engine does
      // not take).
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
    final path = target.path;
    // The health probes, `/metrics`, a broadcast being published and the
    // live doctor are never refused, and never wait for a handler.
    final exempt =
        _neverShed.contains(path) ||
        _isPublish(path) ||
        _doctorAskedOf(exchange, path, headers);
    // Nor is a WebSocket handshake while the server stops: see [_mustShed].
    if (!exempt &&
        _overloadedAt(arrived) &&
        !(_stopping &&
            asksForWebSocket(
              exchange.method,
              exchange.protocolVersion,
              headers,
            ))) {
      _countShed(exchange.method, path);
      _answerEarly(
        exchange,
        HttpStatus.serviceUnavailable,
        'Service Unavailable',
        close: _stopping,
        headers: {'retry-after': RetryAfterSpread.next()},
      );
      return;
    }
    final requestLine = exchange.method.length + targetText.length;
    final reason =
        headers.isUnreadWithin(
          requestLine: requestLine,
          total: options.maxHeaderBytes,
          line: options.maxHeaderLineBytes,
          count: options.maxHeaders,
        )
        ? null
        : _headersOverLimit(requestLine, headers.forEachList);
    if (reason != null) {
      _countHeaderRefusal(exchange.method, path, reason);
      _answerEarly(
        exchange,
        HttpStatus.requestHeaderFieldsTooLarge,
        'Request Header Fields Too Large',
      );
      return;
    }
    _inFlight++;
    _startLagTimer(arrived);
    _lagBusyUs = arrived;
    var released = false;
    Zone? zone;
    void release() {
      if (!released) {
        released = true;
        _requestZones.remove(zone);
        _inFlight--;
        _lagReleased = true;
        if (_inFlight == 0) {
          _idle?.complete();
          _idle = null;
        }
      }
    }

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
    final gate = exempt ? null : _gate;

    // The handler's turn is in the zone of its request, not in one of its
    // own.
    final slot = exempt || !_watchesPools ? null : ConnectionWaitsSlot();

    unawaited(
      app.container
          .runScopedWith<void>(
            {ConnectionWaitsSlot.key: ?slot},
            'request',
            (scope) async {
              if (!released) {
                _requestZones.add(zone = Zone.current);
              }
              try {
                scope.put<Request>(request);
                Response response;
                // Held from here until the handler has answered or
                // thrown: not while the response is written.
                var holdsHandler = false;
                _Turn? turn;
                try {
                  if (gate != null) {
                    final wait = gate.enter();
                    holdsHandler = wait == null || await wait;
                  }
                  if (gate != null && !holdsHandler) {
                    _countShed(request.method, request.path);
                    response = ServerEngine._refusal();
                  } else {
                    if (slot != null) {
                      slot.waits = turn = _turn(gate);
                    }
                    final answer = _respond(request);
                    response = answer is Future<Response>
                        ? await answer
                        : answer;
                  }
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
                } finally {
                  if (turn != null) {
                    turn.end();
                    // A body or a session may keep the rest for hours.
                    slot!.waits = turn = null;
                  } else if (holdsHandler) {
                    gate?.leave();
                  }
                }
                var close = _stopping;
                if (response.webSocket case final onSocket?) {
                  if (exchange is ServerTransportUpgradable) {
                    final handshake = TransportHandshake(exchange, request);
                    if (ServerEngine._upgradeAsk(handshake, request) !=
                        _UpgradeAsk.none) {
                      return await _upgradeExchange(
                        handshake,
                        request,
                        response,
                        onSocket,
                        release,
                      );
                    }
                    response = Response.json(const <String, Object?>{
                      'message': 'Upgrade Required',
                    }, status: 426).withHeader('upgrade', 'websocket');
                  } else if (isWebSocketUpgrade(request)) {
                    // The transport cannot let go of a connection: refused,
                    // and closed, never left waiting for a 101.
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
                response = _finalAnswer(request, response);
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
                  final written = exchange.respond(
                    response.toTransport(head: head, close: close || refused),
                  );
                  if (!identical(written, ServerTransportExchange.written)) {
                    await written;
                  }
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
                int? answered;
                if (kernel.needsTerminate(request)) {
                  answered = ServeClock.read();
                  await kernel.terminate(request, response);
                }
                if (options.accessLog && logger.writes(.info)) {
                  answered ??= ServeClock.read();
                  final elapsed = (answered - arrived) / 1000;
                  logger.info(
                    '${request.methodText} ${request.path} '
                    '${response.status} '
                    '${elapsed.toStringAsFixed(2)}ms',
                    <String, Object?>{'request_id': request.id},
                  );
                }
              } finally {
                try {
                  if (request.bodyRefusedWhileReading) {
                    await request.releaseRefusedBody();
                  }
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

  /// What the server does with a WebSocket request of `dart:io`: [handler]
  /// until the socket closes, or the refusal.
  Future<void> _upgradeExchange(
    TransportHandshake handshake,
    Request request,
    Response response,
    WebSocketHandler handler,
    void Function() release,
  ) async {
    final (:socket, :answered) = await _upgrade(
      handshake,
      request,
      response,
      request.id,
    );
    request.detachBody();
    if (socket != null) {
      release();
      // The session terminates the request when it ends.
      await _session(socket, request, response, handler, request.id);
    } else {
      await kernel.terminate(request, answered!);
      release();
    }
  }

  /// [ServerEngine._doctorAsked] for a transport.
  bool _doctorAskedOf(
    ServerTransportExchange exchange,
    String path,
    Headers headers,
  ) {
    if (path != _doctorPath) {
      return false;
    }
    final hosts = headers.all('host');
    return isDirectLocalRequest(
      exchange.remoteAddress,
      hosts.length == 1 ? hosts.single : null,
      headers.names,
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
    final encodings = headers.valuesOf('transfer-encoding');
    final lengths = headers.valuesOf('content-length');
    if (encodings != null) {
      final codings = [
        for (final value in encodings)
          for (final coding in value.split(','))
            if (coding.trim().isNotEmpty) coding.trim().toLowerCase(),
      ];
      if (codings.isEmpty ||
          codings.last != 'chunked' ||
          codings.where((coding) => coding == 'chunked').length > 1 ||
          lengths != null) {
        return false;
      }
    }
    if (lengths == null || (lengths.length == 1 && _isShort(lengths[0]))) {
      return true;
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

  /// Whether [length] is 1 to 15 digits, as good as every one is: below
  /// [_maxLength] whatever they are.
  static bool _isShort(String length) {
    if (length.isEmpty || length.length > 15) {
      return false;
    }
    for (var i = 0; i < length.length; i++) {
      final unit = length.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39) {
        return false;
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
    _answerEarly(
      exchange,
      status,
      error is HttpException && status < 500 ? error.message : 'Bad Request',
    );
  }

  /// Answers [status] with `{"message": message}`, without routing or
  /// scope, as `dart:io` answers a request refused before them
  /// ([ServerEngine._rejectMalformed], [ServerEngine._refuseHeaders],
  /// [ServerEngine._shedRequest]). [close] ends the connection after it.
  void _answerEarly(
    ServerTransportExchange exchange,
    int status,
    String message, {
    bool close = true,
    Map<String, Object> headers = const {},
  }) {
    final body = utf8.encode(jsonEncode(<String, Object?>{'message': message}));
    unawaited(
      Future<void>.sync(
        () => exchange.respond(
          ServerTransportResponse(
            status: status,
            headers: Headers(<String, Object>{
              'content-type': 'application/json; charset=utf-8',
              'cache-control': 'no-store',
              ...headers,
            }),
            bytes: body,
            contentLength: body.length,
            close: close,
          ),
        ),
      ).catchError((Object _) {
        // Client gone.
      }),
    );
  }
}
