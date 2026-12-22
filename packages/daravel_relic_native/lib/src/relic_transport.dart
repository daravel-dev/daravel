// The engine implements Daravel's transport interface, experimental
// while this package is (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' as daravel;
import 'package:meta/meta.dart';
import 'package:relic_core/relic_core.dart' as relic;
import 'package:relic_native/relic_native.dart' as rn;

import 'preflight.dart';

/// The relic HTTP engine (`DARAVEL_ENGINE=relic`, experimental, #762): a
/// [daravel.ServerTransport] on `relic_native`'s adapter, which accepts
/// connections, parses HTTP/1.1 and writes responses in native code.
///
/// An application registers it with `withRelicEngine()` on its builder.
final class RelicTransport implements daravel.ServerTransport {
  /// The engine. [chunkedBodies] lets a request body in chunked transfer
  /// coding through (refused with `411` otherwise); [inlineBody] is the
  /// largest body read before the request is handed over;
  /// [maxConnections] caps the connections open at once (0: no cap).
  ///
  /// For tests, [unavailable] stands in for [relicUnavailableReason], and
  /// [bindAdapter] for `NativeAdapter.bind`.
  RelicTransport({
    this.chunkedBodies = false,
    this.inlineBody = defaultInlineBody,
    this.maxConnections = 0,
    @visibleForTesting String? Function()? unavailable,
    @visibleForTesting BindAdapter? bindAdapter,
  }) : _unavailable = unavailable ?? relicUnavailableReason,
       _bindAdapter = bindAdapter ?? _bindNative {
    if (inlineBody < 0) {
      throw ArgumentError.value(inlineBody, 'inlineBody', 'is negative');
    }
    if (maxConnections < 0) {
      throw ArgumentError.value(
        maxConnections,
        'maxConnections',
        'is negative',
      );
    }
  }

  /// The engine as [env] configures it: `HTTP_RELIC_CHUNKED_BODIES`
  /// (`false`), `HTTP_RELIC_INLINE_BODY` (bytes, 1 MiB) and
  /// `HTTP_RELIC_MAX_CONNECTIONS` (0, no cap).
  factory RelicTransport.fromEnv(daravel.Env env) => RelicTransport(
    chunkedBodies: env.boolean('HTTP_RELIC_CHUNKED_BODIES'),
    inlineBody: env.integer('HTTP_RELIC_INLINE_BODY', defaultInlineBody),
    maxConnections: env.integer('HTTP_RELIC_MAX_CONNECTIONS', 0),
  );

  /// The name `DARAVEL_ENGINE` selects it by.
  static const String engineName = 'relic';

  /// How long a request body still arriving when the response is ready
  /// (one the application did not read, or refused) is read and thrown
  /// away before the response goes, so that a client still sending gets
  /// the response and not a reset: relic_native closes the connection
  /// after the response without reading on, as dart:io does for a
  /// second. Never longer than `HTTP_REQUEST_TIMEOUT`.
  static const Duration lingerTime = Duration(seconds: 2);

  /// The most of such a body read and thrown away before the response.
  static const int lingerBytes = 64 << 20;

  /// [inlineBody] by default: relic_native's own default.
  static const int defaultInlineBody = 1 << 20;

  /// The isolates relic_native lets attach to one server by default; the
  /// engine asks for `APP_ISOLATES` slots when there are more.
  static const int defaultIsolateSlots = 64;

  /// Whether a request body in chunked transfer coding is taken
  /// (`HTTP_RELIC_CHUNKED_BODIES`). Off by default: relic_native's
  /// request framing differs from `dart:io`'s, and a front proxy may not
  /// frame such a body as it does. Turn it on only behind a proxy that
  /// re-frames request bodies, never with clients connecting directly.
  final bool chunkedBodies;

  /// The largest request body read before the request is handed over
  /// (`HTTP_RELIC_INLINE_BODY`); a larger one, or a chunked one, streams.
  /// Never more than `HTTP_MAX_BODY`. 0 streams every body.
  final int inlineBody;

  /// The most connections relic_native keeps open at once
  /// (`HTTP_RELIC_MAX_CONNECTIONS`), 0 for no cap.
  final int maxConnections;

