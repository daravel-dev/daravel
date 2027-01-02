// The engine implements Daravel's transport interface, experimental
// while this package is (#762).
// ignore_for_file: experimental_member_use
// The header lists are read as they are, without a copy.
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' as daravel;
import 'package:meta/meta.dart';
import 'package:relic_core/relic_core.dart' as relic;
import 'package:relic_native/relic_native.dart' as rn;

import 'preflight.dart';
import 'request_path.dart';
import 'version.dart';

/// The native HTTP engine (`DARAVEL_ENGINE=native`, experimental, #762): a
/// [daravel.ServerTransport] on `relic_native`'s adapter, which accepts
/// connections, parses HTTP/1.1 and writes responses in native code.
///
/// An application registers it with `withNativeEngine()` on its builder.
final class NativeTransport implements daravel.ServerTransport {
  /// The engine. [chunkedBodies] lets a request body in chunked transfer
  /// coding through (refused with `411` otherwise); [inlineBody] is the
  /// largest body read before the request is handed over;
  /// [maxConnections] caps the connections open at once (0: no cap).
  ///
  /// [note] is that of its [info].
  ///
  /// For tests, [unavailable] stands in for [nativeUnavailableReason], and
  /// [bindAdapter] for `NativeAdapter.bind`.
  NativeTransport({
    this.chunkedBodies = false,
    this.inlineBody = defaultInlineBody,
    this.maxConnections = 0,
    this.note,
    @visibleForTesting String? Function()? unavailable,
    @visibleForTesting BindAdapter? bindAdapter,
  }) : _unavailable = unavailable ?? nativeUnavailableReason,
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

  /// The engine as [env] configures it: `HTTP_NATIVE_CHUNKED_BODIES`
  /// (`false`), `HTTP_NATIVE_INLINE_BODY` (bytes, 1 MiB) and
  /// `HTTP_NATIVE_MAX_CONNECTIONS` (0, no cap).
  factory NativeTransport.fromEnv(daravel.Env env, {String? note}) =>
      NativeTransport(
        chunkedBodies: env.boolean('HTTP_NATIVE_CHUNKED_BODIES'),
        inlineBody: env.integer('HTTP_NATIVE_INLINE_BODY', defaultInlineBody),
        maxConnections: env.integer('HTTP_NATIVE_MAX_CONNECTIONS', 0),
        note: note,
      );

  /// The name `DARAVEL_ENGINE` selects it by.
  static const String engineName = 'native';

  /// [inlineBody] by default: relic_native's own default.
  static const int defaultInlineBody = 1 << 20;

  /// The isolates that can share one server: relic_native's default is
  /// 64, and a worker isolate is not told how many it is one of, so the
  /// engine asks for more than any server runs. A slot is a pointer.
  static const int isolateSlots = 1024;

  /// Whether a request body in chunked transfer coding is taken
  /// (`HTTP_NATIVE_CHUNKED_BODIES`). Off by default: relic_native's
  /// request framing differs from `dart:io`'s, and a front proxy may not
  /// frame such a body as it does. Turn it on only behind a proxy that
  /// re-frames request bodies, never with clients connecting directly.
  final bool chunkedBodies;

  /// The largest request body read before the request is handed over
  /// (`HTTP_NATIVE_INLINE_BODY`); a larger one, or a chunked one, streams.
  /// Never more than `HTTP_MAX_BODY`. 0 streams every body.
  final int inlineBody;

  /// The most connections relic_native keeps open at once
  /// (`HTTP_NATIVE_MAX_CONNECTIONS`), 0 for no cap.
  final int maxConnections;

  /// Why it serves, where nobody named it.
  final String? note;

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
              ? 'daravel_native/$pid/${address.address}/${options.port}'
              : null,
          rn.NativeOptions(
            reactorCapacity: isolateSlots,
            maxConnections: maxConnections,
            backlog: daravel.ServeOptions.listenBacklog,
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
    await _loading(
      () => quiet.run(
        () => server.mountAndStart((request) {
          final exchange = _NativeExchange(request, chunkedBodies);
          caller.run(() => onExchange(exchange));
          return exchange._result.future;
        }),
      ),
    );
    return _NativeListener(server, address);
  }

  @override
  daravel.ServerTransportInfo get info => daravel.ServerTransportInfo(
    package: 'daravel_native',
    version: daravelNativeVersion,
    backend: 'relic_native',
    backendVersion: relicNativeVersions,
    platform: platformText(),
    note: note,
  );

