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
/// [daravel.ServerTransport] on `relic_native`'s adapter, which parses
/// HTTP/1.1, keeps connections alive and writes responses in native code
/// on a thread of each isolate.
///
/// Register it with `withRelicEngine()` on the application builder.
final class RelicTransport implements daravel.ServerTransport {
  /// The engine. For tests, [unavailable] stands in for
  /// [relicUnavailableReason], and [bindAdapter] for
  /// `NativeAdapter.bind`.
  RelicTransport({
    @visibleForTesting String? Function()? unavailable,
    @visibleForTesting
    Future<relic.Adapter> Function(
      InternetAddress address,
      int port,
      String? group,
      rn.NativeOptions options,
    )?
    bindAdapter,
  }) : _unavailable = unavailable ?? relicUnavailableReason,
       _bindAdapter = bindAdapter ?? _bindNative;

  final String? Function() _unavailable;
  final Future<relic.Adapter> Function(
    InternetAddress address,
    int port,
    String? group,
    rn.NativeOptions options,
  )
  _bindAdapter;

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

  /// The name `DARAVEL_ENGINE` selects it by.
  static const String engineName = 'relic';

  /// The largest request body read before the request is handed over
  /// (relic_native's default); a larger one, or a chunked one, streams.
  /// Never more than `HTTP_MAX_BODY`.
  static const int maxInlineBody = 1 << 20;

  /// The most of an unread body relic_native reads and throws away after
  /// the response to keep the connection (`max_discard`). The engine does
  /// not rely on it: a streamed body left unread closes the connection.
  static const int maxDiscard = 4 << 20;

  @override
  String get name => engineName;

  @override
  Future<daravel.TransportListener> bind(
    daravel.ServeOptions options,
    void Function(daravel.TransportExchange exchange) onExchange,
  ) async {
    if (_unavailable() case final reason?) {
      throw daravel.ServerTransportUnavailable(reason);
    }
    final address =
        InternetAddress.tryParse(options.host) ??
        (await InternetAddress.lookup(options.host)).first;
    final limit = options.maxBodyBytes;
    // relic_core's server reads each exchange into a request (its
    // RequestFactory is not public) and hands it to the handler below;
    // Daravel routes it. relic's own log lines (a request it refused, the
    // failure of a response Daravel gave up on) name the path and query,
    // which may carry a signature or a token: they are dropped.
    final zone = Zone.current.fork(
      specification: ZoneSpecification(print: (_, _, _, _) {}),
    );
    final server = zone.run(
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
            idleTimeout: options.idleTimeout,
            // A body relic_native reads before the request is handed over
            // is under no timeout of Daravel's: the request timeout bounds
            // each wait for its next bytes instead (408 past it).
            bodyTimeout: options.requestTimeout ?? const Duration(seconds: 30),
            maxInlineBody: limit != null && limit < maxInlineBody
                ? limit
                : maxInlineBody,
          ),
        ),
      ),
    );
    try {
      await zone.run(
        () => server.mountAndStart((request) {
          final exchange = _RelicExchange(request);
          onExchange(exchange);
          return exchange._result.future;
        }),
      );
    } on UnsupportedError catch (error) {
      // No library to load: a build by `dart compile exe`, or a target
      // relic_native's hook gave none (musl, 32-bit).
      throw daravel.ServerTransportUnavailable(
        'relic_native could not load its library (${error.message}). '
        'Build the server with `dart build cli` (`dart compile exe` leaves '
        'native code out), or run it with `dart run`, on a platform '
        'relic_native ships a library for.',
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

final class _RelicListener implements daravel.TransportListener {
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

final class _RelicExchange implements daravel.TransportExchange {
  _RelicExchange(this._wire);

  final relic.Request _wire;

  /// What the handler gives relic's server: the response, or a hijack
  /// that closes the connection for [abort].
  final Completer<relic.Result> _result = Completer<relic.Result>();

  /// The body of a streamed response, while relic writes it.
  _Outgoing? _outgoing;

  /// Whether the body streams and was read to its end.
  bool _streamEnded = false;

  @override
  String get method => _wire.method.value;

  @override
  Uri get target => _wire.url;

  @override
  late final daravel.Headers headers = () {
    final headers = daravel.Headers();
    _wire.headers.forEach((name, value) => headers.add(name.lower, value));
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
    return _wire.body.read().transform(
      StreamTransformer<Uint8List, List<int>>.fromHandlers(
        handleDone: (sink) {
          _streamEnded = true;
          sink.close();
        },
      ),
    );
  }

  @override
  Future<void> respond(daravel.TransportResponse response) async {
    if (_result.isCompleted) {
      throw StateError('The exchange was already answered');
    }
    final relicResponse = _toRelic(response);
    _result.complete(relicResponse);
    final outgoing = _outgoing;
    if (outgoing == null) {
      // Held in memory: relic writes it as it is handed over.
      return;
    }
    // relic's server hands the response to the connection in the
    // microtasks after this; one it does not read (its client is gone)
    // is let go of.
    Timer.run(outgoing.unread);
    await outgoing.written;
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

  /// Whether the connection closes after the response: a streamed body
  /// not read to its end. relic_native 2.0.1 would read and throw away up
  /// to [RelicTransport.maxDiscard] of it and keep the connection, but a
  /// request the client sent right after the response was then lost now
  /// and again, and the client waited for an answer that never came. A
  /// body read whole (up to [RelicTransport.maxInlineBody], or by the
  /// application) keeps the connection, as on `dart:io`.
  bool get _closesForBody => _streamed && !_streamEnded;

  /// [response] as relic writes it. Throws, before anything is sent, for
  /// a header `dart:io` does not write either: a name that is not an HTTP
  /// token, or a value with a control character (CR and LF included) or
  /// one past U+00FF.
  relic.Response _toRelic(daravel.TransportResponse response) {
    final source = response.headers;
    String? contentType;
    final close = response.close || _closesForBody;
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