  final String? Function() _unavailable;
  final BindAdapter _bindAdapter;

  static Future<relic.Adapter> _bindNative(
    InternetAddress address,
    int port,
    String? group,
    rn.NativeOptions options,
  ) => rn.NativeAdapter.bind(
    address,
    port: port,
    group: group,
    options: options,
  );

  @override
  Future<daravel.ServerTransportListener> bind(
    daravel.ServeOptions options,
    void Function(daravel.ServerTransportExchange exchange) onExchange,
  ) async {
    if (_unavailable() case final reason?) {
      throw daravel.ServerTransportUnavailable(reason);
    }
    final address =
        InternetAddress.tryParse(options.host) ??
        (await InternetAddress.lookup(options.host)).first;
    final limit = options.maxBodyBytes;
    final requestTimeout = options.requestTimeout;
    final linger = requestTimeout != null && requestTimeout < lingerTime
        ? requestTimeout
        : lingerTime;
    // The application's requests run in the zone bind is called in, as
    // the contract says: its print and its errors go where they go on
    // dart:io.
    final caller = Zone.current;
    // relic_core's server reads each exchange into a request (its
    // RequestFactory is not public) and hands it to the handler below;
    // Daravel routes it. relic's own log lines (a request it refused, the
    // failure of a response Daravel gave up on) name the path and query,
    // which may carry a signature or a token: they are dropped, by the
    // zone relic's server runs in.
    final quiet = caller.fork(
      specification: ZoneSpecification(print: (_, _, _, _) {}),
    );
    final server = quiet.run(
      () => relic.RelicServer(
        () => _bindAdapter(
          address,
          options.port,
          // The isolates of one process serving one port share relic's
          // server, as dart:io's `shared` binding shares the socket. Port
          // 0 binds a port of its own each time.
          options.shared && options.port != 0
              ? 'daravel_relic_native/$pid/${address.address}/${options.port}'
              : null,
          rn.NativeOptions(
            // A slot for each isolate of APP_ISOLATES.
            reactorCapacity: options.isolates > defaultIsolateSlots
                ? options.isolates
                : defaultIsolateSlots,
            maxConnections: maxConnections,
            idleTimeout: options.idleTimeout,
            // A body relic_native reads before the request is handed over
            // is under no timeout of Daravel's: the request timeout bounds
            // each wait for its next bytes instead (408 past it).
            bodyTimeout: options.requestTimeout ?? const Duration(seconds: 30),
            maxInlineBody: limit != null && limit < inlineBody
                ? limit
                : inlineBody,
          ),
        ),
      ),
    );
    try {
      await quiet.run(
        () => server.mountAndStart((request) {
          final exchange = _RelicExchange(request, chunkedBodies, linger);
          caller.run(() => onExchange(exchange));
          return exchange._result.future;
        }),
      );
    } on UnsupportedError catch (error) {
      // No library to load: a target relic_native's hook gave none
      // (musl, 32-bit, another operating system).
      throw daravel.ServerTransportUnavailable(
        'relic_native could not load its library (${error.message}). It '
        'ships one for Linux with glibc, macOS and Windows, on x64 and '
        'arm64; build the server with `dart build cli` there.',
      );
    } on StateError catch (error) {
      if (!error.message.contains('Dart_InitializeApiDL')) {
        rethrow;
      }
      throw daravel.ServerTransportUnavailable(
        'relic_native could not start: ${error.message}.',
      );
    }
    return _RelicListener(server, address);
  }
}

/// `NativeAdapter.bind`, as [RelicTransport] calls it.
typedef BindAdapter = Future<relic.Adapter> Function(
  InternetAddress address,
  int port,
  String? group,
  rn.NativeOptions options,
);

final class _RelicListener implements daravel.ServerTransportListener {
  _RelicListener(this._server, this.address);

  final relic.RelicServer _server;

  @override
  final InternetAddress address;

  @override
  int get port => _server.port;

  @override
  Future<void> close() => _server.close();

  @override
  Future<void> forceClose() => _server.close(force: true);
}

final class _RelicExchange implements daravel.ServerTransportExchange {
  _RelicExchange(this._wire, this._chunkedBodies, this._linger);

  final relic.Request _wire;
  final bool _chunkedBodies;

