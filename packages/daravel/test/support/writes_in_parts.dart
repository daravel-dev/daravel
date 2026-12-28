import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// A [RawSocket] that takes bytes as the one of `dart:io` does on Windows, on
/// every system: at most 64 KiB in a write, and none until those are on their
/// way, which it tells with a write event to whoever asks for one
/// (`Handle::Write` in the SDK's `eventhandler_win.cc`).
///
/// Elsewhere the system mostly takes a write whole, so who does not go by the
/// number that [write] returns loses bytes on Windows only.
final class WritesInParts extends Stream<RawSocketEvent> implements RawSocket {
  WritesInParts(this._inner) {
    _inner.writeEventsEnabled = false;
    _events
      ..onListen = _listen
      ..onPause = (() => _source?.pause())
      ..onResume = () {
        _source?.resume();
        _tell();
      }
      // The one of `dart:io` closes when nobody listens any more.
      ..onCancel = close;
  }

  static const int most = 64 * 1024;

  final RawSocket _inner;
  final StreamController<RawSocketEvent> _events = StreamController(sync: true);
  StreamSubscription<RawSocketEvent>? _source;

  /// How many writes it took only a part of, or nothing.
  int cut = 0;

  Uint8List? _underWay;
  int _offset = 0;
  bool _wantsWrite = true;
  bool _isClosing = false;
  bool _endsWriting = false;
  Completer<void>? _sent;

  void _listen() {
    _source = _inner.listen(
      (event) {
        if (event == RawSocketEvent.write) {
          _send();
        } else {
          _events.add(event);
        }
      },
      onError: _events.addError,
      onDone: () {
        _isClosing = true;
        _underWay = null; // Nobody has to wait for it any more.
        _sent?.complete();
        _sent = null;
        _events.close();
      },
    );
    _tell();
  }

  void _send() {
    final bytes = _underWay;
    if (bytes == null) {
      return;
    }
    _offset += _inner.write(bytes, _offset);
    if (_offset < bytes.length) {
      _inner.writeEventsEnabled = true;
      return;
    }
    // Its end is told by another thread, never within the write.
    Timer.run(() {
      _underWay = null;
      if (_endsWriting) {
        _inner.shutdown(SocketDirection.send);
      }
      _sent?.complete();
      _sent = null;
      _tell();
    });
  }

  void _tell() => Timer.run(() {
    if (_wantsWrite && _underWay == null && !_isClosing && !_events.isPaused) {
      _wantsWrite = false;
      _events.add(RawSocketEvent.write);
    }
  });

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    count ??= buffer.length - offset;
    if (_isClosing || count == 0) {
      return 0;
    }
    if (_underWay != null) {
      cut++;
      return 0;
    }
    final taken = min(count, most);
    if (taken < count) {
      cut++;
    }
    _offset = 0;
    _underWay = Uint8List.fromList(buffer.sublist(offset, offset + taken));
    _send();
    return taken;
  }

  @override
  bool get writeEventsEnabled => _wantsWrite;

  @override
  set writeEventsEnabled(bool value) {
    _wantsWrite = value;
    if (value) {
      _tell();
    }
  }

  @override
  void shutdown(SocketDirection direction) {
    if (_underWay == null || direction == SocketDirection.receive) {
      _inner.shutdown(direction);
    } else {
      _endsWriting = true;
    }
  }

  /// What it has taken still goes out.
  @override
  Future<RawSocket> close() async {
    _isClosing = true;
    if (_underWay != null) {
      await (_sent ??= Completer<void>()).future;
    }
    await _inner.close();
    return this;
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  bool get readEventsEnabled => _inner.readEventsEnabled;
  @override
  set readEventsEnabled(bool value) => _inner.readEventsEnabled = value;
  @override
  int available() => _inner.available();
  @override
  Uint8List? read([int? len]) => _inner.read(len);
  @override
  SocketMessage? readMessage([int? count]) => _inner.readMessage(count);
  @override
  int sendMessage(
    List<SocketControlMessage> controlMessages,
    List<int> data, [
    int offset = 0,
    int? count,
  ]) => _inner.sendMessage(controlMessages, data, offset, count);
  @override
  int get port => _inner.port;
  @override
  int get remotePort => _inner.remotePort;
  @override
  InternetAddress get address => _inner.address;
  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);
}
