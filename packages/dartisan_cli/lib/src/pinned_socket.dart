// Keep in sync with daravel_medialibrary/lib/src/pinned_socket.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A [SecureSocket] over a [RawSecureSocket], for `HttpClient`: the
/// live doctor makes the TLS handshake on a [RawSocket] it can close
/// at any time (a `SecureSocket.secure` handshake that never ends keeps its
/// connection open, out of reach). Not exported.
///
/// Reading pauses with its listener; writes are queued and written as the
/// socket takes them.
final class PinnedSecureSocket extends Stream<Uint8List>
    implements SecureSocket {
  /// A socket over [raw], which must not have been listened to.
  PinnedSecureSocket(this._raw) {
    // HttpClient never reads [done]: an error of the connection (a TLS
    // alert, a reset, bytes that are not TLS) reaches it through the
    // stream, and must not be an uncaught error here, as dart:io's own
    // sockets do not make it one.
    _done.future.ignore();
    _controller = StreamController<Uint8List>(
      sync: true,
      onListen: () => _raw.readEventsEnabled = true,
      onPause: () => _raw.readEventsEnabled = false,
      onResume: () => _raw.readEventsEnabled = true,
      onCancel: () {
        destroy();
      },
    );
    _raw
      ..readEventsEnabled = false
      ..writeEventsEnabled = false;
    _events = _raw.listen(
      _onEvent,
      onError: (Object error, StackTrace stack) {
        if (!_controller.isClosed) {
          _controller.addError(error, stack);
        }
        _fail(error, stack);
      },
      onDone: _finish,
      cancelOnError: true,
    );
  }

  final RawSecureSocket _raw;
  late final StreamController<Uint8List> _controller;
  late final StreamSubscription<RawSocketEvent> _events;
  final List<Uint8List> _pending = [];
  int _offset = 0;
  final List<Completer<void>> _flushes = [];
  final Completer<void> _done = Completer<void>();
  bool _closing = false;
  bool _destroyed = false;

  @override
  Encoding encoding = utf8;

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        final data = _raw.read();
        if (data != null && !_controller.isClosed) {
          _controller.add(data);
        }
      case RawSocketEvent.write:
        _write();
      case RawSocketEvent.readClosed:
        if (!_controller.isClosed) {
          unawaited(_controller.close());
        }
      case RawSocketEvent.closed:
        _finish();
    }
  }

  void _write() {
    while (_pending.isNotEmpty && !_destroyed) {
      final chunk = _pending.first;
      final written = _raw.write(chunk, _offset);
      _offset += written;
      if (_offset < chunk.length) {
        _raw.writeEventsEnabled = true;
        return;
      }
      _pending.removeAt(0);
      _offset = 0;
    }
    if (_pending.isEmpty) {
      for (final flush in _flushes) {
        flush.complete();
      }
      _flushes.clear();
      if (_closing && !_destroyed) {
        _raw.shutdown(SocketDirection.send);
        if (!_done.isCompleted) {
          _done.complete();
        }
      }
    }
  }

  void _fail(Object error, StackTrace stack) {
    for (final flush in _flushes) {
      flush.completeError(error, stack);
    }
    _flushes.clear();
    if (!_done.isCompleted) {
      _done.completeError(error, stack);
    }
    destroy();
  }

  void _finish() {
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
    destroy();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(List<int> data) {
    if (_closing || _destroyed) {
      throw StateError('The socket is closed.');
    }
    if (data.isEmpty) {
      return;
    }
    _pending.add(Uint8List.fromList(data));
    _write();
  }

  @override
  void write(Object? object) {
    final string = '$object';
    if (string.isNotEmpty) {
      add(encoding.encode(string));
    }
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _fail(error, stackTrace ?? StackTrace.current);

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
      await flush();
    }
  }

  @override
  Future<void> flush() {
    if (_pending.isEmpty || _destroyed) {
      return Future.value();
    }
    final flush = Completer<void>();
    _flushes.add(flush);
    return flush.future;
  }

  @override
  Future<void> close() {
    if (!_closing) {
      _closing = true;
      _write();
    }
    return _done.future;
  }

  @override
  Future<void> get done => _done.future;

  @override
  void destroy() {
    if (_destroyed) {
      return;
    }
    _destroyed = true;
    _pending.clear();
    for (final flush in _flushes) {
      flush.complete();
    }
    _flushes.clear();
    unawaited(_events.cancel());
    unawaited(_raw.close().then((_) {}, onError: (Object _) {}));
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  @override
  bool setOption(SocketOption option, bool enabled) {
    try {
      return _raw.setOption(option, enabled);
    } on OSError {
      // macOS says so of a connection that was reset, and HttpClient sets an
      // option on each: it hears of the reset when it reads.
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);

  @override
  int get port => _raw.port;

  @override
  int get remotePort => _raw.remotePort;

  @override
  InternetAddress get address => _raw.address;

  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;

  @override
  X509Certificate? get peerCertificate => _raw.peerCertificate;

  @override
  String? get selectedProtocol => _raw.selectedProtocol;

  @override
  void renegotiate({
    bool useSessionCache = true,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
  }) => throw UnsupportedError('Renegotiation is not supported.');
}