  @override
  Future<String?> unavailableReason() async {
    if (_unavailable() case final reason?) {
      return reason;
    }
    try {
      // The library is loaded by the first call into it: a port of the
      // loopback address, given back at once.
      Future<relic.Adapter> bindTo(InternetAddress address) => _loading(
        () => _bindAdapter(address, 0, null, const rn.NativeOptions()),
      );
      relic.Adapter adapter;
      try {
        adapter = await bindTo(InternetAddress.loopbackIPv4);
      } on SocketException {
        // A machine with IPv6 alone. When neither binds, this trial failed
        // and says nothing of the address the server will bind.
        adapter = await bindTo(InternetAddress.loopbackIPv6);
      }
      // Only the forced close ends the adapter's port, which would keep
      // the process running.
      await adapter.close(force: true);
      return null;
    } on daravel.ServerTransportUnavailable catch (unavailable) {
      return unavailable.reason;
    }
  }

  /// [start], the first call into the library, with the error of one that
  /// cannot be loaded as [daravel.ServerTransportUnavailable].
  static Future<T> _loading<T>(Future<T> Function() start) async {
    try {
      return await start();
    } on UnsupportedError catch (error) {
      // No library to load: a target relic_native's hook gave none
      // (musl, 32-bit, another operating system).
      throw daravel.ServerTransportUnavailable(
        'the native library could not be loaded (${error.message}). There '
        'is one for Linux with glibc, macOS and Windows, on x64 and '
        'arm64; build the server with `dart build cli` there.',
      );
    } on StateError catch (error) {
      if (!error.message.contains('Dart_InitializeApiDL')) {
        rethrow;
      }
      throw daravel.ServerTransportUnavailable(
        'the native library could not start: ${error.message}.',
      );
    }
  }
}

/// `NativeAdapter.bind`, as [NativeTransport] calls it.
typedef BindAdapter = Future<relic.Adapter> Function(
  InternetAddress address,
  int port,
  String? group,
  rn.NativeOptions options,
);

final class _NativeListener implements daravel.ServerTransportListener {
  _NativeListener(this._server, this.address);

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

final class _NativeExchange implements daravel.ServerTransportExchange {
  _NativeExchange(this._wire, this._chunkedBodies);

  final relic.Request _wire;
  final bool _chunkedBodies;

  /// What the handler gives relic's server: the response, or a hijack
  /// that closes the connection for [abort].
  final Completer<relic.Result> _result = Completer<relic.Result>();

  /// The body of a streamed response, while relic writes it.
  _Outgoing? _outgoing;

  /// The streamed body, once something asked for it.
  _Incoming? _incoming;

  /// Whether [respond] was called.
  bool _responding = false;

  @override
  String get method => _wire.method.value;

  @override
  Uri get target {
    // A `\` that ends the host relic refuses itself.
    checkRequestPath(_wire.target.path);
    return _wire.url;
  }

