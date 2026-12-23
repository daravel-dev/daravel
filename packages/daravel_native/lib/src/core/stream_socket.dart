import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'core.dart';

/// A [RawSocket] as the `Socket` that `dart:io` puts on one: for a WebSocket
/// on a connection of the native core.
final class StreamSocket extends Stream<Uint8List> implements Socket {
  StreamSocket(this._raw) : _writer = _Writer(_raw) {
    _incoming
      ..onListen = _resume
      ..onResume = _resume
      ..onPause = _pause
      ..onCancel = _cancelled;
    _raw
      ..readEventsEnabled = false
      ..writeEventsEnabled = false;
    _events = _raw.listen(
      _event,
      onError: _failed,
      onDone: () {
        _ended();
        // Nothing more goes out, and nobody has to wait for it.
        _writer.end();
      },
    );
  }

  final RawSocket _raw;
  final _Writer _writer;
  late final IOSink _sink = IOSink(_writer);
  late final StreamSubscription<RawSocketEvent> _events;
  final StreamController<Uint8List> _incoming = StreamController<Uint8List>(
    sync: true,
  );

  void _event(RawSocketEvent event) {
    if (event == RawSocketEvent.read) {
      if (_raw.read() case final bytes?) _incoming.add(bytes);
    } else if (event == RawSocketEvent.write) {
      _writer.ready();
    } else {
      _ended();
    }
  }

  void _failed(Object error, StackTrace stackTrace) {
    if (!_incoming.isClosed) _incoming.addError(error, stackTrace);
    _ended();
    _writer.fail(error, stackTrace);
  }

  void _ended() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  void _resume() => _raw.readEventsEnabled = true;
  void _pause() => _raw.readEventsEnabled = false;
  void _cancelled() => _raw.shutdown(SocketDirection.receive);

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Encoding get encoding => _sink.encoding;
  @override
  set encoding(Encoding value) => _sink.encoding = value;

  @override
  void add(List<int> data) => _sink.add(data);
  @override
  void write(Object? object) => _sink.write(object);
  @override
  void writeln([Object? object = '']) => _sink.writeln(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _sink.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _sink.writeCharCode(charCode);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(stream);
  @override
  Future<void> flush() => _sink.flush();
  @override
  Future<void> close() => _sink.close();
  @override
  Future<void> get done => _sink.done;

  @override
  void destroy() {
    _writer.end();
    unawaited(_events.cancel());
    unawaited(_raw.close());
    _ended();
  }

  @override
  InternetAddress get address => _raw.address;
  @override
  int get port => _raw.port;
  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;
  @override
  int get remotePort => _raw.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
}

/// Writes a stream to a [RawSocket], which holds the stream back while it is
/// full.
final class _Writer implements StreamConsumer<List<int>> {
  _Writer(this._raw);

  final RawSocket _raw;
  StreamSubscription<List<int>>? _source;
  Completer<void>? _done;

  /// What the source delivered and the socket has not taken: one chunk, or
  /// more from a source that delivers before `listen` returns, when nothing
  /// can hold it back yet.
  final ListQueue<Uint8List> _waiting = ListQueue<Uint8List>();

  /// What the socket took of the first.
  int _offset = 0;
  bool _isAtEnd = false;
  bool _hasEnded = false;

  /// Whether the peer has something of the source.
  bool _hasWritten = false;

  @override
  Future<void> addStream(Stream<List<int>> stream) {
    // As with `dart:io`, nobody listens to it any more.
    if (_hasEnded) return Future<void>.value();
    final done = _done = Completer<void>();
    _hasWritten = false;
    // A source may still speak once it ended here, when the next has begun.
    bool isPast() => !identical(_done, done);
    _isAtEnd = false;
    try {
      final source = stream.listen(
        (bytes) {
          if (isPast()) return;
          final Uint8List own;
          try {
            own = NativeCore.own(bytes);
          } on Object catch (error, stackTrace) {
            // A chunk that is no bytes.
            if (!isPast()) fail(error, stackTrace);
            return;
          }
          // A list of an application's making may have ended it meanwhile.
          if (isPast()) return;
          _waiting.add(own);
          ready();
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!isPast()) fail(error, stackTrace);
        },
        onDone: () {
          if (isPast()) return;
          _isAtEnd = true;
          if (_waiting.isEmpty) _finish();
        },
      );
      if (isPast()) {
        // It ended, or failed, before there was a subscription.
        unawaited(source.cancel());
      } else {
        _source = source;
        if (_waiting.isNotEmpty) source.pause();
      }
    } on Object catch (error, stackTrace) {
      // A stream of one listener that was read before. The socket goes on
      // when the peer has nothing of it.
      if (isPast()) return done.future;
      _hasWritten ? fail(error, stackTrace) : _finish(error, stackTrace);
    }
    return done.future;
  }

  /// The socket takes bytes again.
  void ready() {
    if (_waiting.isEmpty || _hasEnded) return;
    final source = _source;
    while (_waiting.isNotEmpty) {
      final bytes = _waiting.first;
      final before = _offset;
      _offset += _raw.write(bytes, _offset);
      if (_offset > before) _hasWritten = true;
      if (_offset < bytes.length) {
        if (source != null && !source.isPaused) source.pause();
        _raw.writeEventsEnabled = true;
        return;
      }
      _waiting.removeFirst();
      _offset = 0;
    }
    if (_isAtEnd) {
      _finish();
    } else if (source != null && source.isPaused) {
      source.resume();
    }
  }

  /// The peer has a part of what was to come, so the socket closes, as with
  /// `dart:io`.
  void fail(Object error, StackTrace stackTrace) {
    _hasEnded = true;
    _finish(error, stackTrace);
    unawaited(_raw.close());
  }

  /// Nothing is written any more.
  void end() {
    _hasEnded = true;
    _finish();
  }

  void _finish([Object? error, StackTrace? stackTrace]) {
    final done = _done;
    _done = null;
    unawaited(_source?.cancel());
    _source = null;
    _waiting.clear();
    _offset = 0;
    if (done == null || done.isCompleted) return;
    error == null ? done.complete() : done.completeError(error, stackTrace);
  }

  @override
  Future<void> close() async {
    if (!_hasEnded) _raw.shutdown(SocketDirection.send);
    _hasEnded = true;
  }
}