  /// How long a body still arriving is read and thrown away before the
  /// response (see [_Incoming.drain]).
  final Duration _linger;

  /// What the handler gives relic's server: the response, or a hijack
  /// that closes the connection for [abort].
  final Completer<relic.Result> _result = Completer<relic.Result>();

  /// The body of a streamed response, while relic writes it.
  _Outgoing? _outgoing;

  /// The streamed body, once something asked for it or the response
  /// had to take it off the connection.
  _Incoming? _incoming;

  /// Whether [respond] was called.
  bool _responding = false;

  @override
  String get method => _wire.method.value;

  @override
  Uri get target => _wire.url;

  @override
  late final daravel.Headers headers = () {
    final headers = daravel.Headers();
    _wire.headers.forEach((name, value) => headers.add(name.lower, value));
    if (!_chunkedBodies && _chunkedOnce(headers.all('transfer-encoding'))) {
      // A chunked body: refused unless HTTP_RELIC_CHUNKED_BODIES says a
      // proxy in front frames it again, since relic_native's framing of
      // such a body differs from dart:io's. Any other transfer coding is
      // the engine's to refuse (400).
      throw const daravel.HttpException(411, 'Length Required');
    }
    return headers;
  }();

  @override
  String get remoteAddress => _wire.connectionInfo.remote.address.toString();

  @override
  String get protocolVersion =>
      _wire.protocol == relic.HttpProtocol.http10 ? '1.0' : '1.1';

  bool get _streamed {
    final body = _wire.body;
    return body.bytes == null && body.contentLength != 0;
  }

  @override
  List<int>? get body {
    final body = _wire.body;
    if (body.contentLength == 0) {
      return const <int>[];
    }
    return body.bytes;
  }

  @override
  Stream<List<int>>? get bodyStream {
    if (!_streamed) {
      return null;
    }
    return _incomingBody().stream;
  }

  _Incoming _incomingBody() =>
      _incoming ??= _Incoming(_wire.body.read(), _chunkedBody);

  /// Whether the body comes in chunked framing: [headers] throws only for
  /// a chunked body it refuses.
  bool get _chunkedBody {
    try {
      return _chunkedOnce(headers.all('transfer-encoding'));
    } on daravel.HttpException {
      return true;
    }
  }

  @override
  Future<void> respond(daravel.ServerTransportResponse response) async {
    if (_responding || _result.isCompleted) {
      throw StateError('The exchange was already answered');
    }
    _responding = true;
    // A streamed body the application did not read to its end closes the
    // connection after the response. relic_native 2.0.1 would read and
    // throw away up to 4 MiB of it and keep the connection, but a request
    // the client sent right after the response was then lost now and
    // again. A body read whole (up to [RelicTransport.inlineBody], or by
    // the application) keeps the connection, as on dart:io.
    final closesForBody = _streamed && !(_incoming?.readToEnd ?? false);
    if (!closesForBody) {
      _answer(response, closesForBody: false);
      return _written();
    }
    // relic_native closes without reading what is still arriving, and a
    // client still sending then gets a reset that can wipe out the
    // response. So the rest of the body is read off and thrown away, for
    // a bounded time and size ([_Incoming.drain]), and the connection
    // closes after that: a lingering close.
    final drained = _incomingBody().drain(_linger, RelicTransport.lingerBytes);
    final body = response.bytes;
    // A negative length declares none, as in [_toRelic].
    final declared = switch (response.contentLength) {
      final length? when length >= 0 => length,
      _ => null,
    };
    if (!response.hasBody ||
        method == 'HEAD' ||
        (declared ?? body?.length) == 0) {
      // No body to hold the connection open with: relic_native writes an
      // answer without one (a 204, a HEAD answer, an empty 302 or 202)
      // whole and closes at once, unread body or not. So the answer
      // waits for the drain.
      await drained;
      if (_result.isCompleted) {
        // Aborted meanwhile.
        return;
      }
      _answer(response, closesForBody: true);
      return _written();
    }
    // The answer goes at once, as a stream that ends once the drain did:
    // relic keeps reading the request while it writes the response, and
    // closes the connection when the stream ends.
    _answer(
      daravel.ServerTransportResponse(
        status: response.status,
        headers: response.headers,
        stream: _thenWaitFor(
          body == null
              ? response.stream ?? const Stream<List<int>>.empty()
              : Stream.value(body),
          drained,
        ),
        // The length the response declares, which a body that does not
        // hold to it fails, as it does when it is not streamed.
        contentLength: declared ?? body?.length,
        close: true,
      ),
      closesForBody: true,
    );
    return _written();
  }