  @override
  late final daravel.Headers headers = () {
    final headers = daravel.Headers();
    _wire.headers.forEach((name, value) => headers.add(name.lower, value));
    final encodings = headers.valuesOf('transfer-encoding');
    if (encodings == null) {
      return headers;
    }
    if (protocolVersion == '1.0') {
      // HTTP/1.0 has no transfer coding: what is in front may have read
      // the body otherwise (RFC 9112 6.1).
      throw const daravel.BadRequestHttpException('Malformed request framing.');
    }
    if (!_chunkedBodies && _chunkedOnce(encodings)) {
      // A chunked body: refused unless HTTP_NATIVE_CHUNKED_BODIES says a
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

  _Incoming _incomingBody() => _incoming ??= _Incoming(
    _wire.body.read(),
    chunked: _chunkedBody,
    length: _wire.body.contentLength,
  );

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
  Future<void> respond(daravel.ServerTransportResponse response) {
    try {
      _respond(response);
    } on Object catch (error, stackTrace) {
      return Future<void>.error(error, stackTrace);
    }
    return _outgoing == null ? _done : _written(_outgoing!);
  }

  /// What a response held in memory completes with: relic writes it as it
  /// is handed over.
  static final Future<void> _done = daravel.ServerTransportExchange.written;

  void _respond(daravel.ServerTransportResponse response) {
    if (_responding || _result.isCompleted) {
      throw StateError('The exchange was already answered');
    }
    _responding = true;
    // A streamed body the application did not read to its end closes the
    // connection after the response, as on dart:io. relic_native reads off
    // what the client still sends for up to a second before it closes, so
    // the client gets the response and not a reset. A body read whole (up
    // to [NativeTransport.inlineBody], or by the application) keeps the
    // connection, as on dart:io.
    final closesForBody = _streamed && !(_incoming?.readToEnd ?? false);
    final answer = _toRelic(response, closesForBody: closesForBody);
    if (closesForBody && _outgoing == null) {
      _incoming?.closing = true;
    }
    _result.complete(answer);
  }

  /// Completes when relic wrote the streamed body.
  Future<void> _written(_Outgoing outgoing) async {
    // relic's server hands the response to the connection in the
    // microtasks after this; one it does not read (its client is gone)
    // is let go of.
    Timer.run(outgoing.unread);
    try {
      await outgoing.written;
    } finally {
      // relic closes the connection behind it. Before that the request's
      // body, of which the answer may be made, can still come to its end.
      _incoming?.closing = true;
    }
  }

  @override
  void abort() {
    if (!_result.isCompleted) {
      _incoming?.closing = true;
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
    // All of them before the first is taken: nothing is half written.
    source.forEachList(_checkHeader);
    final headers = relic.Headers.build((out) {
      source.forEachList((name, values) {
        if (name == 'content-type') {
          // Written from the body's type: relic writes it last.
          contentType = values.last;
        } else if (!close || name != 'connection') {
          out[name] = values;
        }
      });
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
      // relic declares the length 0 of an empty body, but for a status without
      // one: a HEAD answer whose length nobody knows is a stream to it.
      body = relic.Body(
        stream: method == 'HEAD' ? const Stream.empty() : null,
        bodyType: type,
      );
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
    var token = name.isNotEmpty;
    for (var i = 0; token && i < name.length; i++) {
      token = _isTokenChar(name.codeUnitAt(i));
    }
    if (!token) {
      throw const FormatException('Invalid HTTP header field name');
    }
    for (final value in values) {
      for (var i = 0; i < value.length; i++) {
        final unit = value.codeUnitAt(i);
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
      switch (unit) {
        // ! # $ % & ' * + - . ^ _ ` | ~
        0x21 || 0x23 || 0x24 || 0x25 || 0x26 || 0x27 || 0x2a || 0x2b => true,
        0x2d || 0x2e || 0x5e || 0x5f || 0x60 || 0x7c || 0x7e => true,
        _ => false,
      };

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
    // Failed first: relic cancels on the error, which is no client gone.
    // relic drops the connection.
    void failed(Object error, StackTrace stackTrace) {
      _end(error, stackTrace);
      _controller.addError(error, stackTrace);
    }

    try {
      _subscription = _zone.run(
        () => _source.listen(
          (chunk) => _controller.add(
            chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
          ),
          onError: failed,
          onDone: () {
            _subscription = null;
            // Written before the close, whose done event cancels.
            if (!_written.isCompleted) _written.complete();
            unawaited(_controller.close());
          },
          cancelOnError: true,
        ),
      );
    } on Object catch (error, stackTrace) {
      // Thrown, not sent through the stream: a stream of one listener that
      // something, such as a middleware that inspects answers, read before.
      failed(error, stackTrace);
    }
  }

  /// relic did not read the body: its client went before the response, or a
  /// stop gave the connection up.
  void unread() {
    if (!_listened) {
      // Let go of, so a source that holds a file or a connection ends.
      try {
        _zone
            .run(() => _source.listen(null, onError: (Object _) {}).cancel())
            .ignore();
      } on Object {
        // Read already: nothing to let go of.
      }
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

/// A streamed request body, as the application reads it. What it leaves
/// unread stays on the connection, which closes after the response.
final class _Incoming {
  /// [chunked] when the body comes in chunked framing, else its [length], if
  /// relic tells it.
  _Incoming(this._source, {required bool chunked, required int? length})
    : _chunked = chunked,
      _length = chunked ? null : length {
    _controller = StreamController<List<int>>(
      onListen: _listen,
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      // The application let go of it: paused and not cancelled, so relic
      // reads no more of it off the connection.
      onCancel: () => _subscription?.pause(),
    );
  }

  final Stream<Uint8List> _source;
  final bool _chunked;
  final int? _length;
  int _received = 0;
  late final StreamController<List<int>> _controller;
  StreamSubscription<Uint8List>? _subscription;

  /// Whether the application read the body to its end.
  bool readToEnd = false;

  /// Whether it failed: cut short, or chunks that do not decode.
  bool _failed = false;

  /// Whether the server closes the connection though the body has not ended:
  /// behind an answer, or without one.
  bool closing = false;

  /// Whether the body that has ended is all that the client sent: relic ends
  /// one that is still on its way like any other when the server closes the
  /// connection. Of one in chunks nothing tells the two apart then.
  bool get _whole => switch (_length) {
    final length? => _received >= length,
    null => !closing,
  };

  Stream<List<int>> get stream => _controller.stream;

  void _listen() {
    _subscription = _source.listen(
      (chunk) {
        _received += chunk.length;
        _controller.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        _failed = true;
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
      },
      onDone: () {
        if (!_failed && !_whole) {
          _failed = true;
          // What dart:io says of it.
          _controller.addError(
            const HttpException('Connection closed while receiving data'),
          );
        }
        readToEnd = !_failed;
        unawaited(_controller.close());
      },
    );
  }
}
