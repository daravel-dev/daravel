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
      listener = await (transport is ServerTransportArrivals
          ? transport.bindArrivals(options, _handleArrival)
          : transport.bind(options, _handleExchange));
    } on ServerTransportUnavailable catch (unavailable) {
      _warnEngineOnce(
        'DARAVEL_ENGINE=$name: ${unavailable.reason} '
        'Serving with dart:io.',
      );
      return false;
    }
    _zone = Zone.current;
    if (_stopping) {
      // stop() came while the port was being bound and has drained what
      // there was: nothing listens.
      await _forceClose(listener);
      return true;
    }
    _listener = listener;
    _transportName = name;
    _transportClosesWithIsolate = transport.info.closesWithIsolate;
    kernel.defaultTimeout = options.requestTimeout;
    // dartisan doctor --live: measured while the server runs.
    app.startLiveDoctor();
    if (_gate case final gate?) {
      _tellLimit(gate.limit);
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
    if (transport.info.note case final note? when ServerEngine.tellsChoice) {
      logger.info(note);
    }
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
    final drainWatch = _sinceStop;
    var hasFailed = false;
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
        // for the close itself, which waits for that request. The close may
        // fail at once, before it is awaited below.
        final closing = _ofListener(() async {
          try {
            await listener.close();
          } on Object {
            // Before a handler that ends now gives its turn to another.
            _isCutOff = true;
            rethrow;
          }
        })..ignore();
        if (!_closed.isCompleted) {
          _closed.complete();
        }
        final elapsed = drainWatch.elapsed;
        final left = options.shutdownTimeout - elapsed;
        _lateAt = elapsed + left ~/ 2;
        final forced = _grace = Completer<void>();
        try {
          await Future.any<void>([
            Future<void>(() async {
              await closing;
              // The transport knows of the responses only: the work after
              // them (terminate(), deferred work) is in flight here too.
              if (!_forced && (_inFlight > 0 || _line.isNotEmpty)) {
                await (_idle ??= Completer<void>()).future;
              }
            }),
            forced.future,
          ]).timeout(
            left.isNegative ? Duration.zero : left,
            // Not caught: the transport's close may fail with one of its own.
            onTimeout: () {
              _isOverdue = true;
              logger.warning(ServerEngine._timeoutReached);
            },
          );
        } finally {
          if (identical(_grace, forced)) {
            _grace = null;
          }
        }
      }
    } catch (error, stackTrace) {
      hasFailed = true;
      logger.error(
        'Error while closing server',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _given.cutOff(
        inFlight: _inFlight,
        isEarly: _forced || _isOverdue || hasFailed,
      );
      _isCutOff = true;
      // Also at the end of the shutdown timeout: what it holds is released
      // only then.
      await _forceClose(listener);
    }
  }

  /// Has [listener] close everything. One that hangs is given up.
  Future<void> _forceClose(ServerTransportListener listener) async {
    try {
      await _ofListener(listener.forceClose)
          .timeout(ServerEngine.mostForClosing);
    } catch (error, stackTrace) {
      _transportHeld = true;
      logger.error(
        'Error while closing server',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// The outcome of [step] of the listener, which was bound in the server's
  /// zone and may give a future of that: awaited in another error zone, where
  /// a stop is asked, it would never tell that it failed.
  Future<void> _ofListener(Future<void> Function() step) =>
      _zone.run(() => SharedResult<void>(step)).value;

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

  /// Begins [held], whose turn has come, or refuses it.
  LoopTurn _begin(_Held held, int now) {
    final inFlight = _inFlight;
    final shed = _shed;
    final waitedUs = now - held.since;
    _patience?.hadTurn(waitedUs, now);
    try {
      switch (held) {
        case _HeldRequest(:final request, :final connection, :final number):
          if (_mustShed(request, now, waitedUs, exempt: false)) {
            _shedRequest(request, connection, number, loopUs: waitedUs);
          } else {
            _letIn(
              request,
              connection,
              number,
              exempt: false,
              arrived: held.since,
              now: now,
            );
          }
        case _HeldUnread(:final kept):
          _handleKept(kept, since: held.since, now: now);
        case _HeldExchange(:final exchange, :final headers, :final path):
          try {
            if (_mustRefuse(exchange, headers, now, waitedUs, exempt: false)) {
              _refuseExchange(exchange, path, loopUs: waitedUs);
            } else {
              _admit(exchange, exempt: false, arrived: held.since, now: now);
            }
          } catch (_) {
            // As for one that fails as a transport hands it over.
            _abort(exchange);
            rethrow;
          }
      }
    } finally {
      _lookIdle(); // It may have been the last, and refused.
    }
    return _shed > shed
        ? .refused
        : _inFlight > inFlight
        ? .atWork
        : .done;
  }

  /// [ServerEngine._handle] for a request that a transport has not read yet.
  /// One that has to wait for its turn, or to be told that it is refused, stays
  /// as it came until then: what is made of it would be there for as long, for
  /// each of the thousands that wait in a storm.
  void _handleArrival(ServerTransportArrival arrival) {
    final arrived = ServeClock.read();
    // It lay behind whatever the event loop is late for.
    final waitedUs = _currentLagUs(arrived);
    final waits = _line.holds(_inFlight, arrived);
    // In a stop it may be a handshake, which does not wait.
    if (waits && !_isOver && !_stopping && !_isBehindAt(arrived, waitedUs)) {
      final path = arrival.path;
      if (path != null && !_isNeverShed(path) && path != _doctorPath) {
        if (_isLineTooLong(arrived)) {
          _countShed(arrival.method, path, isAtDoor: true);
          final kept = arrival.keep();
          _refused.add(
            () => _handleKept(kept, since: arrived, now: arrived, isShed: true),
          );
        } else {
          _line.add(_HeldUnread(arrival.keep(), arrived - waitedUs));
        }
        return;
      }
    }
    if (arrival.read() case final exchange?) {
      _handleRead(
        exchange,
        arrived: arrived,
        now: arrived,
        waitedUs: waitedUs,
        waits: waits,
      );
    }
  }

  /// [ServerEngine._handle] for a request a transport read.
  void _handleExchange(ServerTransportExchange exchange) {
    final arrived = ServeClock.read();
    _handleRead(
      exchange,
      arrived: arrived,
      now: arrived,
      waitedUs: _currentLagUs(arrived),
      waits: _line.holds(_inFlight, arrived),
    );
  }

  /// Reads the request that was [kept], which waited [since] then, and goes on
  /// with it. One that [isShed] is only told so.
  void _handleKept(
    ServerTransportKept kept, {
    required int since,
    required int now,
    bool isShed = false,
  }) {
    final exchange = kept.read();
    try {
      _handleRead(
        exchange,
        arrived: since,
        now: now,
        waitedUs: now - since,
        waits: false,
        isShed: isShed,
      );
    } catch (_) {
      // As for one that fails as a transport hands it over.
      _abort(exchange);
      rethrow;
    }
  }

  /// Answers [exchange], which came at [arrived] and has [waitedUs] behind it
  /// [now]; or puts it in line, if it [waits] for its turn. One that [isShed]
  /// is only told so.
  void _handleRead(
    ServerTransportExchange exchange, {
    required int arrived,
    required int now,
    required int waitedUs,
    required bool waits,
    bool isShed = false,
  }) {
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
    if (isShed) {
      _tellRefused(exchange);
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
        _isNeverShed(path) || _doctorAskedOf(exchange, path, headers);
    if (waits &&
        !exempt &&
        !_isOver &&
        !_isBehindAt(now, waitedUs) &&
        !_isLateUpgrade(exchange, headers)) {
      if (_isLineTooLong(now)) {
        _refuseExchange(exchange, path, isAtDoor: true);
      } else if (!_refusesHeadersOf(exchange, headers, path, targetText)) {
        _line.add(_HeldExchange(exchange, headers, path, now - waitedUs));
      }
      return;
    }
    if (_mustRefuse(exchange, headers, now, waitedUs, exempt: exempt)) {
      _refuseExchange(exchange, path, loopUs: waitedUs);
    } else if (!_refusesHeadersOf(exchange, headers, path, targetText)) {
      _admit(exchange, exempt: exempt, arrived: arrived, now: now);
    }
  }

  /// Whether [path] is one that is never refused, and never waits for a
  /// handler, whoever asks.
  bool _isNeverShed(String path) =>
      _neverShed.contains(path) || _isPublish(path);

  /// [ServerEngine._isLateHandshake] of an [exchange].
  bool _isLateUpgrade(ServerTransportExchange exchange, Headers headers) =>
      _stopping &&
      isWebSocketHandshake(exchange.method, exchange.protocolVersion, headers);

  /// [ServerEngine._mustShed] for an [exchange].
  bool _mustRefuse(
    ServerTransportExchange exchange,
    Headers headers,
    int nowUs,
    int waitedUs, {
    required bool exempt,
  }) =>
      _isOver ||
      !exempt &&
          _overloadedAt(nowUs, waitedUs) &&
          !(_isLateUpgrade(exchange, headers) && _takesLateHandshake());

  /// [ServerEngine._refusesHeaders] for an [exchange].
  bool _refusesHeadersOf(
    ServerTransportExchange exchange,
    Headers headers,
    String path,
    String targetText,
  ) {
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
    }
    return reason != null;
  }

  /// Answers [exchange], which came at [arrived] and has its turn [now].
  void _admit(
    ServerTransportExchange exchange, {
    required bool exempt,
    required int arrived,
    required int now,
  }) {
    _inFlight++;
    _startLagTimer(now);
    _lagBusyUs = now;
    final id = RequestId.generate();
    final Request request;
    try {
      request = Request.fromTransport(
        exchange,
        id: id,
        listenerAuthority: _listenerAuthority,
      );
    } on Object catch (error) {
      _released();
      _refuseMalformedExchange(exchange, id, error);
      return;
    }
    request.maxBodyBytes = options.maxBodyBytes;
    final gate = exempt ? null : _gate;
    // The handler's turn is in the zone of its request, not in one of its
    // own.
    final slot = exempt || !_watchesPools ? null : ConnectionWaitsSlot();
    final serving = _Serving(this, exchange, request, arrived, gate, slot);
    app.container.startScopedWith(
      slot == null ? null : {ConnectionWaitsSlot.key: slot},
      'request',
      serving.run,
      onUncaughtError: serving.uncaught,
      onFailure: serving.failed,
    );
  }

  /// Answers [exchange] with `503`: see [ServerEngine._countShed].
  void _refuseExchange(
    ServerTransportExchange exchange,
    String path, {
    int loopUs = 0,
    bool isAtDoor = false,
  }) {
    _countShed(exchange.method, path, loopUs: loopUs, isAtDoor: isAtDoor);
    _refused.add(() => _tellRefused(exchange));
  }

  void _tellRefused(ServerTransportExchange exchange) => _answerEarly(
    exchange,
    HttpStatus.serviceUnavailable,
    'Service Unavailable',
    close: _stopping,
    end: .refused,
    headers: {'retry-after': RetryAfterSpread.next()},
  );

  /// A request left [_inFlight].
  void _released() {
    _inFlight--;
    _served++;
    _lagStirred = true;
    _lookIdle();
  }

  /// Tells the drain of [stop] once nobody is left to be answered: none in
  /// flight, and none that waits to be.
  void _lookIdle() {
    if (_inFlight == 0 && !_line.isNotEmpty) {
      _idle?.complete();
      _idle = null;
    }
  }

  /// What the server does with a WebSocket request of `dart:io`: [handler]
  /// until the socket closes, or the refusal.
  Future<void> _upgradeExchange(
    ServerTransportExchange exchange,
    TransportHandshake handshake,
    Request request,
    Response response,
    WebSocketHandler handler,
    void Function() release,
  ) async {
    final (:socket, :answered, :end) = await _upgrade(
      handshake,
      request,
      response,
      request.id,
    );
    _count(exchange, end, isLast: true);
    // Of the server's WebSockets from here on, or of nobody.
    _given.hasLeftHttp(exchange);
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

  /// [exchange] ended as [end], for [ServerEngine.stopCensus]: if [isLast],
  /// or the transport closes what is idle by now, so did its connection.
  void _count(
    ServerTransportExchange exchange,
    ConnectionEnd end, {
    required bool isLast,
  }) {
    if (_stopping && (isLast || _closed.isCompleted)) {
      _given.count(exchange, end);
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
  /// [ServerEngine._shedRequest]). [close] ends the connection after it, as
  /// [end].
  void _answerEarly(
    ServerTransportExchange exchange,
    int status,
    String message, {
    bool close = true,
    ConnectionEnd end = .answered,
    Map<String, Object> headers = const {},
  }) {
    final body = utf8.encode(jsonEncode(<String, Object?>{'message': message}));
    if (end == .refused) {
      _given.refuses(exchange);
    }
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
            bytes: exchange.method == 'HEAD' ? const <int>[] : body,
            contentLength: body.length,
            close: close,
          ),
        ),
      ).then<void>(
        (_) => _count(exchange, end, isLast: close),
        // Client gone, or an answer that was not written whole: it ends its
        // connection.
        onError: (Object _) => _abort(exchange),
      ),
    );
  }
}

/// Ends the connection of [exchange], whose answer failed. One that cannot be
/// ended either is gone, and nobody is left to tell.
void _abort(ServerTransportExchange exchange) {
  try {
    exchange.abort();
  } on Object {
    // See above.
  }
}

/// A request that waits for the event loop ([ServerEngine._line]). It came at
/// [since], by [ServeClock].
sealed class _Held {
  _Held(this.since);

  final int since;
}

/// One of a [ServerTransportArrivals], as it came.
final class _HeldUnread extends _Held {
  _HeldUnread(this.kept, super.since);

  final ServerTransportKept kept;
}

/// One of a [ServerTransport], read as far as the limits ask, once.
final class _HeldExchange extends _Held {
  _HeldExchange(this.exchange, this.headers, this.path, super.since);

  final ServerTransportExchange exchange;
  final Headers headers;
  final String path;
}

/// One that `dart:io` has read: [number] of [connection], as far as that is
/// known ([RequestFramingSocket.handing]).
final class _HeldRequest extends _Held {
  _HeldRequest(this.request, this.connection, this.number, super.since);

  final HttpRequest request;
  final RequestFramingSocket? connection;
  final int number;
}

/// One request on its way through the engine, in its scope: the handler's
/// turn, the answer, the write, and the work after it. Each step is taken at
/// once while nothing has to be waited for, with no future; the first that
/// has to be leaves the rest to [_later] or [_sentLater], which take the
/// same steps.
final class _Serving {
  _Serving(
    this.engine,
    this.exchange,
    this.request,
    this.arrived,
    this.gate,
    this.slot,
  );

  final ServerEngine engine;
  final ServerTransportExchange exchange;
  final Request request;

  /// By [ServeClock].
  final int arrived;
  final HandlerGate? gate;
  final ConnectionWaitsSlot? slot;

  Zone? _zone;
  bool _isReleased = false;

  /// From the moment the handler may start until it has answered or thrown:
  /// not while the response is written.
  bool _holdsHandler = false;
  _Turn? _turn;

  /// As what its connection ends, if this is the last on it.
  ConnectionEnd _end = .answered;

  void release() {
    if (!_isReleased) {
      _isReleased = true;
      engine._requestZones.remove(_zone);
      engine._released();
    }
  }

  void uncaught(Object error, StackTrace stackTrace) => engine.logger.error(
    'Uncaught asynchronous error in request ${request.id}',
    error: error,
    stackTrace: stackTrace,
  );

  /// [run] could not end the request.
  void failed(Object error, StackTrace stackTrace) {
    release();
    _abort(exchange);
    engine.logger.error(
      'Request scope failed for ${request.id}',
      error: error,
      stackTrace: stackTrace,
    );
  }

  FutureOr<void> run(Scope scope) {
    engine._requestZones.add(_zone = Zone.current);
    FutureOr<void> rest;
    try {
      scope.put<Request>(request);
      FutureOr<Response> answer;
      try {
        final wait = gate?.enter();
        if (wait == null) {
          answer = _handle();
        } else {
          final since = ServeClock.read();
          answer = wait.then((isLetIn) => _afterWait(since, isLetIn: isLetIn));
        }
        if (answer is Response) {
          engine._warnUntrustedForwarding(request);
        }
      } catch (error, stackTrace) {
        answer = _unhandled(error, stackTrace);
      }
      if (answer is Future<Response>) {
        return _later(answer);
      }
      _leave();
      rest = _send(answer);
    } catch (error, stackTrace) {
      rest = Future<void>.error(error, stackTrace);
    }
    return rest is Future<void> ? _ended(rest) : _finish();
  }

  /// [run] from the [pending] answer on: a listener and no `await`, for the
  /// rest seldom waits.
  Future<void> _later(Future<Response> pending) =>
      pending.then<void>(_whenAnswered, onError: _whenThrown);

  FutureOr<void> _whenAnswered(Response answer) {
    try {
      engine._warnUntrustedForwarding(request);
    } catch (error, stackTrace) {
      return _whenThrown(error, stackTrace);
    }
    return _rest(answer);
  }

  FutureOr<void> _whenThrown(Object error, StackTrace stackTrace) {
    final Response response;
    try {
      response = _unhandled(error, stackTrace);
    } catch (error, stackTrace) {
      // Not even that could be logged: the request ends all the same.
      return _ended(Future<void>.error(error, stackTrace));
    }
    return _rest(response);
  }

  /// The end of [run] once there is an answer.
  FutureOr<void> _rest(Response response) {
    FutureOr<void> rest;
    try {
      _leave();
      rest = _send(response);
    } catch (error, stackTrace) {
      rest = Future<void>.error(error, stackTrace);
    }
    return rest is Future<void> ? _ended(rest) : _finish();
  }

  /// [run] from what its last step waits for.
  Future<void> _ended(Future<void> rest) async {
    try {
      await rest;
    } finally {
      await _finish();
    }
  }

  /// The way through the application.
  FutureOr<Response> _handle() {
    _holdsHandler = true;
    if (slot case final slot?) {
      slot.waits = _turn = engine._turn(gate);
    }
    return engine._respond(request);
  }

  /// [_handle] for a request that has waited in line since [since], unless it
  /// was sent away or the server has ended meanwhile.
  FutureOr<Response> _afterWait(int since, {required bool isLetIn}) {
    if (isLetIn && !engine._isOver) {
      return _handle();
    }
    _holdsHandler = isLetIn;
    _end = .refused;
    return engine._notLetIn(request, since);
  }

  Response _unhandled(Object error, StackTrace stackTrace) {
    engine.logger.error(
      'Unhandled error while handling '
      '${request.methodText} ${request.path}',
      error: error,
      stackTrace: stackTrace,
      context: <String, Object?>{'request_id': request.id},
    );
    return laravelErrorResponse(const <String, Object?>{
      'message': 'Server Error',
    }, status: 500);
  }

  /// The handler has answered or thrown.
  void _leave() {
    if (_turn case final turn?) {
      turn.end();
      // A body or a session may keep the rest for hours.
      slot!.waits = _turn = null;
    } else if (_holdsHandler) {
      gate?.leave();
    }
    _holdsHandler = false;
  }

  FutureOr<void> _send(Response answer) {
    final exchange = this.exchange;
    var response = answer;
    var close = engine._stopping;
    if (response.webSocket case final onSocket?) {
      if (exchange is ServerTransportUpgradable) {
        final handshake = TransportHandshake(
          exchange,
          request,
          onDetached: () => engine._given.leavesHttp(exchange),
        );
        if (ServerEngine._upgradeAsk(handshake, request) != _UpgradeAsk.none) {
          return engine._upgradeExchange(
            exchange,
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
        // The transport cannot let go of a connection: refused, and closed,
        // never left waiting for a 101.
        engine._warnEngineOnce(
          'The ${engine._transportName} engine does not serve WebSockets '
          'yet: a WebSocket request is answered 501. Serve WebSocket routes '
          'with DARAVEL_ENGINE=io.',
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
    response = engine._finalAnswer(request, response);
    if (response.headers.unsendable(allowsDelete: false) case final name?) {
      return engine._errorForHeader(name, request, response).then(_send);
    }
    if (request.hasUnreadBody) {
      // A 404, 401, 429, 413 or a handler that ignores the body: answered at
      // once; the transport throws the body away or closes the connection
      // after it.
      request.detachBody();
    }
    // Over its limit while it was read: the rest is still coming, so answer,
    // then close.
    final refused = request.bodyRefusedWhileReading;
    close = close || refused;
    if (_end == .refused) {
      engine._given.refuses(exchange);
    }
    final body = response.body;
    if (body is StreamBody) {
      response = engine._streams(response, body);
    }
    Future<void> written;
    try {
      written = exchange.respond(
        response.toTransport(head: exchange.method == 'HEAD', close: close),
      );
    } catch (error, stackTrace) {
      written = Future<void>.error(error, stackTrace);
    }
    if (body is StreamBody) {
      written = written.whenComplete(engine._streamed);
    }
    if (identical(written, ServerTransportExchange.written) && !refused) {
      engine._count(exchange, _end, isLast: close);
      return _after(response);
    }
    return _sentLater(response, written, refused: refused, closes: close);
  }

  /// [_send] from the write on.
  Future<void> _sentLater(
    Response response,
    Future<void> written, {
    required bool refused,
    required bool closes,
  }) async {
    try {
      await written;
      engine._count(exchange, _end, isLast: closes);
      if (refused) {
        await request.releaseRefusedBody();
      }
    } catch (error) {
      await request.releaseRefusedBody();
      engine._writeFailures++;
      engine.onWriteFailure?.call();
      engine.logger.warning(
        'Failed to write response for request ${request.id}: '
        '${ServerEngine.writeFailureText(error)}',
      );
      // A response that was not written whole ends its connection.
      _abort(exchange);
    }
    await _after(response);
  }

  /// The work after the answer. The time to it is without `terminate()` and
  /// deferred work.
  FutureOr<void> _after(Response response) {
    final kernel = engine.kernel;
    if (kernel.needsTerminate(request)) {
      final answered = ServeClock.read();
      return kernel
          .terminate(request, response)
          .then((_) => _log(response, answered));
    }
    _log(response, null);
  }

  void _log(Response response, int? answered) {
    final logger = engine.logger;
    if (engine.options.accessLog && logger.writes(.info)) {
      final elapsed = ((answered ?? ServeClock.read()) - arrived) / 1000;
      logger.info(
        '${request.methodText} ${request.path} '
        '${response.status} '
        '${elapsed.toStringAsFixed(2)}ms',
        <String, Object?>{'request_id': request.id},
      );
    }
  }

  /// The last of [run], whatever came before it.
  FutureOr<void> _finish() {
    if (_holdsHandler) {
      // The failure of the handler could not even be logged.
      _leave();
    }
    if (request.bodyRefusedWhileReading) {
      return request.releaseRefusedBody().whenComplete(release);
    }
    release();
  }
}