  void _answer(
    daravel.ServerTransportResponse response, {
    required bool closesForBody,
  }) => _result.complete(_toRelic(response, closesForBody: closesForBody));

  /// Completes when relic wrote the streamed body, or at once for one
  /// held in memory, which relic writes as it is handed over.
  Future<void> _written() async {
    final outgoing = _outgoing;
    if (outgoing == null) {
      return;
    }
    // relic's server hands the response to the connection in the
    // microtasks after this; one it does not read (its client is gone)
    // is let go of.
    Timer.run(outgoing.unread);
    await outgoing.written;
  }

  /// [body], then nothing until [after] completed: the response is
  /// written whole, and its end (which closes the connection) waits.
  static Stream<List<int>> _thenWaitFor(
    Stream<List<int>> body,
    Future<void> after,
  ) async* {
    yield* body;
    await after;
  }

  @override
  void abort() {
    if (!_result.isCompleted) {
      // Nothing was sent: the connection is taken over and closed.
      _result.complete(relic.Hijack((channel) => channel.sink.close()));
      return;
    }
    _outgoing?.fail();
  }

  /// Whether [values] (the `Transfer-Encoding` fields) end in `chunked`
  /// and name it once: a body in chunked framing, and nothing else.
  static bool _chunkedOnce(List<String> values) {
    final codings = [
      for (final value in values)
        for (final coding in value.split(','))
          if (coding.trim().isNotEmpty) coding.trim().toLowerCase(),
    ];
    return codings.isNotEmpty &&
        codings.last == 'chunked' &&
        codings.where((coding) => coding == 'chunked').length == 1;
  }

  /// [response] as relic writes it. Throws, before anything is sent, for
  /// a header `dart:io` does not write either: a name that is not an HTTP
  /// token, or a value with a control character (CR and LF included) or
  /// one past U+00FF.
  relic.Response _toRelic(
    daravel.ServerTransportResponse response, {
    required bool closesForBody,
  }) {
    final source = response.headers;
    String? contentType;
    final close = response.close || closesForBody;
    for (final MapEntry(key: name, value: values) in source.entries) {
      _checkHeader(name, values);
    }
    final headers = relic.Headers.build((out) {
      for (final MapEntry(key: name, value: values) in source.entries) {
        if (name == 'content-type') {
          // Written from the body's type: relic writes it last.
          contentType = values.last;
          continue;
        }
        if (close && name == 'connection') {
          continue;
        }
        out[name] = values;
      }
      if (close) {
        out['connection'] = const ['close'];
      }
    });
    final type = contentType == null ? null : _RawBodyType(contentType!);
    // A negative length declares none, as on dart:io.
    final declared = switch (response.contentLength) {
      final length? when length >= 0 => length,
      _ => null,
    };
    final relic.Body body;
    if (!response.hasBody) {
      body = relic.Body(bodyType: type);
    } else if (response.bytes case final bytes?
        when declared == null || bytes.length == declared) {
      body = relic.Body(bytes: _uint8(bytes), bodyType: type);
    } else {
      // A stream, or the length a HEAD answer declares without its bytes.
      var stream = response.stream ?? const Stream<List<int>>.empty();
      if (declared != null && method != 'HEAD') {
        stream = _exactly(stream, declared);
      }
      body = relic.Body(
        // A HEAD answer's body is not sent: relic lets go of it unread.
        stream: method == 'HEAD'
            ? stream.map(_uint8)
            : (_outgoing = _Outgoing(stream, Zone.current)).stream,
        contentLength: declared,
        bodyType: type,
      );
    }
    return relic.Response(response.status, body: body, headers: headers);
  }

  /// [stream], failing once it is longer than [length] or when it ends
  /// shorter: relic would send what comes under a `Content-Length` that
  /// does not hold and keep the connection, where the failure drops it,
  /// as `dart:io` does. The messages are `dart:io`'s, without the bytes.
  static Stream<List<int>> _exactly(Stream<List<int>> stream, int length) {
    var sent = 0;
    return stream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (chunk, sink) {
          sent += chunk.length;
          if (sent > length) {
            sink.addError(
              HttpException(
                'Content size exceeds specified contentLength. '
                '$sent bytes written while expected $length.',
              ),
            );
            sink.close();
            return;
          }
          sink.add(chunk);
        },
        handleDone: (sink) {
          if (sent < length) {
            sink.addError(
              HttpException(
                'Content size below specified contentLength. '
                ' $sent bytes written but expected $length.',
              ),
            );
          }
          sink.close();
        },
      ),
    );
  }

  static void _checkHeader(String name, List<String> values) {
    if (name.isEmpty || !name.codeUnits.every(_isTokenChar)) {
      throw const FormatException('Invalid HTTP header field name');
    }
    for (final value in values) {
      for (final unit in value.codeUnits) {
        if ((unit < 0x20 && unit != 0x09) || unit == 0x7f || unit > 0xff) {
          throw FormatException('Invalid HTTP header field value of $name');
        }
      }
    }
  }

  /// RFC 9110 `tchar`.
  static bool _isTokenChar(int unit) =>
      (unit >= 0x30 && unit <= 0x39) ||
      (unit >= 0x41 && unit <= 0x5a) ||
      (unit >= 0x61 && unit <= 0x7a) ||
      "!#\$%&'*+-.^_`|~".codeUnits.contains(unit);

  static Uint8List _uint8(List<int> bytes) =>
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
}

/// A `Content-Type` the application set, written as it is: relic would
/// write a type it parsed back with `; charset=utf-8` for text, where
/// `dart:io` writes the value given.
final class _RawBodyType extends relic.BodyType {
  _RawBodyType(this._value) : super(mimeType: _mimeType(_value));

  final String _value;

  /// The media type, for relic's own framing decisions (a
  /// `multipart/byteranges` body frames itself).
  static relic.MimeType _mimeType(String value) {
    final semicolon = value.indexOf(';');
    final type = (semicolon < 0 ? value : value.substring(0, semicolon))
        .trim()
        .toLowerCase();
    final slash = type.indexOf('/');
    return slash <= 0
        ? relic.MimeType.octetStream
        : relic.MimeType(type.substring(0, slash), type.substring(slash + 1));
  }

  @override
  String toHeaderValue() => _value;

  @override
  void validate() {}
}

/// A streamed response body on its way to relic, and how that went:
/// [written] completes when relic took its last chunk or the client went,
/// and fails when the body failed or the engine gave up on it.
final class _Outgoing {
  /// [_source] is listened to in [_zone], the zone of the request's
  /// scope, as `dart:io` listens to it in the zone that writes it.
  _Outgoing(this._source, this._zone) {
    _controller = StreamController<Uint8List>(
      sync: true,
      onListen: _listen,
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      onCancel: () {
        // relic cancels when the connection went: the client is gone, as
        // a reset on dart:io, not a failed write.
        unawaited(_subscription?.cancel());
        _subscription = null;
        if (!_written.isCompleted) _written.complete();
      },
    );
    // Failures nobody waits for any more (the engine gave up first).
    _written.future.ignore();
  }

  final Stream<List<int>> _source;
  final Zone _zone;
  late final StreamController<Uint8List> _controller;
  StreamSubscription<List<int>>? _subscription;
  bool _listened = false;
  final Completer<void> _written = Completer<void>();

  Stream<Uint8List> get stream => _controller.stream;

  Future<void> get written => _written.future;

  void _listen() {
    _listened = true;
    _subscription = _zone.run(
      () => _source.listen(
        (chunk) => _controller.add(
          chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
        ),
        onError: (Object error, StackTrace stackTrace) {
          // Failed first: relic cancels on the error, which is no client
          // gone. relic drops the connection.
          _end(error, stackTrace);
          _controller.addError(error, stackTrace);
        },
        onDone: () {
          _subscription = null;
          // Written before the close, whose done event cancels.
          if (!_written.isCompleted) _written.complete();
          unawaited(_controller.close());
        },
        cancelOnError: true,
      ),
    );
  }

  /// relic did not read the body: its client went before the response.
  void unread() {
    if (!_listened) {
      // Let go of, so a source that holds a file or a connection ends.
      unawaited(
        _zone.run(() => _source.listen(null, onError: (Object _) {}).cancel()),
      );
      // A client gone is not a failed write, as on dart:io.
      if (!_written.isCompleted) _written.complete();
    }
  }

  /// The engine gives the response up: relic drops the connection.
  void fail() {
    const error = SocketException('The response was given up');
    final listened = _listened && !_controller.isClosed;
    _end(error);
    if (listened) _controller.addError(error);
  }

  void _end(Object error, [StackTrace? stackTrace]) {
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (!_written.isCompleted) _written.completeError(error, stackTrace);
  }
}

/// A streamed request body: what the application reads of it, and what
/// the engine reads off the connection and throws away before the
/// response when the application did not read it to its end.
final class _Incoming {
  /// [_chunked] when the body comes in chunked framing.
  _Incoming(this._source, this._chunked) {
    _controller = StreamController<List<int>>(
      onListen: () {
        if (_draining) {
          // Asked for after the response took the body off the
          // connection (a response that streams the request's own body
          // back): there is nothing left to give, and the source is
          // listened to already.
          unawaited(_controller.close());
          return;
        }
        _listen();
      },
      // Once the drain began, the source is the drain's: what reads this
      // stream (a response that streams it back) does not pause it.
      onPause: () {
        if (_forwarding) _subscription?.pause();
      },
      onResume: () {
        if (_forwarding) _subscription?.resume();
      },
      onCancel: () {
        if (!_forwarding) return;
        // The application let go of it: the rest is left on the
        // connection, paused, until the response reads it off.
        _forwarding = false;
        _subscription?.pause();
      },
    );
  }

  final Stream<Uint8List> _source;
  final bool _chunked;
  late final StreamController<List<int>> _controller;
  StreamSubscription<Uint8List>? _subscription;

  /// Whether what arrives goes to the application.
  bool _forwarding = true;

  /// Whether [drain] began.
  bool _draining = false;

  /// Whether the application read the body to its end.
  bool readToEnd = false;

  /// Completes when the body ended, failed, or the drain gave up on it.
  final Completer<void> _ended = Completer<void>();

  int _thrownAway = 0;
  int _throwAwayLimit = 0;

  Stream<List<int>> get stream => _controller.stream;

  void _listen() {
    _subscription = _source.listen(
      (chunk) {
        if (_forwarding) {
          _controller.add(chunk);
          return;
        }
        _thrownAway += chunk.length;
        if (_thrownAway > _throwAwayLimit) {
          _end();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (_forwarding) {
          _controller.addError(
            // relic_native reports a chunked body it cannot decode as it
            // reports one cut short, and the chunked decoder reports a
            // body cut short as a decoding error, without the connection
            // failing. So a chunked body that fails is a malformed
            // body, as dart:io reports it (a 400, and the connection
            // closed); a client that went away in the middle of one gets
            // that 400 too, which no one reads.
            _chunked ? const HttpException('Malformed chunked body') : error,
            stackTrace,
          );
        }
        _end();
      },
      onDone: () {
        if (_forwarding) {
          readToEnd = true;
          unawaited(_controller.close());
        }
        _end();
      },
    );
  }

  /// Reads the rest of the body and throws it away, for at most [time]
  /// and [bytes]; completes when it ended or either ran out.
  Future<void> drain(Duration time, int bytes) {
    _draining = true;
    _forwarding = false;
    _throwAwayLimit = bytes;
    if (_ended.isCompleted) {
      return Future<void>.value();
    }
    if (_subscription case final subscription?) {
      while (subscription.isPaused) {
        subscription.resume();
      }
    } else {
      _listen();
    }
    return _ended.future.timeout(time, onTimeout: _end);
  }

  void _end() {
    if (!_ended.isCompleted) {
      _ended.complete();
    }
    if (!_forwarding) {
      // Nothing more is read: relic closes the connection.
      final subscription = _subscription;
      _subscription = null;
      unawaited(subscription?.cancel());
    }
  }
}
